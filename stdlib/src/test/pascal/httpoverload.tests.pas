{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for THttpFiberServer overload handling (card D1, docs/http-server-overload.adoc):
  the admission path, the 503 answer written by the accept loop, the
  OnOverload hook, the active-connection limit, pool refusal when the queue is
  full, and Destroy cancelling idle keep-alive connections.

    * TestRefusesAtConnectionLimitWith503  - complete 503 read from a real socket
    * TestHookReplacesRefusal              - the hook changes the refusal
    * TestKeepAliveCountsOnce              - one keep-alive connection = one count
    * TestPoolRefusalWhenQueueFull         - the pool refuses; complete 503
    * TestDestroyCancelsIdleKeepAlive      - Destroy closes an idle connection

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

  { Marks that it started, then spins (no fibre park, so it holds its pool
    worker) until the test opens the gate or a generous bound passes. }
  TOvSpinHandler = class(IRequestHandler)
    procedure Handle(ARequest: THttpRequest; AResponse: THttpResponse);
  end;

implementation

const
  { Bound on every fibre wait, in FiberSleep(1) steps (about two seconds). }
  WAIT_STEPS  = 2000;
  { Bound on the spin in TOvSpinHandler (a failure-only backstop). }
  SPIN_LIMIT  = 1000000000;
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
  GStarted: Int32;
  GGate: Int32;
  GFreed: Boolean;
  GKeep: TTcpConn;

procedure TOvPathHandler.Handle(ARequest: THttpRequest; AResponse: THttpResponse);
begin
  AResponse.SetText(200, 'text/plain', 'path=' + ARequest.Path);
end;

procedure TOvSpinHandler.Handle(ARequest: THttpRequest; AResponse: THttpResponse);
var
  Guard: Int;
begin
  _AtomicAddInt32(@GStarted, 1);
  Guard := 0;
  while (_AtomicAddInt32(@GGate, 0) = 0) and (Guard < SPIN_LIMIT) do
    Guard := Guard + 1;
  AResponse.SetText(200, 'text/plain', 'spun');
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

{ Wait, bounded, until the spin handler has started. }
function WaitStarted: Boolean;
var
  Steps: Int;
begin
  Steps := 0;
  while (_AtomicAddInt32(@GStarted, 0) = 0) and (Steps < WAIT_STEPS) do
  begin
    FiberSleep(1);
    Steps := Steps + 1;
  end;
  Result := _AtomicAddInt32(@GStarted, 0) <> 0;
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

{ Workers 1, queue 1.  C1's handler spins on the only worker, so C2 is admitted
  and waits in the queue, and C3 finds the queue full: the pool refuses it.
  Opening the gate then lets C1 and C2 finish. }
procedure QueueControllerFiber(AArg: Pointer);
var
  C1, C2, C3: TTcpConn;
begin
  GRaw1 := '';
  GRaw2 := '';
  GRaw3 := '';
  C1 := OvConnect(GPort);
  if C1 <> nil then
    C1.Write(OvGet('/1', False));
  if (C1 = nil) or (not WaitStarted()) or (not WaitActive(1)) then
  begin
    if C1 <> nil then C1.Free();
    _AtomicAddInt32(@GGate, 1);
    GServer.Stop();
    Exit;
  end;
  C2 := OvConnect(GPort);
  if C2 <> nil then
    C2.Write(OvGet('/2', False));
  if (C2 = nil) or (not WaitActive(2)) then
  begin
    if C2 <> nil then C2.Free();
    C1.Free();
    _AtomicAddInt32(@GGate, 1);
    GServer.Stop();
    Exit;
  end;
  C3 := OvConnect(GPort);
  if C3 <> nil then
  begin
    C3.Write(OvGet('/3', False));
    GRaw3 := ReadToEof(C3);
    C3.Free();
  end;
  _AtomicAddInt32(@GGate, 1);
  GRaw1 := ReadToEof(C1);
  GRaw2 := ReadToEof(C2);
  C1.Free();
  C2.Free();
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
begin
  GPort := PickPort();
  GServer := THttpFiberServer.Create(GPort);
  GServer.Workers := 1;
  GServer.QueueCapacity := 1;
  AssertTrue('start', GServer.Start());
  GApp := TOvSpinHandler.Create();
  GStarted := 0;
  GGate := 0;
  SpawnFiber(@ServerFiber, nil);
  SpawnFiber(@QueueControllerFiber, nil);
  RunScheduler();

  AssertTrue('the third connection was refused with a 503',
    StartsStr('HTTP/1.1 503 Service Unavailable' + #13#10, GRaw3));
  AssertTrue('the refusal is complete', EndsStr(#13#10 + 'Service Unavailable', GRaw3));
  AssertTrue('the running connection is answered', EndsStr('spun', GRaw1));
  AssertTrue('the queued connection is answered', EndsStr('spun', GRaw2));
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
  { Destroy runs on the main thread, after the scheduler is idle.  The idle
    connection fibre is parked in a read; Destroy must cancel it and return. }
  GServer.Free();
  GFreed := True;
  AssertTrue('Destroy returned', GFreed);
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
begin
  Ms := RunCrossThreadWake(True);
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

initialization
  RegisterTest(THttpOverloadTests);
  RegisterTest(TCrossThreadWakeTests);

end.
