{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Socket I/O from fibres of a TFiberPool while ANOTHER scheduler runs the
  acceptor and the clients.  The server side of every connection is a fibre of
  an owned TFiberPool (its workers poll the process-global reactor on the
  threads of a TThreadPool); the acceptor and the N clients are fibres of a
  separate scheduler pool.  Each client connects, sends a request, reads the
  reply; each pool fibre reads the request and replies, so every readiness event
  for one pool's fibre is polled and delivered by a worker of either pool.

  Every wait is bounded and the result is asserted from atomics, so a lost
  wake-up fails the test instead of hanging the runner.  Ports are ephemeral. }

unit FiberPoolIo.Tests;

interface

uses
  blaise.testing, SysUtils, async.fibers, async.io, async.executors,
  async.reactor, Net.Sockets, runtime.atomic;

type
  TFiberPoolIoTests = class(TTestCase)
  private
    procedure RunScenario(ASchedWorkers, APoolWorkers, AClients, ARounds: Int;
      ATimed: Boolean);
  published
    procedure TestPoolServes_MultiWorkerClients;
    procedure TestPoolServes_MultiWorkerClients_Timed;
    procedure TestPoolServes_ManyConnections;
    procedure TestPoolServes_SingleWorkerClients;
    procedure TestPoolServes_SingleWorkerClients_Timed;
  end;

implementation

const
  {$IFDEF LINUX}
  RLIMIT_NOFILE_ = 7;
  {$ELSE}
  RLIMIT_NOFILE_ = 8;
  {$ENDIF}
  LIMIT_MS = 60000;

type
  TRLimit = record
    RlimCur: UInt64;
    RlimMax: UInt64;
  end;

function c_setrlimit(AResource: Int32; ARlim: Pointer): Int32;
  external name 'setrlimit';
function c_getrlimit(AResource: Int32; ARlim: Pointer): Int32;
  external name 'getrlimit';
function c_close_fd(AFd: Int32): Int32; external name 'close';

var
  GListenFd: Int;
  GPort: UInt16;
  GServed: Int32;       { requests answered by pool fibres }
  GReplied: Int32;      { replies a client read correctly }
  GFailed: Int32;       { client or server I/O errors }
  GAccepted: Int32;
  GSubmitFail: Int32;
  GWant: Int;
  GRounds: Int;
  GTimed: Boolean;
  GPool: TFiberPool;
  GLastN: Int64;        { the last failing I/O result, for the report }
  GLastWhere: Int32;
  GSrvTasks: array[0..4095] of TFiberTask;   { server fibres, to cancel on a hang }
  GSrvCount: Int32;
  GCliTasks: array of TFiberTask;
  GAccTask: TFiberTask;
  GTimedOut: Int32;
  GDeadline: Int64;

function RaiseFdLimit(ADesired: UInt64): UInt64;
var
  Rl: TRLimit;
begin
  if c_getrlimit(RLIMIT_NOFILE_, @Rl) <> 0 then
    Exit(0);
  if ADesired > Rl.RlimMax then
    Rl.RlimCur := Rl.RlimMax
  else
    Rl.RlimCur := ADesired;
  c_setrlimit(RLIMIT_NOFILE_, @Rl);
  if c_getrlimit(RLIMIT_NOFILE_, @Rl) <> 0 then
    Exit(0);
  Result := Rl.RlimCur;
end;

{ AErr receives the failing result (a negative kernel error, 0 for EOF,
  IO_ETIMEDOUT for a deadline); 1 when the call succeeded. }
function RecvFullE(AFd: Int; ABuf: Pointer; ALen: Int; var AErr: Int64): Boolean;
var
  Got: Int;
  N: Int64;
begin
  AErr := 1;
  Got := 0;
  while Got < ALen do
  begin
    if GTimed then
      N := FiberRecvT(AFd, Pointer(UInt(ABuf) + UInt(Got)), ALen - Got, 30000)
    else
      N := FiberRecv(AFd, Pointer(UInt(ABuf) + UInt(Got)), ALen - Got);
    if N <= 0 then
    begin
      AErr := N;
      GLastN := N;
      GLastWhere := 1;
      Exit(False);
    end;
    Got := Got + Int(N);
  end;
  Result := True;
end;

function RecvFull(AFd: Int; ABuf: Pointer; ALen: Int): Boolean;
var
  Err: Int64;
begin
  Result := RecvFullE(AFd, ABuf, ALen, Err);
end;

function SendFullE(AFd: Int; ABuf: Pointer; ALen: Int; var AErr: Int64): Boolean;
var
  Sent: Int;
  N: Int64;
begin
  AErr := 1;
  Sent := 0;
  while Sent < ALen do
  begin
    if GTimed then
      N := FiberSendT(AFd, Pointer(UInt(ABuf) + UInt(Sent)), ALen - Sent, 30000)
    else
      N := FiberSend(AFd, Pointer(UInt(ABuf) + UInt(Sent)), ALen - Sent);
    if N <= 0 then
    begin
      AErr := N;
      GLastN := N;
      GLastWhere := 2;
      Exit(False);
    end;
    Sent := Sent + Int(N);
  end;
  Result := True;
end;

function SendFull(AFd: Int; ABuf: Pointer; ALen: Int): Boolean;
var
  Err: Int64;
begin
  Result := SendFullE(AFd, ABuf, ALen, Err);
end;

{ The server side of one connection, run as a fibre of the fibre pool. }
procedure ServeConn(AFd: Int);
var
  Req, Rep: array[0..7] of Byte;
  R, Slot: Int;
  Ok: Boolean;
begin
  Slot := _AtomicAddInt32(@GSrvCount, 1);
  if Slot < 4096 then
    GSrvTasks[Slot] := CurrentFiberTask();
  Ok := True;
  R := 0;
  while Ok and (R < GRounds) do
  begin
    Ok := RecvFull(AFd, @Req[0], 8);
    if Ok then
    begin
      Rep[0] := Req[0] + 1;
      Rep[1] := Req[1];
      Rep[2] := Req[2];
      Rep[3] := Req[3];
      Rep[4] := Req[4];
      Rep[5] := Req[5];
      Rep[6] := Req[6];
      Rep[7] := Req[7];
      Ok := SendFull(AFd, @Rep[0], 8);
    end;
    R := R + 1;
  end;
  if Ok then
    _AtomicAddInt32(@GServed, 1)
  else
    _AtomicAddInt32(@GFailed, 1);
  c_close_fd(AFd);
end;

function MakeServeTask(AFd: Int): TTaskProc;
begin
  Result := procedure begin ServeConn(AFd); end;
end;

procedure AcceptorBody(AArg: Pointer);
var
  Fd: Int;
begin
  { Also stops once every client has finished: a connection the kernel dropped
    before it was accepted (see ClientBody) is never accepted, so waiting for
    GWant accepts alone would wait forever. }
  while (_AtomicAddInt32(@GAccepted, 0) < GWant) and
        (_AtomicAddInt32(@GReplied, 0) + _AtomicAddInt32(@GFailed, 0) < GWant) do
  begin
    Fd := FiberAcceptT(GListenFd, 1000);
    if Fd >= 0 then
    begin
      _AtomicAddInt32(@GAccepted, 1);
      if not GPool.TrySubmit(MakeServeTask(Fd)) then
      begin
        _AtomicAddInt32(@GSubmitFail, 1);
        c_close_fd(Fd);
      end;
    end
    else if Fd <> IO_ETIMEDOUT then
    begin
      _AtomicAddInt32(@GFailed, 1);
      Exit;
    end;
  end;
end;

procedure ClientBody(AArg: Pointer);
var
  Fd, Rc, R, Attempt, Resets: Int;
  SA: TSockAddrIn;
  Req, Rep: array[0..7] of Byte;
  Ok, Redo: Boolean;
  Err: Int64;
begin
  Resets := 0;
  Redo := True;
  while Redo do
  begin
    Redo := False;
    Fd := Socket(AF_INET, SOCK_STREAM, 0);
    if Fd < 0 then
    begin
      _AtomicAddInt32(@GFailed, 1);
      Exit;
    end;
    FillSockAddr(SA, INADDR_LOOPBACK, GPort);
    { A burst of connects can overflow the listener's accept queue (macOS caps
      the backlog at 128): the refused or reset attempt is retried on a new
      socket. }
    Rc := -1;
    Attempt := 0;
    while (Rc <> 0) and (Attempt < 50) do
    begin
      if Attempt > 0 then
      begin
        c_close_fd(Fd);
        FiberSleep(20);
        Fd := Socket(AF_INET, SOCK_STREAM, 0);
        if Fd < 0 then
          Break;
      end;
      SetNonBlocking(Fd);
      if GTimed then
        Rc := FiberConnectT(Fd, @SA, 16, 30000)
      else
        Rc := FiberConnect(Fd, @SA, 16);
      Attempt := Attempt + 1;
    end;
    if (Fd < 0) or (Rc <> 0) then
    begin
      GLastN := Rc;
      GLastWhere := 3;
      _AtomicAddInt32(@GFailed, 1);
      if Fd >= 0 then
        c_close_fd(Fd);
      Exit;
    end;
    Ok := True;
    Err := 1;
    R := 0;
    while Ok and (R < GRounds) do
    begin
      Req[0] := Byte(R);
      Req[1] := Byte(Int(UInt(AArg)) and 255);
      Req[2] := 0; Req[3] := 0; Req[4] := 0; Req[5] := 0; Req[6] := 0; Req[7] := 0;
      Ok := SendFullE(Fd, @Req[0], 8, Err);
      if Ok then
        Ok := RecvFullE(Fd, @Rep[0], 8, Err);
      if Ok and ((Rep[0] <> Byte(Req[0] + 1)) or (Rep[1] <> Req[1])) then
        Ok := False;
      if not Ok then
        Break;
      R := R + 1;
    end;
    { macOS can reset a connection that connect() already reported as
      established, before the server's accept() ever returns it, when the host
      is busy (reproduced with a plain C client and listener, no Blaise code:
      a few of 100 loopback connections in a burst under CPU load).  The
      server never sees such a connection, so the client does what any
      client does: connect again.  Only a reset on the first request counts;
      a reset later in a connection, a short reply or a timeout is a failure. }
    if (not Ok) and (R = 0) and (Err < 0) and (Err <> IO_ETIMEDOUT) and
       (Resets < 20) then
    begin
      Resets := Resets + 1;
      c_close_fd(Fd);
      Redo := True;
    end;
  end;
  if Ok then
    _AtomicAddInt32(@GReplied, 1)
  else
    _AtomicAddInt32(@GFailed, 1);
  c_close_fd(Fd);
end;

function AllDone: Boolean;
begin
  Result := (_AtomicAddInt32(@GReplied, 0) + _AtomicAddInt32(@GFailed, 0) >= GWant)
    and (_AtomicAddInt32(@GServed, 0) + _AtomicAddInt32(@GFailed, 0) >= GWant);
end;

{ Cancel every fibre of the scenario: a hung run is reported, not waited for. }
procedure CancelAll;
var
  I, N: Int;
begin
  FiberCancel(GAccTask);
  for I := 0 to Length(GCliTasks) - 1 do
    FiberCancel(GCliTasks[I]);
  N := _AtomicAddInt32(@GSrvCount, 0);
  if N > 4096 then
    N := 4096;
  for I := 0 to N - 1 do
    FiberCancel(GSrvTasks[I]);
end;

{ Single-worker scheduler variant: a fibre of the same scheduler watches the
  deadline. }
procedure WatchdogBody(AArg: Pointer);
begin
  while (not AllDone()) and (MonotonicNowNs() < GDeadline) do
    FiberSleep(20);
  if not AllDone() then
  begin
    GTimedOut := 1;
    CancelAll();
  end;
end;

procedure TFiberPoolIoTests.RunScenario(ASchedWorkers, APoolWorkers, AClients,
  ARounds: Int; ATimed: Boolean);
var
  Sched: TSchedPool;
  I: Int;
  Soft: UInt64;
begin
  {$IFDEF DARWIN}
  { macOS caps the accept backlog at 128; a connection that overflows it is reset
    after its connect has already succeeded, which is not what this test probes }
  if AClients > 100 then
    AClients := 100;
  {$ENDIF}
  Soft := RaiseFdLimit(UInt64(2 * AClients + 200));
  if (Soft = 0) or (Soft < UInt64(2 * AClients + 100)) then
    AClients := Int((Soft - 100) div 2);
  if AClients < 50 then
  begin
    Ignore('fd limit too low for a meaningful run');
    Exit;
  end;
  GWant := AClients;
  GRounds := ARounds;
  GTimed := ATimed;
  GServed := 0;
  GReplied := 0;
  GFailed := 0;
  GAccepted := 0;
  GSubmitFail := 0;
  GLastN := 0;
  GLastWhere := 0;
  GSrvCount := 0;
  GTimedOut := 0;
  GListenFd := TcpListenEphemeral(INADDR_LOOPBACK, 1024, GPort);
  AssertTrue('listen', GListenFd >= 0);
  SetNonBlocking(GListenFd);
  SetLength(GCliTasks, AClients);
  GDeadline := MonotonicNowNs() + Int64(LIMIT_MS) * Int64(1000000);

  GPool := TFiberPool.Create(TThreadPool.Create(APoolWorkers, 0), 0);
  if ASchedWorkers > 0 then
  begin
    { The scheduler is a pool of its own threads; this thread only watches. }
    Sched := TSchedPool.Create();
    Sched.Start(ASchedWorkers, True);
    GAccTask := Sched.Spawn(@AcceptorBody, nil, 0);
    for I := 0 to AClients - 1 do
      GCliTasks[I] := Sched.Spawn(@ClientBody, Pointer(I), 0);
    while (not AllDone()) and (MonotonicNowNs() < GDeadline) do
      Sleep(2);
    if not AllDone() then
    begin
      GTimedOut := 1;
      CancelAll();
      Sleep(200);
    end;
  end
  else
  begin
    { The default single-worker scheduler on this thread (the THttpFiberTests
      shape): the pool's workers resume fibres that belong to it. }
    Sched := nil;
    GAccTask := SpawnFiber(@AcceptorBody, nil);
    for I := 0 to AClients - 1 do
      GCliTasks[I] := SpawnFiber(@ClientBody, Pointer(I));
    SpawnFiber(@WatchdogBody, nil);
    RunScheduler();
    ResetScheduler();
  end;
  AssertEquals('the run finished within the bound (replied=' +
    IntToStr(_AtomicAddInt32(@GReplied, 0)) + ' served=' +
    IntToStr(_AtomicAddInt32(@GServed, 0)) + ' failed=' +
    IntToStr(_AtomicAddInt32(@GFailed, 0)) + ' last=' + IntToStr(GLastN) + '@' +
    IntToStr(GLastWhere) + ' accepted=' + IntToStr(_AtomicAddInt32(@GAccepted, 0)) +
    ' of ' + IntToStr(AClients) + ')', 0, GTimedOut);
  if Sched <> nil then
    Sched.Shutdown();
  GPool.Free();
  GPool := nil;
  c_close_fd(GListenFd);
  AssertEquals('no I/O failure (last result ' + IntToStr(GLastN) + ' at ' +
    IntToStr(GLastWhere) + ')', 0, _AtomicAddInt32(@GFailed, 0));
  AssertEquals('every client got its replies', AClients,
    _AtomicAddInt32(@GReplied, 0));
  AssertEquals('every connection was served by the pool', AClients,
    _AtomicAddInt32(@GServed, 0));
  AssertEquals('no admission failure', 0, _AtomicAddInt32(@GSubmitFail, 0));
end;

procedure TFiberPoolIoTests.TestPoolServes_MultiWorkerClients;
begin
  Self.RunScenario(3, 4, 400, 1, False);
end;

procedure TFiberPoolIoTests.TestPoolServes_MultiWorkerClients_Timed;
begin
  Self.RunScenario(3, 4, 400, 1, True);
end;

procedure TFiberPoolIoTests.TestPoolServes_ManyConnections;
begin
  Self.RunScenario(2, 4, 1000, 3, True);
end;

procedure TFiberPoolIoTests.TestPoolServes_SingleWorkerClients;
begin
  Self.RunScenario(0, 4, 1000, 1, False);
end;

procedure TFiberPoolIoTests.TestPoolServes_SingleWorkerClients_Timed;
begin
  Self.RunScenario(0, 4, 1000, 1, True);
end;

initialization
  RegisterTest(TFiberPoolIoTests);

end.
