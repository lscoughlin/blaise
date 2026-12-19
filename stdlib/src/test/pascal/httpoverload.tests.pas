{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for THttpFiberServer overload handling (card D1, docs/http-server-overload.adoc):
  the admission path, the 503 answer written by the accept loop, the
  OnOverload hook, the active-connection limit, refusal when too many accepted
  connections are waiting to start, and Destroy cancelling idle keep-alive
  connections.  Connection fibres run on the accept loop's scheduler.

    * TestRefusesAtConnectionLimitWith503  - complete 503 read from a real socket
    * TestHookReplacesRefusal              - the hook changes the refusal
    * TestKeepAliveCountsOnce              - one keep-alive connection = one count
    * TestPoolRefusalWhenQueueFull         - the queue is full; complete 503
    * TestKeepAliveLatencyMedian           - 200 keep-alive requests, median < 20 ms
    * TestDestroyCancelsIdleKeepAlive      - Destroy (on a fibre) closes an idle connection
    * TestOpenFileLimitClampsCap           - a lowered soft NOFILE limit clamps the cap
                                             and calls OnFdLimit (POSIX; skipped on Windows)
    * TestOpenFileLimitAboveCapUnchanged   - a limit above the cap changes nothing

  Every server listens on an ephemeral port (picked with TcpListenEphemeral),
  so these tests never collide with other runs on the host.  Every wait is
  bounded.  Assertions are made on the main thread, from results the fibres
  stored.

  NATIVE BACKEND ONLY.  Self-registers via the initialization section. }

unit HttpOverload.Tests;

interface

uses
  blaise.testing, SysUtils, StrUtils, Classes, Net.Http.Server, Net.Tcp,
  Net.Sockets, async.fibers, async.io, runtime.atomic, runtime.thread;

type
  THttpOverloadTests = class(TTestCase)
  published
    procedure TestRefusesAtConnectionLimitWith503;
    procedure TestHookReplacesRefusal;
    procedure TestKeepAliveCountsOnce;
    procedure TestPoolRefusalWhenQueueFull;
    procedure TestDestroyCancelsIdleKeepAlive;
    procedure TestOpenFileLimitClampsCap;
    procedure TestOpenFileLimitAboveCapUnchanged;
    { 200 sequential keep-alive requests on one connection: the median request
      latency stays under 20 ms.  A keep-alive response written as several small
      sends stalls for the delayed ACK (about 40 ms per request) under Nagle. }
    procedure TestKeepAliveLatencyMedian;
  end;

  { A fibre of the default (single-worker) scheduler resumed by ANOTHER thread
    must run promptly even though the scheduler is idle, blocked on a long
    timer or in the reactor.  THttpFiberServer depends on it: its connection
    fibres run on the server's own pool, and when that pool's thread polls the
    reactor it resumes the clients parked on the test scheduler. }
  TCrossThreadWakeTests = class(TTestCase)
  published
    procedure TestForeignResumeWakesIdleScheduler;
    procedure TestForeignResumeWakesSchedulerInReactor;
    { the single-worker hand-over must still work after the default pool ran a
      multicore batch and was shut down }
    procedure TestForeignResumeAfterPoolShutdown;
    { a timed read whose park is skipped (the fibre was already resumed) must
      not leave its deadline helper holding a freed context }
    procedure TestTimedReadWithSkippedParkKeepsHelperContext;
  end;

  { Answers every request with its path. }
  TOvPathHandler = class(IRequestHandler)
    procedure Handle(ARequest: THttpRequest; AResponse: THttpResponse);
  end;

  { Records whether TCP_NODELAY is set on the connection the server accepted. }
  TNoDelayRecordHandler = class(IConnHandler)
    procedure Handle(AConn: TTcpConn);
  end;

  { TCP_NODELAY on the sockets the fiber TCP server accepts and the fiber client
    connects (the paths THttpFiberServer and TTcpClient use). }
  TNoDelayFiberTests = class(TTestCase)
  published
    procedure TestAcceptedAndConnectedHaveNoDelay;
  end;

implementation

uses
  async.reactor;

const
  { Bound on every fibre wait, in FiberSleep(1) steps (about two seconds). }
  WAIT_STEPS  = 2000;
  { Client read timeout: a missing response fails the test instead of hanging. }
  CLIENT_READ_MS = 5000;

var
  GServer: THttpFiberServer;
  GApp: IRequestHandler;
  GPort: UInt16;
  GRaw1: string;
  GRaw2: string;
  GRaw3: string;
  GSeen: Boolean;
  GHookReason: Int32;
  GFreed: Boolean;
  GKeep: TTcpConn;
  GNdServer: TTcpServer;
  GNdHandler: IConnHandler;
  GNdAccepted: Boolean;
  GNdConnected: Boolean;
  GNdDone: Boolean;

procedure TOvPathHandler.Handle(ARequest: THttpRequest; AResponse: THttpResponse);
begin
  AResponse.SetText(200, 'text/plain', 'path=' + ARequest.Path);
end;

{ An ephemeral loopback port, free again by the time the server binds it. }
function PickPort: UInt16;
var
  Fd: Int;
  P: UInt16;
begin
  Fd := TcpListenEphemeral(INADDR_LOOPBACK, 4, P);
  CloseSocket(Fd);
  Result := P;
end;

function OvConnect(APort: UInt16): TTcpConn;
var
  Cli: TTcpClient;
begin
  Cli := TTcpClient.Create();
  Result := Cli.Connect('127.0.0.1', APort);
  Cli.Free();
  if Result <> nil then
    Result.ReadTimeoutMs := CLIENT_READ_MS;
end;

function OvGet(const APath: string; AKeepAlive: Boolean): string;
var
  ConnHdr: string;
begin
  if AKeepAlive then
    ConnHdr := 'keep-alive'
  else
    ConnHdr := 'close';
  Result := 'GET ' + APath + ' HTTP/1.1'#13#10 +
            'Host: localhost'#13#10 +
            'Connection: ' + ConnHdr + #13#10 +
            #13#10;
end;

{ Everything the server sends until it closes the connection. }
function ReadToEof(AConn: TTcpConn): string;
var
  Chunk: string;
begin
  Result := '';
  while True do
  begin
    Chunk := AConn.Read(4096);
    if Chunk = '' then
      Break;
    Result := Result + Chunk;
  end;
end;

{ One complete response on a connection that stays open: the head, then
  exactly Content-Length body bytes.  Returns the raw text. }
function ReadOneResponse(AConn: TTcpConn): string;
var
  Acc, Lower, Chunk: string;
  Sep, ClPos, Eol, CLen, Have: Int;
begin
  Acc := '';
  Sep := -1;
  while Sep < 0 do
  begin
    Chunk := AConn.Read(4096);
    if Chunk = '' then
      Break;
    Acc := Acc + Chunk;
    Sep := PosEx(#13#10#13#10, Acc, 0);
  end;
  if Sep < 0 then
    Exit(Acc);
  Lower := LowerCase(Copy(Acc, 0, Sep));
  CLen := 0;
  ClPos := PosEx('content-length:', Lower, 0);
  if ClPos >= 0 then
  begin
    Eol := PosEx(#13#10, Lower, ClPos);
    if Eol < 0 then
      Eol := Length(Lower);
    CLen := StrToInt(Trim(Copy(Lower, ClPos + 15, Eol - (ClPos + 15))));
  end;
  Have := Length(Acc) - (Sep + 4);
  while Have < CLen do
  begin
    Chunk := AConn.Read(CLen - Have);
    if Chunk = '' then
      Break;
    Acc := Acc + Chunk;
    Have := Have + Length(Chunk);
  end;
  Result := Acc;
end;

{ Wait, bounded, until the server counts AWant admitted connections. }
function WaitActive(AWant: Int): Boolean;
var
  Steps: Int;
begin
  Steps := 0;
  while (GServer.ActiveConnections <> AWant) and (Steps < WAIT_STEPS) do
  begin
    FiberSleep(1);
    Steps := Steps + 1;
  end;
  Result := GServer.ActiveConnections = AWant;
end;

{ The OnOverload hook of TestHookReplacesRefusal. }
procedure OvHook(AReason: Int32; AResponse: THttpResponse);
begin
  GHookReason := AReason;
  AResponse.SetText(503, 'text/plain', 'custom refusal');
  AResponse.AddHeader('X-Refused', 'yes');
end;

procedure ServerFiber(AArg: Pointer);
begin
  GServer.Serve(GApp);
end;

{ Limit 1.  A holds the one slot open and idle; B is refused with a complete
  503; A closes; C is then admitted, which proves the slot was released. }
procedure LimitControllerFiber(AArg: Pointer);
var
  A, B, C: TTcpConn;
begin
  GRaw1 := '';
  GRaw2 := '';
  GRaw3 := '';
  A := OvConnect(GPort);
  if (A = nil) or (not WaitActive(1)) then
  begin
    if A <> nil then A.Free();
    GServer.Stop();
    Exit;
  end;
  B := OvConnect(GPort);
  if B <> nil then
  begin
    B.Write(OvGet('/b', False));
    GRaw1 := ReadToEof(B);
    B.Free();
  end;
  A.Free();
  WaitActive(0);
  C := OvConnect(GPort);
  if C <> nil then
  begin
    C.Write(OvGet('/c', False));
    GRaw2 := ReadToEof(C);
    C.Free();
  end;
  GServer.Stop();
end;

procedure HookControllerFiber(AArg: Pointer);
var
  B: TTcpConn;
  A: TTcpConn;
begin
  GRaw1 := '';
  A := OvConnect(GPort);
  if (A = nil) or (not WaitActive(1)) then
  begin
    if A <> nil then A.Free();
    GServer.Stop();
    Exit;
  end;
  B := OvConnect(GPort);
  if B <> nil then
  begin
    B.Write(OvGet('/b', False));
    GRaw1 := ReadToEof(B);
    B.Free();
  end;
  A.Free();
  GServer.Stop();
end;

{ One keep-alive connection sends two requests while it is the only connection
  allowed (limit 1).  The second must be served, not refused, and the server
  must count the connection once while it is open. }
procedure KeepAliveControllerFiber(AArg: Pointer);
var
  K: TTcpConn;
begin
  GRaw1 := '';
  GRaw2 := '';
  GSeen := False;
  K := OvConnect(GPort);
  if K = nil then
  begin
    GServer.Stop();
    Exit;
  end;
  K.Write(OvGet('/one', True));
  GRaw1 := ReadOneResponse(K);
  K.Write(OvGet('/two', True));
  GRaw2 := ReadOneResponse(K);
  GSeen := GServer.ActiveConnections = 1;
  K.Free();
  WaitActive(0);
  GServer.Stop();
end;

{ Queue capacity 2.  Five clients connect and send their request before the
  accept fibre runs, so the kernel queue holds all five and the accept loop
  takes them back to back.  The first two are admitted (their dispatcher fibres
  have not started: the accept fibre has not yielded), the third finds the
  queue full and is refused with a 503 -- which parks the accept fibre and lets
  the dispatchers start, so the later ones are usually admitted again. }
const
  QN = 5;

var
  GQFd: array[0..QN - 1] of Int;
  GQRaw: array[0..QN - 1] of string;
  GQDone: Int32;

procedure QueueReaderFiber(AArg: Pointer);
var
  I: Int;
  C: TTcpConn;
begin
  I := Int(AArg);
  C := TTcpConn.Create(GQFd[I]);
  C.ReadTimeoutMs := CLIENT_READ_MS;
  GQRaw[I] := ReadToEof(C);
  C.Free();
  _AtomicAddInt32(@GQDone, 1);
end;

procedure QueueControllerFiber(AArg: Pointer);
var
  Steps: Int;
begin
  Steps := 0;
  while (_AtomicAddInt32(@GQDone, 0) < QN) and (Steps < WAIT_STEPS) do
  begin
    FiberSleep(1);
    Steps := Steps + 1;
  end;
  GServer.Stop();
end;

{ One keep-alive request, then the connection stays open and idle.  The test
  stops the server and destroys it; the idle connection must then be closed. }
procedure DestroyControllerFiber(AArg: Pointer);
begin
  GRaw1 := '';
  GKeep := OvConnect(GPort);
  if GKeep <> nil then
  begin
    GKeep.Write(OvGet('/k', True));
    GRaw1 := ReadOneResponse(GKeep);
  end;
  WaitActive(1);
  GServer.Stop();
  { Destroy on a fibre cancels the idle connection fibre and waits for it }
  GServer.Free();
  GServer := nil;
  GFreed := True;
end;

procedure THttpOverloadTests.TestRefusesAtConnectionLimitWith503;
begin
  GPort := PickPort();
  GServer := THttpFiberServer.Create(GPort);
  AssertTrue('start', GServer.Start());
  GServer.MaxActiveConnections := 1;
  GApp := TOvPathHandler.Create();
  SpawnFiber(@ServerFiber, nil);
  SpawnFiber(@LimitControllerFiber, nil);
  RunScheduler();

  AssertTrue('refusal starts with the 503 status line',
    StartsStr('HTTP/1.1 503 Service Unavailable' + #13#10, GRaw1));
  AssertTrue('refusal has Retry-After', ContainsStr(GRaw1, #13#10 + 'Retry-After: 1' + #13#10));
  AssertTrue('refusal has Connection: close', ContainsStr(GRaw1, #13#10 + 'Connection: close' + #13#10));
  AssertTrue('refusal body is complete',
    EndsStr(#13#10 + 'Service Unavailable', GRaw1));
  AssertTrue('after the holder closed, the next connection is served',
    EndsStr('path=/c', GRaw2));
  ResetScheduler();
  GServer.Free();
  GApp := nil;
end;

procedure THttpOverloadTests.TestHookReplacesRefusal;
begin
  GPort := PickPort();
  GServer := THttpFiberServer.Create(GPort);
  AssertTrue('start', GServer.Start());
  GServer.MaxActiveConnections := 1;
  GServer.OnOverload := @OvHook;
  GApp := TOvPathHandler.Create();
  GHookReason := 0;
  SpawnFiber(@ServerFiber, nil);
  SpawnFiber(@HookControllerFiber, nil);
  RunScheduler();

  AssertTrue('hook header is sent', ContainsStr(GRaw1, #13#10 + 'X-Refused: yes' + #13#10));
  AssertTrue('hook body replaces the default', EndsStr(#13#10 + 'custom refusal', GRaw1));
  AssertTrue('the status line is still the hook status',
    StartsStr('HTTP/1.1 503 ', GRaw1));
  AssertTrue('connection still closes', ContainsStr(GRaw1, #13#10 + 'Connection: close' + #13#10));
  AssertEquals('hook got the connection-limit reason', OVERLOAD_CONNECTION_LIMIT, GHookReason);
  ResetScheduler();
  GServer.Free();
  GApp := nil;
end;

procedure THttpOverloadTests.TestKeepAliveCountsOnce;
begin
  GPort := PickPort();
  GServer := THttpFiberServer.Create(GPort);
  AssertTrue('start', GServer.Start());
  GServer.MaxActiveConnections := 1;
  GApp := TOvPathHandler.Create();
  SpawnFiber(@ServerFiber, nil);
  SpawnFiber(@KeepAliveControllerFiber, nil);
  RunScheduler();

  AssertTrue('first request served', EndsStr('path=/one', GRaw1));
  AssertTrue('second request on the same connection served, not refused',
    EndsStr('path=/two', GRaw2));
  AssertTrue('the open connection counts once', GSeen);
  ResetScheduler();
  GServer.Free();
  GApp := nil;
end;

procedure THttpOverloadTests.TestPoolRefusalWhenQueueFull;
var
  I: Int;
  Req: string;
begin
  GPort := PickPort();
  GServer := THttpFiberServer.Create(GPort);
  GServer.QueueCapacity := 2;
  AssertTrue('start', GServer.Start());
  GApp := TOvPathHandler.Create();
  GQDone := 0;
  Req := OvGet('/q', False);
  for I := 0 to QN - 1 do
  begin
    GQRaw[I] := '';
    GQFd[I] := TcpConnectLocal(GPort);
    AssertTrue('client connects', GQFd[I] >= 0);
    AssertTrue('request sent', SendAll(GQFd[I], Req));
    SetNonBlocking(GQFd[I]);
  end;
  SpawnFiber(@ServerFiber, nil);
  for I := 0 to QN - 1 do
    SpawnFiber(@QueueReaderFiber, Pointer(I));
  SpawnFiber(@QueueControllerFiber, nil);
  RunScheduler();

  AssertTrue('first is served', EndsStr('path=/q', GQRaw[0]));
  AssertTrue('second is served', EndsStr('path=/q', GQRaw[1]));
  AssertTrue('the third found the queue full: a complete 503',
    StartsStr('HTTP/1.1 503 Service Unavailable' + #13#10, GQRaw[2]));
  AssertTrue('the refusal is complete', EndsStr(#13#10 + 'Service Unavailable', GQRaw[2]));
  for I := 3 to QN - 1 do
    AssertTrue('connection ' + IntToStr(I) + ' got a complete answer',
      EndsStr('path=/q', GQRaw[I]) or EndsStr(#13#10 + 'Service Unavailable', GQRaw[I]));
  ResetScheduler();
  GServer.Free();
  GApp := nil;
end;

procedure THttpOverloadTests.TestDestroyCancelsIdleKeepAlive;
var
  After: string;
begin
  GPort := PickPort();
  GServer := THttpFiberServer.Create(GPort);
  AssertTrue('start', GServer.Start());
  GApp := TOvPathHandler.Create();
  GFreed := False;
  GKeep := nil;
  SpawnFiber(@ServerFiber, nil);
  SpawnFiber(@DestroyControllerFiber, nil);
  RunScheduler();

  AssertTrue('the idle connection was served once before the destroy',
    EndsStr('path=/k', GRaw1));
  AssertTrue('Destroy returned (it ran on a fibre and the scheduler then drained)', GFreed);
  After := '';
  if GKeep <> nil then
  begin
    After := ReadToEof(GKeep);
    GKeep.Free();
  end;
  AssertEquals('the server closed the idle connection (EOF, no more data)', '', After);
  ResetScheduler();
  GApp := nil;
end;

{ ---- open-file limit: Start reads RLIMIT_NOFILE, Serve clamps the cap ------- }

type
  TOvRLimit = record
    RlimCur: UInt64;
    RlimMax: UInt64;
  end;

{$IFDEF FREEBSD}
const
  OV_RLIMIT_NOFILE = 8;
{$ELSE}
{$IFDEF DARWIN}
const
  OV_RLIMIT_NOFILE = 8;
{$ELSE}
const
  OV_RLIMIT_NOFILE = 7;
{$ENDIF}
{$ENDIF}

const
  { Soft NOFILE limit the clamp test sets (well below the default cap of 1024). }
  OV_CLAMP_SOFT = 600;

{$IFNDEF WINDOWS}
function ov_getrlimit(AResource: Int32; ARlim: Pointer): Int32;
  external name 'getrlimit';
function ov_setrlimit(AResource: Int32; ARlim: Pointer): Int32;
  external name 'setrlimit';

function OvReadLimit(var ARl: TOvRLimit): Boolean;
begin
  Result := ov_getrlimit(OV_RLIMIT_NOFILE, @ARl) = 0;
end;

function OvWriteLimit(var ARl: TOvRLimit): Boolean;
begin
  Result := ov_setrlimit(OV_RLIMIT_NOFILE, @ARl) = 0;
end;
{$ENDIF}

var
  GFdHookFired: Boolean;
  GFdRequested: Int;
  GFdUsable: Int;
  GFdEffective: Int;

procedure OvFdHook(ARequested, AUsable: Int);
begin
  GFdHookFired := True;
  GFdRequested := ARequested;
  GFdUsable := AUsable;
end;

{ Stops the server a few scheduler turns after Serve starts. }
procedure FdStopFiber(AArg: Pointer);
var
  Steps: Int;
begin
  Steps := 0;
  while Steps < 5 do
  begin
    FiberSleep(1);
    Steps := Steps + 1;
  end;
  GServer.Stop();
end;

{ The soft limit is lowered to OV_CLAMP_SOFT before Start, so Start reads that
  value and the cap (1024 by default) is clamped by Serve to OV_CLAMP_SOFT less
  64 (FD_RESERVE in Net.Http.Server).  600 keeps the process far below its
  descriptor budget even when the whole suite runs in one process.  The old
  limit is restored in the finally block. }
procedure THttpOverloadTests.TestOpenFileLimitClampsCap;
{$IFDEF WINDOWS}
begin
  { Windows has no RLIMIT_NOFILE to read or lower: the open-file check is skipped. }
  Ignore('no RLIMIT_NOFILE on Windows');
end;
{$ELSE}
var
  Old, Low: TOvRLimit;
begin
  if not OvReadLimit(Old) then
  begin
    Ignore('getrlimit unavailable');
    Exit;
  end;
  if Old.RlimMax < OV_CLAMP_SOFT then
  begin
    Ignore('hard NOFILE limit below OV_CLAMP_SOFT: the soft limit cannot be set to test');
    Exit;
  end;
  Low := Old;
  Low.RlimCur := OV_CLAMP_SOFT;
  if not OvWriteLimit(Low) then
  begin
    Ignore('setrlimit refused');
    Exit;
  end;
  GServer := nil;
  try
    GPort := PickPort();
    GServer := THttpFiberServer.Create(GPort);
    GFdHookFired := False;
    GFdRequested := -1;
    GFdUsable := -1;
    GFdEffective := -1;
    GServer.OnFdLimit := @OvFdHook;
    AssertTrue('start', GServer.Start());
    AssertEquals('requested cap is the default 1024 before Serve', 1024,
      GServer.MaxActiveConnections);
    GApp := TOvPathHandler.Create();
    SpawnFiber(@ServerFiber, nil);
    SpawnFiber(@FdStopFiber, nil);
    RunScheduler();
    GFdEffective := GServer.EffectiveMaxActive;
    AssertTrue('Serve called the OnFdLimit hook', GFdHookFired);
    AssertEquals('hook got the requested cap', 1024, GFdRequested);
    AssertEquals('hook got the usable count: soft limit less FD_RESERVE',
      OV_CLAMP_SOFT - 64, GFdUsable);
    AssertEquals('the effective cap is the usable count', OV_CLAMP_SOFT - 64, GFdEffective);
    AssertEquals('the requested cap itself is not changed', 1024,
      GServer.MaxActiveConnections);
  finally
    ResetScheduler();
    if GServer <> nil then
      GServer.Free();
    GServer := nil;
    GApp := nil;
    OvWriteLimit(Old);
  end;
end;
{$ENDIF}

{ A soft limit of 4096 (or the hard limit, if lower) leaves the requested cap
  of 10 unchanged: the hook does not fire and the effective cap is 10. }
procedure THttpOverloadTests.TestOpenFileLimitAboveCapUnchanged;
{$IFDEF WINDOWS}
begin
  { Windows has no RLIMIT_NOFILE to read or raise: the open-file check is skipped. }
  Ignore('no RLIMIT_NOFILE on Windows');
end;
{$ELSE}
var
  Old, Hi: TOvRLimit;
begin
  if not OvReadLimit(Old) then
  begin
    Ignore('getrlimit unavailable');
    Exit;
  end;
  Hi := Old;
  if Old.RlimMax >= 4096 then
    Hi.RlimCur := 4096
  else
    Hi.RlimCur := Old.RlimMax;
  if Hi.RlimCur < 200 then
  begin
    Ignore('hard NOFILE limit below 200: cannot raise the soft limit to test');
    Exit;
  end;
  if not OvWriteLimit(Hi) then
  begin
    Ignore('setrlimit refused');
    Exit;
  end;
  GServer := nil;
  try
    GPort := PickPort();
    GServer := THttpFiberServer.Create(GPort);
    GServer.MaxActiveConnections := 10;
    GFdHookFired := False;
    GFdEffective := -1;
    GServer.OnFdLimit := @OvFdHook;
    AssertTrue('start', GServer.Start());
    GApp := TOvPathHandler.Create();
    SpawnFiber(@ServerFiber, nil);
    SpawnFiber(@FdStopFiber, nil);
    RunScheduler();
    GFdEffective := GServer.EffectiveMaxActive;
    AssertTrue('no clamp: the OnFdLimit hook did not fire', not GFdHookFired);
    AssertEquals('the effective cap is the requested 10', 10, GFdEffective);
  finally
    ResetScheduler();
    if GServer <> nil then
      GServer.Free();
    GServer := nil;
    GApp := nil;
    OvWriteLimit(Old);
  end;
end;
{$ENDIF}

{ ---- cross-thread resume of a single-worker scheduler fibre ---------------- }

type
  { Resumes GXTarget from a plain OS thread after a pause. }
  TXResumeThread = class(TThread)
  public
    ResumedAt: Int64;
    procedure Execute; override;
  end;

var
  GXTarget: TFiberTask;
  GXSleeper: TFiberTask;
  GXAcceptor: TFiberTask;
  GXThread: TXResumeThread;
  GXWokeAt: Int64;
  GXListenFd: Int;

procedure TXResumeThread.Execute;
begin
  Sleep(100);
  ResumedAt := MonotonicNowNs();
  FiberResume(GXTarget);
end;

procedure XParkedFiber(AArg: Pointer);
begin
  GXTarget := CurrentFiberTask();
  GXThread := TXResumeThread.Create(True);
  GXThread.Start();
  FiberParkCurrent();
  GXWokeAt := MonotonicNowNs();
  { let the run end: the long sleeper and the acceptor are only there to keep
    the scheduler blocked }
  FiberCancel(GXSleeper);
  if GXAcceptor <> nil then
    FiberCancel(GXAcceptor);
end;

procedure XSleeperFiber(AArg: Pointer);
begin
  FiberSleep(20000);
end;

procedure XAcceptorFiber(AArg: Pointer);
begin
  FiberAccept(GXListenFd);
end;

{ Latency in ms from the resume to the fibre running, or -1 if it never ran. }
function RunCrossThreadWake(AWithReactor: Boolean): Int64;
var
  Port: UInt16;
begin
  GXWokeAt := 0;
  GXAcceptor := nil;
  GXListenFd := -1;
  if AWithReactor then
  begin
    GXListenFd := TcpListenEphemeral(INADDR_LOOPBACK, 4, Port);
    SetNonBlocking(GXListenFd);
  end;
  GXSleeper := SpawnFiber(@XSleeperFiber, nil);
  if AWithReactor then
    GXAcceptor := SpawnFiber(@XAcceptorFiber, nil);
  SpawnFiber(@XParkedFiber, nil);
  RunScheduler();
  GXThread.WaitFor();
  if GXWokeAt = 0 then
    Result := -1
  else
    Result := (GXWokeAt - GXThread.ResumedAt) div 1000000;
  GXThread.Free();
  GXThread := nil;
  if GXListenFd >= 0 then
    CloseSocket(GXListenFd);
  ResetScheduler();
  GXTarget := nil;
  GXSleeper := nil;
  GXAcceptor := nil;
end;

procedure TCrossThreadWakeTests.TestForeignResumeWakesIdleScheduler;
var
  Ms: Int64;
begin
  Ms := RunCrossThreadWake(False);
  { the scheduler was blocked for 20 s by the sleeper: the resume must cut it
    short, not wait for the deadline }
  AssertTrue('the resumed fibre ran', Ms >= 0);
  AssertTrue('the foreign resume was prompt (' + IntToStr(Ms) + ' ms)', Ms < 1000);
end;

procedure PoolShutdownWork(AArg: Pointer);
begin
  FiberYield();
end;

procedure TCrossThreadWakeTests.TestForeignResumeAfterPoolShutdown;
var
  Ms: Int64;
begin
  FiberPoolStart(2);
  SpawnFiber(@PoolShutdownWork, nil);
  FiberPoolRun();
  FiberPoolShutdown();
  { the injector's lock is valid again (a destroyed mutex excludes nothing) }
  AssertEquals('injector mutex lock', 0, Int(pthread_mutex_lock(@DefaultPool().InjectorMtx[0])));
  pthread_mutex_unlock(@DefaultPool().InjectorMtx[0]);
  Ms := RunCrossThreadWake(True);
  AssertTrue('the resumed fibre ran', Ms >= 0);
  AssertTrue('the foreign resume was prompt (' + IntToStr(Ms) + ' ms)', Ms < 1000);
end;

procedure TCrossThreadWakeTests.TestForeignResumeWakesSchedulerInReactor;
var
  Ms: Int64;
  Before: Int;
begin
  Before := ReactorFdCount();
  Ms := RunCrossThreadWake(True);
  AssertEquals('cancelling the parked accept removes its registration',
    Before, ReactorFdCount());
  AssertTrue('the resumed fibre ran', Ms >= 0);
  AssertTrue('the foreign resume was prompt (' + IntToStr(Ms) + ' ms)', Ms < 1000);
end;

const
  SKIP_N = 24;

var
  GSkCli: array[0..SKIP_N - 1] of Int;
  GSkSrv: array[0..SKIP_N - 1] of Int;
  GSkGot: array[0..SKIP_N - 1] of Int64;

procedure SkipReaderFiber(AArg: Pointer);
var
  I: Int;
  B: Byte;
begin
  I := Int(AArg);
  { a wake that lands while the fibre is running makes its next park a no-op }
  FiberResume(CurrentFiberTask());
  GSkGot[I] := FiberRecvT(GSkCli[I], @B, 1, 5000);
end;

procedure SkipWriterFiber(AArg: Pointer);
var
  I: Int;
  B: Byte;
begin
  I := Int(AArg);
  FiberSleep(20);
  B := 65;
  FiberSend(GSkSrv[I], @B, 1);
end;

procedure TCrossThreadWakeTests.TestTimedReadWithSkippedParkKeepsHelperContext;
var
  Lfd, I, Pending: Int;
  Port: UInt16;
begin
  Lfd := TcpListenEphemeral(INADDR_LOOPBACK, SKIP_N, Port);
  AssertTrue('listen', Lfd >= 0);
  for I := 0 to SKIP_N - 1 do
  begin
    GSkCli[I] := TcpConnectLocal(Port);
    GSkSrv[I] := AcceptConn(Lfd);
    SetNonBlocking(GSkCli[I]);
    SetNonBlocking(GSkSrv[I]);
    GSkGot[I] := -99;
  end;
  for I := 0 to SKIP_N - 1 do
  begin
    SpawnFiber(@SkipReaderFiber, Pointer(I));
    SpawnFiber(@SkipWriterFiber, Pointer(I));
  end;
  RunScheduler();
  ResetScheduler();
  Pending := 0;
  for I := 0 to SKIP_N - 1 do
  begin
    if GSkGot[I] <> 1 then
      Pending := Pending + 1;
    CloseSocket(GSkCli[I]);
    CloseSocket(GSkSrv[I]);
  end;
  CloseSocket(Lfd);
  AssertEquals('every timed read got its byte', 0, Pending);
end;

const
  LAT_REQUESTS = 200;
  LAT_MEDIAN_LIMIT_NS = 20000000;

var
  GLatNs: array of Int64;
  GLatCount: Int;

{ One keep-alive connection, LAT_REQUESTS sequential requests, each timed from
  the write of the request to the last body byte.  Every wait is bounded by the
  client read timeout of OvConnect. }
procedure LatencyControllerFiber(AArg: Pointer);
var
  K: TTcpConn;
  I: Int;
  T0, T1: Int64;
  Raw: string;
begin
  GLatCount := 0;
  K := OvConnect(GPort);
  if K = nil then
  begin
    GServer.Stop();
    Exit;
  end;
  for I := 0 to LAT_REQUESTS - 1 do
  begin
    T0 := MonotonicNowNs();
    K.Write(OvGet('/lat', True));
    Raw := ReadOneResponse(K);
    T1 := MonotonicNowNs();
    if not EndsStr('path=/lat', Raw) then
      Break;
    GLatNs[GLatCount] := T1 - T0;
    GLatCount := GLatCount + 1;
  end;
  K.Free();
  GServer.Stop();
end;

procedure THttpOverloadTests.TestKeepAliveLatencyMedian;
var
  Sorted: array of Int64;
  I, J: Int;
  Key, Median: Int64;
begin
  SetLength(GLatNs, LAT_REQUESTS);
  GPort := PickPort();
  GServer := THttpFiberServer.Create(GPort);
  AssertTrue('start', GServer.Start());
  GApp := TOvPathHandler.Create();
  SpawnFiber(@ServerFiber, nil);
  SpawnFiber(@LatencyControllerFiber, nil);
  RunScheduler();

  AssertEquals('every keep-alive request answered', LAT_REQUESTS, GLatCount);
  SetLength(Sorted, GLatCount);
  for I := 0 to GLatCount - 1 do
  begin
    Key := GLatNs[I];
    J := I - 1;
    while J >= 0 do
    begin
      if Sorted[J] <= Key then
        Break;
      Sorted[J + 1] := Sorted[J];
      J := J - 1;
    end;
    Sorted[J + 1] := Key;
  end;
  Median := Sorted[GLatCount div 2];
  AssertTrue('median request latency under 20 ms (was ' +
    IntToStr(Median div 1000) + ' us)', Median < LAT_MEDIAN_LIMIT_NS);
  ResetScheduler();
  GServer.Free();
  GApp := nil;
end;

procedure TNoDelayRecordHandler.Handle(AConn: TTcpConn);
begin
  GNdAccepted := GetNoDelay(AConn.Fd);
  GNdDone := True;
end;

procedure NdServerFiber(AArg: Pointer);
begin
  GNdServer.Serve(GNdHandler);
end;

procedure NdClientFiber(AArg: Pointer);
var
  K: TTcpConn;
  Steps: Int;
begin
  K := OvConnect(GPort);
  if K <> nil then
  begin
    GNdConnected := GetNoDelay(K.Fd);
    K.Free();
  end;
  Steps := 0;
  while (not GNdDone) and (Steps < WAIT_STEPS) do
  begin
    FiberSleep(1);
    Steps := Steps + 1;
  end;
  GNdServer.Stop();
end;

procedure TNoDelayFiberTests.TestAcceptedAndConnectedHaveNoDelay;
begin
  GNdAccepted := False;
  GNdConnected := False;
  GNdDone := False;
  GPort := PickPort();
  GNdServer := TTcpServer.Create(GPort);
  AssertTrue('start', GNdServer.Start());
  GNdHandler := TNoDelayRecordHandler.Create();
  SpawnFiber(@NdServerFiber, nil);
  SpawnFiber(@NdClientFiber, nil);
  RunScheduler();

  AssertTrue('the server handled one connection', GNdDone);
  AssertTrue('accepted socket has TCP_NODELAY', GNdAccepted);
  AssertTrue('connected socket has TCP_NODELAY', GNdConnected);
  ResetScheduler();
  GNdServer.Free();
  GNdHandler := nil;
end;

initialization
  RegisterTest(TNoDelayFiberTests);
  RegisterTest(THttpOverloadTests);
  RegisterTest(TCrossThreadWakeTests);

end.
