{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Bind and Unbind (card B5).

  OWNER: card B5.  Self-registers via the initialization section.

  A bound fibre must resume on the OS thread it bound on, after a yield, a
  sleep, a socket wait and a lock wait, while peers steal work and other
  fibres churn on the same pool.  Every wait here is bounded: a polling loop
  has a deadline, a fibre loop an iteration cap.  The assertions read atomic
  counters, never the order of output.  The multi-worker tests use an
  own-threads pool of three workers; the busy-thread test uses one worker so
  that the busy thread is certain. }

unit Bind.Tests;

interface

uses
  blaise.testing, SysUtils, async.fibers, async.errors, async.thread,
  async.sync, async.mutex, async.io, async.reactor, runtime.atomic,
  runtime.fibretable;

type
  TBindTests = class(TTestCase)
  private
    procedure RunBoundMode(AMode: Int);
    procedure RunCancelBound(AKind: Int);
  published
    procedure TestPoolFibre_BindResumesOnSameThread_Yield;
    procedure TestPoolFibre_BindResumesOnSameThread_Sleep;
    procedure TestPoolFibre_BindResumesOnSameThread_Socket;
    procedure TestPoolFibre_BindResumesOnSameThread_Lock;
    procedure TestControl_SocketUnbound;
    procedure TestUnboundFibres_MigrateFreely;
    procedure TestNestedBind_OnlyOutermostUnbindReleases;
    procedure TestUnmatchedUnbind_Raises_PoolFibre;
    procedure TestDedicatedContext_BindUnbind;
    procedure TestRootContext_BindUnbind;
    procedure TestForeignHandle_Raises;
    procedure TestCancelBoundParked_Event;
    procedure TestCancelBoundParked_Sleep;
    procedure TestCancelBoundParked_Lock;
    procedure TestControl_CancelUnbound_Event;
    procedure TestControl_CancelUnbound_Sleep;
    procedure TestBusyBoundThread_DelaysFibreAndIsCounted;
    procedure TestSingleWorkerScheduler_BindCounts;
    procedure TestWorker_PinnedMutexIsInitialised;
    procedure TestBoundFibres_ResumeStorm_NoCorruption;
  end;

implementation

const
  MODE_YIELD  = 1;
  MODE_SLEEP  = 2;
  MODE_SOCKET = 3;
  MODE_LOCK   = 4;

  CANCEL_EVENT = 1;
  CANCEL_SLEEP = 2;
  CANCEL_LOCK  = 3;

  NBOUND = 4;
  NCHURN = 4;
  NITER  = 60;
  AF_UNIX = 1;
  SOCK_STREAM_ = 1;

function pthread_self: Int64; external name 'pthread_self';
function c_socketpair(ADomain, AType, AProtocol: Int32; ASv: Pointer): Int32;
  external name 'socketpair';
function c_close_fd(AFd: Int32): Int32; external name 'close';
function c_mutex_lock(AM: Pointer): Int32; external name 'pthread_mutex_lock';
function c_mutex_unlock(AM: Pointer): Int32; external name 'pthread_mutex_unlock';

var
  GMode: Int;
  GStop: Int32;
  GMismatch: Int32;
  GIoErr: Int32;
  GIoLast: Int64;
  GSent: array[0..7] of Int32;
  GRecvd: array[0..7] of Int32;
  GRecvFail: Int32;
  GBoundDone: Int32;
  GFdA: array[0..7] of Int;
  GFdB: array[0..7] of Int;
  GMtx: TMutex;
  GTidLock: Int64;
  GTids: array[0..63] of Int64;
  GTidCount: Int;

  GParked: Int32;
  GRaised: Int32;
  GRaisedSameThread: Int32;
  GTidAtBind: Int64;
  GCancelDone: Int32;
  GEvent: TFiberEvent;

  GADone: Int32;
  GBResumedAfterA: Int32;
  GBSameThread: Int32;

  GFlag: Int32;
  GFlag2: Int32;
  GDoBind: Boolean;
  GStormTasks: array[0..7] of TFiberTask;
  GStormStop: Int32;
  GTermAt: Int64;
  GDoneAt: Int64;

{ --- helpers ---------------------------------------------------------------- }

{ Wait (bounded) until the counter at AFlag reaches AWant.  The test thread is
  not a fibre, so FiberSleep is an OS sleep. }
function WaitFlag(AFlag: Pointer; AWant: Int32; AMs: Int64): Boolean;
var
  Deadline: Int64;
begin
  Deadline := MonotonicNowNs() + AMs * Int64(1000000);
  while (_AtomicAddInt32(AFlag, 0) < AWant) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  Result := _AtomicAddInt32(AFlag, 0) >= AWant;
end;

function WaitDrained(APool: TSchedPool; AMs: Int64): Boolean;
var
  Deadline: Int64;
begin
  Deadline := MonotonicNowNs() + AMs * Int64(1000000);
  while (APool.LiveCount() > 0) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  Result := APool.LiveCount() = 0;
end;

procedure TidLockAcquire;
begin
  while not _AtomicCASPtr(@GTidLock, Pointer(0), Pointer(1)) do
    ;
end;

procedure TidLockRelease;
begin
  GTidLock := 0;
  _AtomicAddInt32(@GStop, 0);
end;

{ Record the calling OS thread in the shared set of distinct threads. }
procedure NoteTid;
var
  Tid: Int64;
  I: Int;
  Seen: Boolean;
begin
  Tid := pthread_self();
  TidLockAcquire();
  Seen := False;
  for I := 0 to GTidCount - 1 do
    if GTids[I] = Tid then
      Seen := True;
  if (not Seen) and (GTidCount < 64) then
  begin
    GTids[GTidCount] := Tid;
    GTidCount := GTidCount + 1;
  end;
  TidLockRelease();
end;

procedure ResetCounters;
var
  I: Int;
begin
  GStop := 0;
  GMismatch := 0;
  GIoErr := 0;
  for I := 0 to 7 do
  begin
    GSent[I] := 0;
    GRecvd[I] := 0;
  end;
  GBoundDone := 0;
  GTidCount := 0;
  GTidLock := 0;
  GParked := 0;
  GRaised := 0;
  GRaisedSameThread := 0;
  GTidAtBind := 0;
  GCancelDone := 0;
  GADone := 0;
  GBResumedAfterA := 0;
  GBSameThread := 0;
  GFlag := 0;
  GFlag2 := 0;
end;

function MakePair(out AFd0, AFd1: Int): Boolean;
var
  Sv: array[0..1] of Int32;
begin
  Sv[0] := -1;
  Sv[1] := -1;
  if c_socketpair(AF_UNIX, SOCK_STREAM_, 0, @Sv[0]) <> 0 then
    Exit(False);
  AFd0 := Sv[0];
  AFd1 := Sv[1];
  Result := True;
end;

{ Unbound background load: keeps every worker busy and stealing. }
procedure ChurnBody(AArg: Pointer);
var
  Deadline: Int64;
begin
  Deadline := MonotonicNowNs() + Int64(30000000000);
  while (_AtomicAddInt32(@GStop, 0) = 0) and (MonotonicNowNs() < Deadline) do
  begin
    NoteTid();
    FiberYield();
    { A real sleep, not a bare yield: a worker whose deque is never empty does
      not look at the pool's injector, so fibres that only yield would keep a
      freshly spawned fibre from ever starting. }
    FiberSleep(1);
  end;
end;

{ --- bound fibre resumes on the same thread ---------------------------------- }

procedure BoundBody(AArg: Pointer);
var
  H: IThread;
  Tid: Int64;
  I, Idx: Int;
  Buf: array[0..7] of Byte;
  N: Int64;
begin
  Idx := Int32(AArg);
  H := CurrentThread();
  if GDoBind then
    H.Bind();
  Tid := pthread_self();
  for I := 1 to NITER do
  begin
    if GMode = MODE_YIELD then
      FiberYield()
    else if GMode = MODE_SLEEP then
      FiberSleep(1)
    else if GMode = MODE_SOCKET then
    begin
      N := FiberRecvT(GFdA[Idx], @Buf[0], 1, 5000);
      if N = 1 then
        GRecvd[Idx] := GRecvd[Idx] + 1
      else
      begin
        GIoLast := N;
        GRecvFail := Idx * 1000 + I;
        _AtomicAddInt32(@GIoErr, 1);
      end;
    end
    else
    begin
      GMtx.Lock();
      GMtx.Unlock();
    end;
    if GDoBind and (pthread_self() <> Tid) then
      _AtomicAddInt32(@GMismatch, 1);
  end;
  if GDoBind then
    H.Unbind();
  _AtomicAddInt32(@GBoundDone, 1);
end;

{ Sends one byte per iteration to bound fibre AArg, a little apart so the
  receiver parks on the reactor each time. }
procedure FeederBody(AArg: Pointer);
var
  I: Int;
  B: Byte;
  N: Int64;
begin
  B := 65;
  for I := 1 to NITER do
  begin
    FiberSleep(1);
    N := FiberSend(GFdB[Int32(AArg)], @B, 1);
    GSent[Int32(AArg)] := GSent[Int32(AArg)] + 1;
    if N <> 1 then
    begin
      GIoLast := N;
      _AtomicAddInt32(@GIoErr, 1);
    end;
  end;
end;

{ Holds the mutex across a short sleep, again and again, so the bound fibres
  park on it and are woken by an unlock on another worker. }
procedure ContenderBody(AArg: Pointer);
var
  I: Int;
begin
  I := 0;
  while (_AtomicAddInt32(@GStop, 0) = 0) and (I < 100000) do
  begin
    GMtx.Lock();
    FiberSleep(1);
    GMtx.Unlock();
    FiberYield();
    I := I + 1;
  end;
end;

procedure TBindTests.RunBoundMode(AMode: Int);
var
  P: TSchedPool;
  I: Int;
  Ok, Drained, PairsOk: Boolean;
begin
  ResetCounters();
  GMode := AMode;
  GMtx := TMutex.Create();
  PairsOk := True;
  if AMode = MODE_SOCKET then
    for I := 0 to NBOUND - 1 do
      if MakePair(GFdA[I], GFdB[I]) then
      begin
        SetNonBlocking(GFdA[I]);
        SetNonBlocking(GFdB[I]);
      end
      else
        PairsOk := False;
  AssertTrue('socketpairs made', PairsOk);
  P := TSchedPool.Create();
  P.Start(3, True);
  for I := 0 to NCHURN - 1 do
    P.Spawn(@ChurnBody, nil, 0);
  for I := 0 to NBOUND - 1 do
    P.Spawn(@BoundBody, Pointer(I), 0);
  if AMode = MODE_SOCKET then
    for I := 0 to NBOUND - 1 do
      P.Spawn(@FeederBody, Pointer(I), 0);
  if AMode = MODE_LOCK then
    P.Spawn(@ContenderBody, nil, 0);
  Ok := WaitFlag(@GBoundDone, NBOUND, 60000);
  _AtomicAddInt32(@GStop, 1);
  Drained := WaitDrained(P, 15000);
  P.Shutdown();
  if AMode = MODE_SOCKET then
    for I := 0 to NBOUND - 1 do
    begin
      c_close_fd(GFdA[I]);
      c_close_fd(GFdB[I]);
    end;
  GMtx.Free();
  AssertTrue('every bound fibre finished', Ok);
  AssertTrue('the pool drained', Drained);
  AssertEquals('socket I/O errors (last result ' + IntToStr(GIoLast) +
    ' at ' + IntToStr(GRecvFail) + ' sent=' + IntToStr(GSent[GRecvFail div 1000]) +
    ' recvd=' + IntToStr(GRecvd[GRecvFail div 1000]) + ')', 0,
    _AtomicAddInt32(@GIoErr, 0));
  AssertEquals('no bound fibre ever resumed on another thread', 0,
    _AtomicAddInt32(@GMismatch, 0));
end;

procedure TBindTests.TestControl_SocketUnbound;
begin
  GDoBind := False;
  Self.RunBoundMode(MODE_SOCKET);
end;

procedure TBindTests.TestPoolFibre_BindResumesOnSameThread_Yield;
begin
  GDoBind := True;
  Self.RunBoundMode(MODE_YIELD);
end;

procedure TBindTests.TestPoolFibre_BindResumesOnSameThread_Sleep;
begin
  GDoBind := True;
  Self.RunBoundMode(MODE_SLEEP);
end;

procedure TBindTests.TestPoolFibre_BindResumesOnSameThread_Socket;
begin
  GDoBind := True;
  Self.RunBoundMode(MODE_SOCKET);
end;

procedure TBindTests.TestPoolFibre_BindResumesOnSameThread_Lock;
begin
  GDoBind := True;
  Self.RunBoundMode(MODE_LOCK);
end;

{ --- unbound fibres migrate --------------------------------------------------- }

procedure UnboundBody(AArg: Pointer);
var
  I: Int;
  Limit: Int64;
begin
  for I := 1 to NITER do
  begin
    NoteTid();
    { Work for a moment so that an idle peer has something to steal. }
    Limit := MonotonicNowNs() + Int64(300000);
    while MonotonicNowNs() < Limit do
      ;
    FiberYield();
    FiberSleep(1);
  end;
  _AtomicAddInt32(@GBoundDone, 1);
end;

procedure TBindTests.TestUnboundFibres_MigrateFreely;
var
  P: TSchedPool;
  I: Int;
  Ok, Drained: Boolean;
begin
  ResetCounters();
  P := TSchedPool.Create();
  P.Start(3, True);
  for I := 0 to NCHURN - 1 do
    P.Spawn(@ChurnBody, nil, 0);
  for I := 0 to NBOUND - 1 do
    P.Spawn(@UnboundBody, nil, 0);
  Ok := WaitFlag(@GBoundDone, NBOUND, 60000);
  _AtomicAddInt32(@GStop, 1);
  Drained := WaitDrained(P, 15000);
  P.Shutdown();
  AssertTrue('every fibre finished', Ok);
  AssertTrue('the pool drained', Drained);
  AssertTrue('unbound fibres ran on more than one worker thread',
    GTidCount > 1);
end;

{ --- nesting and the fibre table ---------------------------------------------- }

procedure NestedBody(AArg: Pointer);
var
  H: IThread;
  T: TFiberTask;
  Tid: Int64;
  Raised: Boolean;
begin
  H := CurrentThread();
  T := CurrentFiberTask();
  Tid := pthread_self();
  if (T.TabEntry <> nil) and ((T.TabEntry^.Flags and FFLAG_BOUND) <> 0) then
    _AtomicAddInt32(@GMismatch, 1);
  H.Bind();
  H.Bind();
  if FiberBindDepth() <> 2 then
    _AtomicAddInt32(@GMismatch, 10);
  if (T.TabEntry <> nil) and ((T.TabEntry^.Flags and FFLAG_BOUND) = 0) then
    _AtomicAddInt32(@GMismatch, 100);
  if (T.TabEntry <> nil) and (T.TabEntry^.BoundOsThread <> FibreOsThreadId()) then
    _AtomicAddInt32(@GMismatch, 1000);
  FiberYield();
  H.Unbind();
  { Still bound: only the outermost Unbind releases. }
  if FiberBindDepth() <> 1 then
    _AtomicAddInt32(@GMismatch, 10000);
  if (T.TabEntry <> nil) and ((T.TabEntry^.Flags and FFLAG_BOUND) = 0) then
    _AtomicAddInt32(@GMismatch, 100000);
  FiberYield();
  if pthread_self() <> Tid then
    _AtomicAddInt32(@GMismatch, 1000000);
  H.Unbind();
  if FiberBindDepth() <> 0 then
    _AtomicAddInt32(@GMismatch, 10000000);
  if (T.TabEntry <> nil) and ((T.TabEntry^.Flags and FFLAG_BOUND) <> 0) then
    _AtomicAddInt32(@GMismatch, 100000000);
  if (T.TabEntry <> nil) and (T.TabEntry^.BoundOsThread <> 0) then
    _AtomicAddInt32(@GMismatch, 2);
  Raised := False;
  try
    H.Unbind();
  except
    on E: EThreadError do
      Raised := True;
  end;
  if not Raised then
    _AtomicAddInt32(@GMismatch, 4);
  _AtomicAddInt32(@GFlag, 1);
end;

procedure TBindTests.TestNestedBind_OnlyOutermostUnbindReleases;
var
  P: TSchedPool;
  Ok: Boolean;
begin
  ResetCounters();
  P := TSchedPool.Create();
  P.Start(2, True);
  P.Spawn(@ChurnBody, nil, 0);
  P.Spawn(@NestedBody, nil, 0);
  Ok := WaitFlag(@GFlag, 1, 30000);
  _AtomicAddInt32(@GStop, 1);
  WaitDrained(P, 15000);
  P.Shutdown();
  AssertTrue('the nesting fibre finished', Ok);
  AssertEquals('depth, table flag and thread as expected', 0,
    _AtomicAddInt32(@GMismatch, 0));
end;

{ --- unmatched Unbind on a pool fibre ---------------------------------------- }

procedure UnmatchedBody(AArg: Pointer);
var
  H: IThread;
  Raised: Boolean;
begin
  H := CurrentThread();
  Raised := False;
  try
    H.Unbind();
  except
    on E: EThreadError do
      Raised := True;
  end;
  if Raised then
    _AtomicAddInt32(@GFlag, 1);
  H.Bind();
  H.Unbind();
  Raised := False;
  try
    H.Unbind();
  except
    on E: EThreadError do
      Raised := True;
  end;
  if Raised then
    _AtomicAddInt32(@GFlag, 1);
  _AtomicAddInt32(@GFlag2, 1);
end;

procedure TBindTests.TestUnmatchedUnbind_Raises_PoolFibre;
var
  P: TSchedPool;
  Ok: Boolean;
begin
  ResetCounters();
  P := TSchedPool.Create();
  P.Start(2, True);
  P.Spawn(@UnmatchedBody, nil, 0);
  Ok := WaitFlag(@GFlag2, 1, 30000);
  WaitDrained(P, 15000);
  P.Shutdown();
  AssertTrue('fibre finished', Ok);
  AssertEquals('both unmatched Unbinds raised EThreadError', 2,
    _AtomicAddInt32(@GFlag, 0));
end;

{ --- dedicated and root contexts ----------------------------------------------- }

procedure DedicatedBody(AArg: Pointer);
var
  H: IThread;
  Raised: Boolean;
begin
  H := CurrentThread();
  H.Bind();
  H.Bind();
  H.Unbind();
  H.Unbind();
  Raised := False;
  try
    H.Unbind();
  except
    on E: EThreadError do
      Raised := True;
  end;
  if Raised then
    _AtomicAddInt32(@GFlag, 1);
  _AtomicAddInt32(@GFlag2, 1);
end;

procedure TBindTests.TestDedicatedContext_BindUnbind;
var
  H: IThread;
begin
  ResetCounters();
  H := NewDedicatedThread(@DedicatedBody, nil);
  H.Start();
  H.WaitFor();
  AssertEquals('the dedicated context ran', 1, _AtomicAddInt32(@GFlag2, 0));
  AssertEquals('the unmatched Unbind raised', 1, _AtomicAddInt32(@GFlag, 0));
end;

procedure TBindTests.TestRootContext_BindUnbind;
var
  H: IThread;
  Raised: Boolean;
begin
  H := CurrentThread();
  H.Bind();
  H.Bind();
  H.Unbind();
  H.Unbind();
  Raised := False;
  try
    H.Unbind();
  except
    on E: EThreadError do
      Raised := True;
  end;
  AssertTrue('an unmatched Unbind on a root context raises', Raised);
end;

procedure TBindTests.TestForeignHandle_Raises;
var
  P: TSchedPool;
  H: IThread;
  Raised: Boolean;
begin
  ResetCounters();
  P := TSchedPool.Create();
  P.Start(1, True);
  H := NewFiberThread(@ChurnBody, nil, P);
  H.Start();
  Raised := False;
  try
    H.Bind();
  except
    on E: EThreadError do
      Raised := True;
  end;
  _AtomicAddInt32(@GStop, 1);
  H.WaitFor();
  H := nil;
  P.Shutdown();
  AssertTrue('Bind on another context''s handle raises EThreadError', Raised);
end;

{ --- cancelling a bound parked fibre ------------------------------------------ }

procedure CancelBody(AArg: Pointer);
var
  H: IThread;
begin
  H := CurrentThread();
  if GDoBind then
    H.Bind();
  GTidAtBind := pthread_self();
  try
    try
      _AtomicAddInt32(@GParked, 1);
      if Int32(AArg) = CANCEL_EVENT then
        GEvent.Wait()
      else if Int32(AArg) = CANCEL_SLEEP then
        FiberSleep(100000)
      else
      begin
        GMtx.Lock();
        GMtx.Unlock();
      end;
      _AtomicAddInt32(@GFlag, 1);            { the wait returned: not expected }
    except
      on E: EFiberCancelled do
      begin
        _AtomicAddInt32(@GRaised, 1);
        if pthread_self() = GTidAtBind then
          _AtomicAddInt32(@GRaisedSameThread, 1);
      end;
    end;
  finally
    if GDoBind then
      H.Unbind();
    GDoneAt := MonotonicNowNs();
    _AtomicAddInt32(@GCancelDone, 1);
  end;
end;

procedure TBindTests.RunCancelBound(AKind: Int);
var
  P: TSchedPool;
  H: IThread;
  I: Int;
  Ok: Boolean;
begin
  ResetCounters();
  GDoneAt := 0;
  GEvent := TFiberEvent.Create();
  GMtx := TMutex.Create();
  GMtx.Lock();                  { held by the test thread: Lock parks the fibre }
  P := TSchedPool.Create();
  P.Start(3, True);
  for I := 0 to NCHURN - 1 do
    P.Spawn(@ChurnBody, nil, 0);
  H := NewFiberThread(@CancelBody, Pointer(AKind), P);
  H.Start();
  Ok := WaitFlag(@GParked, 1, 30000);
  FiberSleep(50);               { let it park }
  GTermAt := MonotonicNowNs();
  H.Terminate();
  if Ok then
    Ok := WaitFlag(@GCancelDone, 1, 30000);
  _AtomicAddInt32(@GStop, 1);
  WaitDrained(P, 15000);
  H := nil;
  P.Shutdown();
  GMtx.Unlock();
  GMtx.Free();
  GEvent.Free();
  AssertTrue('the bound fibre reached its wait and finished (parked=' +
    IntToStr(_AtomicAddInt32(@GParked, 0)) + ' raised=' +
    IntToStr(_AtomicAddInt32(@GRaised, 0)) + ' done=' +
    IntToStr(_AtomicAddInt32(@GCancelDone, 0)) + ' returned=' +
    IntToStr(_AtomicAddInt32(@GFlag, 0)) + ' ms=' +
    IntToStr((GDoneAt - GTermAt) div Int64(1000000)) + ' bind=' +
    BoolToStr(GDoBind) + ')', Ok);
  AssertEquals('the wait did not return normally', 0,
    _AtomicAddInt32(@GFlag, 0));
  AssertEquals('EFiberCancelled raised once', 1, _AtomicAddInt32(@GRaised, 0));
  if GDoBind then
    AssertEquals('raised on the bound OS thread', 1,
      _AtomicAddInt32(@GRaisedSameThread, 0));
end;

procedure TBindTests.TestControl_CancelUnbound_Event;
begin
  GDoBind := False;
  Self.RunCancelBound(CANCEL_EVENT);
end;

procedure TBindTests.TestControl_CancelUnbound_Sleep;
begin
  GDoBind := False;
  Self.RunCancelBound(CANCEL_SLEEP);
end;

procedure TBindTests.TestCancelBoundParked_Event;
begin
  GDoBind := True;
  Self.RunCancelBound(CANCEL_EVENT);
end;

procedure TBindTests.TestCancelBoundParked_Sleep;
begin
  GDoBind := True;
  Self.RunCancelBound(CANCEL_SLEEP);
end;

procedure TBindTests.TestCancelBoundParked_Lock;
begin
  GDoBind := True;
  Self.RunCancelBound(CANCEL_LOCK);
end;

{ --- a busy bound thread delays the fibre and the counter shows it -------------- }

procedure BoundWaiterBody(AArg: Pointer);
var
  H: IThread;
  Tid: Int64;
begin
  H := CurrentThread();
  H.Bind();
  Tid := pthread_self();
  _AtomicAddInt32(@GParked, 1);
  GEvent.Wait();
  if _AtomicAddInt32(@GADone, 0) = 1 then
    _AtomicAddInt32(@GBResumedAfterA, 1);
  if pthread_self() = Tid then
    _AtomicAddInt32(@GBSameThread, 1);
  H.Unbind();
  _AtomicAddInt32(@GFlag, 1);
end;

{ Runs on the only worker: wakes the bound fibre, then keeps the worker busy
  without yielding for a while, so the woken fibre has to wait for it. }
procedure BusyBody(AArg: Pointer);
var
  Limit: Int64;
begin
  GEvent.Signal();
  Limit := MonotonicNowNs() + Int64(80000000);
  while MonotonicNowNs() < Limit do
    ;
  _AtomicAddInt32(@GADone, 1);
end;

procedure TBindTests.TestBusyBoundThread_DelaysFibreAndIsCounted;
var
  P: TSchedPool;
  Before: Int64;
  Ok: Boolean;
begin
  ResetCounters();
  GEvent := TFiberEvent.Create();
  P := TSchedPool.Create();
  P.Start(1, True);
  Before := BoundDelayedCount();
  P.Spawn(@BoundWaiterBody, nil, 0);
  Ok := WaitFlag(@GParked, 1, 30000);
  FiberSleep(50);               { let it park }
  P.Spawn(@BusyBody, nil, 0);
  if Ok then
    Ok := WaitFlag(@GFlag, 1, 30000);
  WaitDrained(P, 15000);
  P.Shutdown();
  GEvent.Free();
  AssertTrue('the bound fibre finished', Ok);
  AssertEquals('it resumed only after the busy fibre finished', 1,
    _AtomicAddInt32(@GBResumedAfterA, 0));
  AssertEquals('on its own thread', 1, _AtomicAddInt32(@GBSameThread, 0));
  AssertTrue('the delay was counted', BoundDelayedCount() > Before);
end;

{ --- the single-worker scheduler ------------------------------------------------ }

procedure SingleBody(AArg: Pointer);
var
  H: IThread;
  Tid: Int64;
  I: Int;
  Raised: Boolean;
begin
  H := CurrentThread();
  H.Bind();
  Tid := pthread_self();
  for I := 1 to 10 do
  begin
    FiberYield();
    if pthread_self() <> Tid then
      _AtomicAddInt32(@GMismatch, 1);
  end;
  H.Unbind();
  Raised := False;
  try
    H.Unbind();
  except
    on E: EThreadError do
      Raised := True;
  end;
  if Raised then
    _AtomicAddInt32(@GFlag, 1);
end;

procedure TBindTests.TestSingleWorkerScheduler_BindCounts;
begin
  ResetCounters();
  SpawnFiber(@SingleBody, nil);
  RunScheduler();
  ResetScheduler();
  AssertEquals('bound and unbound on the single worker', 0,
    _AtomicAddInt32(@GMismatch, 0));
  AssertEquals('an unmatched Unbind raised', 1, _AtomicAddInt32(@GFlag, 0));
end;

{ --- the pinned queue's mutex and a resume storm (card B5c) -------------------- }

{ A zeroed pthread_mutex_t is a valid mutex on glibc but not on macOS, where
  lock fails with EINVAL and excludes nothing.  The pinned queue relies on its
  mutex, so a fresh worker must hold a usable one.  Deterministic on macOS
  against the uninitialised mutex; always passes on Linux. }
procedure TBindTests.TestWorker_PinnedMutexIsInitialised;
var
  W: TWorker;
begin
  W := TWorker.Create();
  AssertEquals('lock succeeds', 0, c_mutex_lock(@W.PinnedMtx[0]));
  AssertEquals('unlock succeeds', 0, c_mutex_unlock(@W.PinnedMtx[0]));
end;

const
  NSTORM_FIBRES = 6;
  NSTORM_ROUNDS = 600;
  NSTORM_THREADS = 3;

{ Each fibre binds, parks (to be woken by the storm, whose resumes are mostly
  spurious), checks it is still on its thread, then unbinds and yields. }
procedure StormBody(AArg: Pointer);
var
  I: Int;
  Tid: Int64;
  H: IThread;
begin
  H := CurrentThread();
  for I := 1 to NSTORM_ROUNDS do
  begin
    H.Bind();
    Tid := pthread_self();
    FiberParkCurrent();
    if pthread_self() <> Tid then
      _AtomicAddInt32(@GMismatch, 1);
    H.Unbind();
    if (I and 3) = 0 then
      FiberYield();
  end;
  _AtomicAddInt32(@GBoundDone, 1);
end;

{ A plain OS thread resuming every storm fibre over and over, from outside the
  pool: the cross-thread resume of a bound fibre (ScheduleRunnable -> the
  worker's pinned queue) racing the owner's pops and the fibre's own
  Bind/Unbind. }
procedure StormResumer(AArg: Pointer);
var
  I: Int;
begin
  while _AtomicAddInt32(@GStormStop, 0) = 0 do
    for I := 0 to NSTORM_FIBRES - 1 do
      FiberResume(GStormTasks[I]);
end;

procedure TBindTests.TestBoundFibres_ResumeStorm_NoCorruption;
var
  P: TSchedPool;
  I: Int;
  Ok, Drained: Boolean;
  Rs: array[0..2] of IThread;
begin
  ResetCounters();
  GStormStop := 0;
  P := TSchedPool.Create();
  P.Start(3, True);
  P.Spawn(@ChurnBody, nil, 0);
  for I := 0 to NSTORM_FIBRES - 1 do
    GStormTasks[I] := P.Spawn(@StormBody, nil, 0);
  for I := 0 to NSTORM_THREADS - 1 do
  begin
    Rs[I] := NewDedicatedThread(@StormResumer, nil);
    Rs[I].Start();
  end;
  Ok := WaitFlag(@GBoundDone, NSTORM_FIBRES, 60000);
  { Stop and join the resumers while the churn fibre still keeps the pool's
    task handles alive, then let the churn fibre end. }
  _AtomicAddInt32(@GStormStop, 1);
  for I := 0 to NSTORM_THREADS - 1 do
    Rs[I].WaitFor();
  _AtomicAddInt32(@GStop, 1);
  Drained := WaitDrained(P, 15000);
  P.Shutdown();
  AssertTrue('every storm fibre finished', Ok);
  AssertTrue('the pool drained', Drained);
  AssertEquals('no bound fibre resumed on another thread', 0,
    _AtomicAddInt32(@GMismatch, 0));
end;

initialization
  RegisterTest(TBindTests);

end.
