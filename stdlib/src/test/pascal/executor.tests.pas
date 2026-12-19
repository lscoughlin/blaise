{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for IExecutor, Submit<T>, TThreadPool and TFiberPool (unit
  async.executors; TExecutorTests is card C5, TFiberPoolTests card C6).

  Covers: a worker reused after a submission starts the next one with fresh
  fibre-local threadvar values; a failure reaches only its own promise; and a
  failing Execute does not end its worker; TrySubmit is False when the pool is
  full and when it is shutting down; Execute on a full bounded pool waits for
  room and is rejected when the pool shuts down meanwhile; Shutdown then
  AwaitTermination drains accepted work (and AwaitTermination times out while a
  task still runs); a submission cancelled before it starts never runs and
  gives its room back; Cancel of a running cooperative task; many submissions
  across workers (conservation of atomic counters); the Submit<T> value
  round-trip; destroying a pool joins its workers; the documented deadlock (a
  task waits for a child on its own saturated pool) is detected only by the
  timeout, which the test asserts.

  Every wait is bounded: a task that waits for a gate gives up after
  GATE_MS, and every Get, AwaitTermination and poll of a flag has a limit, so
  a failed expectation fails the test and never hangs it.

  TFiberPoolTests runs the same contract against TFiberPool (its tasks are
  fibres, so a task that must keep its worker busy sleeps in the OS and a task
  that must free it waits through the scheduler) and adds the M:N cases: one
  worker interleaves many live fibres; a parked fibre frees its worker; a
  blocking OS wait on a shared worker raises; a bound fibre stays on its OS
  thread; several fibre pools coexist, with the default pool active as well; a
  task may wait for a child on its own one-worker pool.  No test here does
  fibre I/O, so none needs GetReactor on the test thread.

  NATIVE BACKEND ONLY.  Self-registers via the initialization section. }

unit Executor.Tests;

interface

uses
  blaise.testing;

type
  TExecutorTests = class(TTestCase)
  published
    procedure TestWorkerReuse_StartsNextWithFreshFibreLocals;
    procedure TestSubmitValue_RoundTrip;
    procedure TestFailure_ReachesOnlyItsOwnPromise;
    procedure TestExecute_FailureDoesNotEndTheWorker;
    procedure TestTryEnqueue_QueuedHandleAndRejection;
    procedure TestTrySubmit_FalseWhenFull;
    procedure TestTrySubmit_FalseWhenShuttingDown;
    procedure TestExecute_FullWaitsForRoom;
    procedure TestExecute_FullThenShutdownIsRejected;
    procedure TestShutdown_AwaitTerminationDrainsAcceptedWork;
    procedure TestAwaitTermination_TimesOutWhileBusy;
    procedure TestCancel_QueuedNeverRunsAndFreesRoom;
    procedure TestCancel_RunningCooperativeTask;
    procedure TestCancel_DoesNotLeakIntoTheNextSubmission;
    procedure TestMany_ConservationAcrossWorkers;
    procedure TestMany_BoundedQueueConservation;
    procedure TestDestroy_JoinsWorkers;
    procedure TestDeadlock_ChildOnSaturatedPoolTimesOut;
  end;

  TFiberPoolTests = class(TTestCase)
  published
    procedure TestWorkerReuse_StartsNextWithFreshFibreLocals;
    procedure TestSubmitValue_RoundTrip;
    procedure TestFailure_ReachesOnlyItsOwnPromise;
    procedure TestExecute_FailureDoesNotEndThePool;
    procedure TestTrySubmit_FalseWhenFull;
    procedure TestTrySubmit_FalseWhenShuttingDown;
    procedure TestExecute_FullWaitsForRoom;
    procedure TestExecute_FullThenShutdownIsRejected;
    procedure TestShutdown_AwaitTerminationDrainsAcceptedWork;
    procedure TestAwaitTermination_TimesOutWhileBusy;
    procedure TestCancel_QueuedNeverRunsAndFreesRoom;
    procedure TestCancel_RunningCooperativeTask;
    procedure TestMany_ConservationAcrossWorkers;
    procedure TestMany_BoundedQueueConservation;
    procedure TestDestroy_DrainsAndJoins;
    procedure TestOneWorker_InterleavesManyLiveFibres;
    procedure TestOneWorker_YieldResumesOlderRunnableFibre;
    procedure TestParkedFibre_FreesItsWorker;
    procedure TestBlockingOsWait_RaisesOnSharedWorker;
    procedure TestBoundFibre_StaysOnItsOsThread;
    procedure TestSeveralPools_CoexistWithTheDefaultPool;
    procedure TestChildOnOneWorkerPool_DoesNotDeadlock;
  end;

implementation

uses
  SysUtils, async.errors, async.promise, async.wait, async.executors,
  async.fibers, runtime.atomic, runtime.context;

const
  GATE_MS = 5000;     { longest a task waits for its gate }
  GET_MS = 10000;     { longest a test waits for a result }

threadvar
  { fibre-local (the default on x86-64): the declared initial value is what
    every fresh context starts from }
  GTv: Int32 = 11;

var
  GGate: Int32;       { 0 closed, else open }
  GStarted: Int32;    { tasks that have started }
  GCount: Int32;      { tasks that ran to the end }
  GSum: Int32;
  GFlag: Int32;
  GSeen: Int32;
  GId1: Int64;
  GId2: Int64;
  GCtx1: Int64;
  GCtx2: Int64;
  GLocal: Int32;      { 1 when the compiler made GTv fibre-local }
  GPool: TThreadPool;
  GChild: TTaskFunc<Int32>;
  GWork: TTaskProc;
  GFPool: TFiberPool;
  GRoots: array[0..15] of Int64;

{ --- helpers ------------------------------------------------------------------ }

procedure ResetState;
begin
  GGate := 0;
  GStarted := 0;
  GCount := 0;
  GSum := 0;
  GFlag := 0;
  GSeen := 0;
  GId1 := 0;
  GId2 := 0;
  GCtx1 := 0;
  GCtx2 := 0;
  GLocal := 0;
end;

function Load(var AValue: Int32): Int32;
begin
  Result := _AtomicAddInt32(@AValue, 0);
end;

{ True once AValue >= ATarget, False after AMs. }
function WaitCount(var AValue: Int32; ATarget: Int32; AMs: Int32): Boolean;
var
  I: Int32;
begin
  I := 0;
  while (Load(AValue) < ATarget) and (I < AMs) do
  begin
    Sleep(1);
    I := I + 1;
  end;
  Result := Load(AValue) >= ATarget;
end;

{ A task blocks here until the test opens the gate (bounded by GATE_MS). }
procedure WaitGate;
var
  I: Int32;
begin
  I := 0;
  while (Load(GGate) = 0) and (I < GATE_MS) do
  begin
    Sleep(1);
    I := I + 1;
  end;
end;

procedure OpenGate;
begin
  _AtomicAddInt32(@GGate, 1);
end;

{ As WaitGate for a fibre: parks in the scheduler, so the worker is free. }
procedure FibreWaitGate;
var
  I: Int32;
begin
  I := 0;
  while (Load(GGate) = 0) and (I < GATE_MS) do
  begin
    FiberSleep(1);
    I := I + 1;
  end;
end;

{ A fibre pool of AWorkers workers; it owns the thread pool it is given. }
function MakeFiberPool(AWorkers, ABound: Int32): TFiberPool;
begin
  Result := TFiberPool.Create(TThreadPool.Create(AWorkers, 0), ABound);
end;

function GetI32(const P: IPromise<Int32>): Int32;
var
  V: Int32;
begin
  V := 0;
  if not P.GetWithin(GET_MS, V) then
    raise Exception.Create('the promise did not complete in time');
  Result := V;
end;

{ A task that blocks its worker until the gate opens. }
function MakeBlocker: TTaskProc;
begin
  Result := procedure
    begin
      _AtomicAddInt32(@GStarted, 1);
      WaitGate();
      _AtomicAddInt32(@GCount, 1);
    end;
end;

{ Task bodies that need locals live here: a closure with its own variables is
  not used in these tests. }
function SiblingBody: Int32;
var
  Q: TWaitQueue;
  I: Int32;
begin
  Q := TWaitQueue.Create();
  _AtomicAddInt32(@GStarted, 1);
  I := 0;
  while (Load(GFlag) = 0) and (I < 500) do
  begin
    Q.Wait(10);
    I := I + 1;
  end;
  Q.Free();
  Result := 9;
end;

function CooperativeBody: Int32;
var
  Q: TWaitQueue;
  I: Int32;
begin
  Q := TWaitQueue.Create();
  try
    _AtomicAddInt32(@GStarted, 1);
    I := 0;
    while I < 1000 do
    begin
      Q.Wait(10);                { a cancellation point }
      I := I + 1;
    end;
  finally
    Q.Free();
    _AtomicAddInt32(@GFlag, 1);
  end;
  Result := 1;
end;

function LongBody: Int32;
var
  Q: TWaitQueue;
  I: Int32;
begin
  Q := TWaitQueue.Create();
  _AtomicAddInt32(@GStarted, 1);
  I := 0;
  while I < 1000 do
  begin
    Q.Wait(10);
    I := I + 1;
  end;
  Q.Free();
  Result := 1;
end;

function NextBody: Int32;
var
  Q: TWaitQueue;
begin
  { a wait on the same worker: it must not see the earlier cancel }
  Q := TWaitQueue.Create();
  Q.Wait(5);
  Q.Free();
  Result := 3;
end;

procedure ParentBody;
var
  PC: IPromise<Int32>;
  V: Int32;
begin
  { the only worker is this task; the child waits in the queue for it }
  V := 0;
  PC := Submit<Int32>(GPool, GChild);
  if PC.GetWithin(300, V) then
    _AtomicAddInt32(@GFlag, 1)          { it did not deadlock }
  else
    _AtomicAddInt32(@GSeen, 1);         { timed out, as documented }
  PC.Cancel();                          { let the pool finish }
  _AtomicAddInt32(@GCount, 1);
end;

{ --- fresh fibre-local values in a reused worker ----------------------------- }

procedure TExecutorTests.TestWorkerReuse_StartsNextWithFreshFibreLocals;
var
  Pool: TThreadPool;
  F1, F2: TTaskFunc<Int32>;
  P1, P2: IPromise<Int32>;
  V1, V2: Int32;
begin
  ResetState();
  Pool := TThreadPool.Create(1, 0);
  F1 := function: Int32
    var
      C: PSlotContext;
    begin
      Result := GTv;              { the initial value }
      C := CtxCurrent();
      GCtx1 := Int64(C^.Id);
      GId1 := Int64(CtxRoot()^.Id);
      { is GTv in this context's slot block (fibre-local codegen)? }
      if (UInt(@GTv) >= UInt(C^.SlotBlock)) and
         (UInt(@GTv) < UInt(C^.SlotBlock) + UInt(C^.SlotSize)) then
        GLocal := 1;
      GTv := 77;                  { left behind for the next submission }
    end;
  F2 := function: Int32
    begin
      GCtx2 := Int64(CtxCurrent()^.Id);
      GId2 := Int64(CtxRoot()^.Id);
      Result := GTv;
    end;
  P1 := Submit<Int32>(Pool, F1);
  V1 := GetI32(P1);
  P2 := Submit<Int32>(Pool, F2);
  V2 := GetI32(P2);
  AssertEquals('first submission starts from the declared value', 11, V1);
  AssertTrue('one worker ran both (the OS thread is reused)',
    (GId1 <> 0) and (GId1 = GId2));
  AssertTrue('each submission ran in a context of its own',
    (GCtx1 <> 0) and (GCtx2 <> 0) and (GCtx1 <> GCtx2));
  AssertTrue('and not in the worker''s root context',
    (GCtx1 <> GId1) and (GCtx2 <> GId1));
  { Whether the value is fresh depends on the compiler that built this test:
    x86-64 compilers from card A3 on make a threadvar fibre-local, older
    seeds and arm64 still use per-thread storage.  The context checks above
    hold either way. }
  if GLocal = 1 then
    AssertEquals('the next submission starts with fresh fibre-local values', 11,
      V2);
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  Pool.Free();
end;

{ --- value round trip -------------------------------------------------------- }

procedure TExecutorTests.TestSubmitValue_RoundTrip;
var
  Pool: TThreadPool;
  FI: TTaskFunc<Int32>;
  FS: TTaskFunc<string>;
  FL: TTaskFunc<Int64>;
  PI: IPromise<Int32>;
  PS: IPromise<string>;
  PL: IPromise<Int64>;
  S: string;
  L: Int64;
begin
  Pool := TThreadPool.Create(2, 0);
  FI := function: Int32
    begin
      Result := 42;
    end;
  FS := function: string
    begin
      Result := 'hello ' + 'pool';
    end;
  FL := function: Int64
    begin
      Result := Int64(1) shl 40;
    end;
  PI := Submit<Int32>(Pool, FI);
  PS := Submit<string>(Pool, FS);
  PL := Submit<Int64>(Pool, FL);
  AssertEquals('Int32', 42, GetI32(PI));
  S := '';
  AssertTrue('string completes', PS.GetWithin(GET_MS, S));
  AssertEquals('string', 'hello pool', S);
  L := 0;
  AssertTrue('Int64 completes', PL.GetWithin(GET_MS, L));
  AssertTrue('Int64', L = (Int64(1) shl 40));
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  Pool.Free();
end;

{ --- failure isolation ------------------------------------------------------- }

procedure TExecutorTests.TestFailure_ReachesOnlyItsOwnPromise;
var
  Pool: TThreadPool;
  FBad, FSibling, FLater: TTaskFunc<Int32>;
  PBad, PSib, PLater: IPromise<Int32>;
  Raised: Boolean;
  Msg: string;
  V: Int32;
begin
  ResetState();
  Pool := TThreadPool.Create(2, 0);
  { the sibling is running when the other task fails, and is cancellable at
    every wait: a cancellation of it would end it early }
  FSibling := function: Int32
    begin
      Result := SiblingBody();
    end;
  FBad := function: Int32
    begin
      WaitCount(GStarted, 1, GATE_MS);
      raise Exception.Create('boom');
    end;
  PSib := Submit<Int32>(Pool, FSibling);
  PBad := Submit<Int32>(Pool, FBad);
  Raised := False;
  Msg := '';
  try
    V := GetI32(PBad);
  except
    on E: EPromiseFailed do
    begin
      Raised := True;
      Msg := E.Message;
    end;
  end;
  AssertTrue('the failing submission fails its own promise', Raised);
  AssertTrue('the message carries the original text',
    Pos('boom', Msg) > 0);
  AssertFalse('the sibling is still running, not cancelled', PSib.Done);
  _AtomicAddInt32(@GFlag, 1);
  AssertEquals('the sibling finished normally', 9, GetI32(PSib));
  FLater := function: Int32
    begin
      Result := 5;
    end;
  PLater := Submit<Int32>(Pool, FLater);
  AssertEquals('the pool keeps working after a failure', 5, GetI32(PLater));
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  Pool.Free();
end;

procedure TExecutorTests.TestExecute_FailureDoesNotEndTheWorker;
var
  Pool: TThreadPool;
  Bad, Good: TTaskProc;
begin
  ResetState();
  Pool := TThreadPool.Create(1, 0);
  Bad := procedure
    begin
      raise Exception.Create('dropped');
    end;
  Good := procedure
    begin
      _AtomicAddInt32(@GCount, 1);
    end;
  Pool.Execute(Bad);
  Pool.Execute(Good);
  Pool.Execute(Good);
  AssertTrue('the worker ran the tasks after the failing one',
    WaitCount(GCount, 2, GET_MS));
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  Pool.Free();
end;

{ --- admission --------------------------------------------------------------- }

procedure TExecutorTests.TestTryEnqueue_QueuedHandleAndRejection;
var
  Pool: TThreadPool;
  Block, Work: TTaskProc;
  Queued, Rejected: ISubmission;
begin
  ResetState();
  Pool := TThreadPool.Create(1, 1);
  Block := MakeBlocker();
  Work := procedure
    begin
      _AtomicAddInt32(@GSum, 1);
    end;
  try
    Pool.Execute(Block);
    AssertTrue('the worker took the blocker', WaitCount(GStarted, 1, GET_MS));
    AssertTrue('queued task accepted', Pool.TryEnqueue(Work, Queued));
    AssertTrue('accepted handle', Queued <> nil);
    Rejected := Queued;
    AssertFalse('full pool rejects without waiting', Pool.TryEnqueue(Work, Rejected));
    AssertTrue('rejection clears the handle', Rejected = nil);
    Queued.Cancel();
    AssertTrue('cancellation returned the reserved slot', Pool.TryEnqueue(Work, Queued));
    Pool.Shutdown();
    AssertFalse('shutdown rejects', Pool.TryEnqueue(Work, Rejected));
  finally
    OpenGate();
    Pool.Shutdown();
  end;
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('only replacement ran', 1, Load(GSum));
  Pool.Free();
end;

procedure TExecutorTests.TestTrySubmit_FalseWhenFull;
var
  Pool: TThreadPool;
  Block, Work: TTaskProc;
begin
  ResetState();
  Pool := TThreadPool.Create(1, 1);
  Block := MakeBlocker();
  Work := procedure
    begin
      _AtomicAddInt32(@GSum, 1);
    end;
  AssertTrue('the first task is accepted', Pool.TrySubmit(Block));
  AssertTrue('the worker took it', WaitCount(GStarted, 1, GET_MS));
  AssertTrue('one may wait for the busy worker', Pool.TrySubmit(Work));
  AssertFalse('the queue is full', Pool.TrySubmit(Work));
  AssertFalse('still full', Pool.TrySubmit(Work));
  OpenGate();
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('the refused submissions never ran', 1, Load(GSum));
  Pool.Free();
end;

procedure TExecutorTests.TestTrySubmit_FalseWhenShuttingDown;
var
  Pool: TThreadPool;
  Work: TTaskProc;
  Func: TTaskFunc<Int32>;
  Raised: Boolean;
  P: IPromise<Int32>;
begin
  ResetState();
  Pool := TThreadPool.Create(2, 0);
  Work := procedure
    begin
      _AtomicAddInt32(@GCount, 1);
    end;
  Func := function: Int32
    begin
      Result := 1;
    end;
  Pool.Shutdown();
  Pool.Shutdown();      { idempotent }
  AssertTrue('IsShutdown', Pool.IsShutdown);
  AssertFalse('TrySubmit refuses without raising', Pool.TrySubmit(Work));
  Raised := False;
  try
    Pool.Execute(Work);
  except
    on E: EExecutorRejected do
      Raised := True;
  end;
  AssertTrue('Execute raises EExecutorRejected', Raised);
  Raised := False;
  try
    P := Submit<Int32>(Pool, Func);
  except
    on E: EExecutorRejected do
      Raised := True;
  end;
  AssertTrue('Submit raises EExecutorRejected', Raised);
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('nothing ran', 0, Load(GCount));
  Pool.Free();
end;

{ The producer runs on a second pool: Execute on the full pool waits. }
procedure TExecutorTests.TestExecute_FullWaitsForRoom;
var
  Pool, Producers: TThreadPool;
  Block, Work, Produce: TTaskProc;
begin
  ResetState();
  Pool := TThreadPool.Create(1, 1);
  Producers := TThreadPool.Create(1, 0);
  Block := MakeBlocker();
  Work := procedure
    begin
      _AtomicAddInt32(@GSum, 1);
    end;
  GWork := Work;
  GPool := Pool;
  Produce := procedure
    begin
      GPool.Execute(GWork);        { the third: waits for room }
      _AtomicAddInt32(@GFlag, 1);
    end;
  Pool.Execute(Block);
  AssertTrue('the worker took the blocker', WaitCount(GStarted, 1, GET_MS));
  Pool.Execute(Work);              { fills the one place }
  Producers.Execute(Produce);
  Sleep(150);
  AssertEquals('Execute is still waiting for room', 0, Load(GFlag));
  OpenGate();                      { the worker frees a place }
  AssertTrue('the waiting Execute got in', WaitCount(GFlag, 1, GET_MS));
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('both queued tasks ran', 2, Load(GSum));
  Producers.Shutdown();
  AssertTrue('producers drained', Producers.AwaitTermination(GET_MS));
  Producers.Free();
  GPool := nil;
  GWork := nil;
  Pool.Free();
end;

procedure TExecutorTests.TestExecute_FullThenShutdownIsRejected;
var
  Pool, Producers: TThreadPool;
  Block, Work, Produce: TTaskProc;
begin
  ResetState();
  Pool := TThreadPool.Create(1, 1);
  Producers := TThreadPool.Create(1, 0);
  Block := MakeBlocker();
  Work := procedure
    begin
      _AtomicAddInt32(@GSum, 1);
    end;
  GWork := Work;
  GPool := Pool;
  Produce := procedure
    begin
      try
        GPool.Execute(GWork);
      except
        on E: EExecutorRejected do
          _AtomicAddInt32(@GFlag, 1);
      end;
      _AtomicAddInt32(@GSeen, 1);
    end;
  Pool.Execute(Block);
  AssertTrue('the worker took the blocker', WaitCount(GStarted, 1, GET_MS));
  Pool.Execute(Work);
  Producers.Execute(Produce);
  Sleep(100);
  AssertEquals('the producer is waiting', 0, Load(GSeen));
  Pool.Shutdown();
  AssertTrue('the waiting Execute ended', WaitCount(GSeen, 1, GET_MS));
  AssertEquals('and was rejected', 1, Load(GFlag));
  OpenGate();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('only the accepted task ran', 1, Load(GSum));
  Producers.Shutdown();
  AssertTrue('producers drained', Producers.AwaitTermination(GET_MS));
  Producers.Free();
  GPool := nil;
  GWork := nil;
  Pool.Free();
end;

{ --- shutdown and termination ------------------------------------------------ }

procedure TExecutorTests.TestShutdown_AwaitTerminationDrainsAcceptedWork;
var
  Pool: TThreadPool;
  Work: TTaskProc;
  I: Int32;
begin
  ResetState();
  Pool := TThreadPool.Create(2, 0);
  Work := procedure
    begin
      Sleep(2);
      _AtomicAddInt32(@GCount, 1);
    end;
  for I := 1 to 30 do
    Pool.Execute(Work);
  Pool.Shutdown();
  AssertTrue('the accepted work drains', Pool.AwaitTermination(GET_MS));
  AssertEquals('every accepted task ran', 30, Load(GCount));
  AssertTrue('a second wait returns at once', Pool.AwaitTermination(0));
  Pool.Free();
end;

procedure TExecutorTests.TestAwaitTermination_TimesOutWhileBusy;
var
  Pool: TThreadPool;
  Block: TTaskProc;
begin
  ResetState();
  Pool := TThreadPool.Create(1, 0);
  Block := MakeBlocker();
  Pool.Execute(Block);
  AssertTrue('started', WaitCount(GStarted, 1, GET_MS));
  AssertFalse('not drained before Shutdown', Pool.AwaitTermination(30));
  Pool.Shutdown();
  AssertFalse('a running task keeps the pool from draining',
    Pool.AwaitTermination(50));
  OpenGate();
  AssertTrue('drained once it ends', Pool.AwaitTermination(GET_MS));
  AssertEquals('the task finished', 1, Load(GCount));
  Pool.Free();
end;

{ --- cancellation ------------------------------------------------------------ }

procedure TExecutorTests.TestCancel_QueuedNeverRunsAndFreesRoom;
var
  Pool: TThreadPool;
  Block, Work: TTaskProc;
  Func: TTaskFunc<Int32>;
  P: IPromise<Int32>;
  Raised: Boolean;
  V: Int32;
begin
  ResetState();
  Pool := TThreadPool.Create(1, 1);
  Block := MakeBlocker();
  Work := procedure
    begin
      _AtomicAddInt32(@GSum, 1);
    end;
  Func := function: Int32
    begin
      _AtomicAddInt32(@GFlag, 1);
      Result := 1;
    end;
  Pool.Execute(Block);
  AssertTrue('the worker is busy', WaitCount(GStarted, 1, GET_MS));
  P := Submit<Int32>(Pool, Func);          { queued behind the blocker }
  AssertFalse('the queue is full', Pool.TrySubmit(Work));
  P.Cancel();
  AssertTrue('cancelling a queued submission ends its promise', P.Done);
  Raised := False;
  try
    V := GetI32(P);
  except
    on E: EPromiseCancelled do
      Raised := True;
  end;
  AssertTrue('Get raises EPromiseCancelled', Raised);
  AssertTrue('its room is free again', Pool.TrySubmit(Work));
  OpenGate();
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('the cancelled task never ran', 0, Load(GFlag));
  AssertEquals('the replacement ran', 1, Load(GSum));
  Pool.Free();
end;

procedure TExecutorTests.TestCancel_RunningCooperativeTask;
var
  Pool: TThreadPool;
  Func: TTaskFunc<Int32>;
  P: IPromise<Int32>;
  Raised: Boolean;
  V: Int32;
begin
  ResetState();
  Pool := TThreadPool.Create(1, 0);
  Func := function: Int32
    begin
      Result := CooperativeBody();
    end;
  P := Submit<Int32>(Pool, Func);
  AssertTrue('started', WaitCount(GStarted, 1, GET_MS));
  P.Cancel();
  Raised := False;
  try
    V := GetI32(P);
  except
    on E: EPromiseCancelled do
      Raised := True;
  end;
  AssertTrue('the promise ends cancelled', Raised);
  AssertTrue('the task unwound (finalisers ran)', WaitCount(GFlag, 1, GET_MS));
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  Pool.Free();
end;

procedure TExecutorTests.TestCancel_DoesNotLeakIntoTheNextSubmission;
var
  Pool: TThreadPool;
  FLong, FNext: TTaskFunc<Int32>;
  PLong, PNext: IPromise<Int32>;
  V: Int32;
begin
  ResetState();
  Pool := TThreadPool.Create(1, 0);
  FLong := function: Int32
    begin
      Result := LongBody();
    end;
  FNext := function: Int32
    begin
      Result := NextBody();
    end;
  PLong := Submit<Int32>(Pool, FLong);
  AssertTrue('started', WaitCount(GStarted, 1, GET_MS));
  PLong.Cancel();
  PNext := Submit<Int32>(Pool, FNext);
  AssertEquals('the next submission on the same worker completes', 3,
    GetI32(PNext));
  V := 0;
  try
    V := GetI32(PLong);
  except
    on E: EPromiseCancelled do
      V := -1;
  end;
  AssertEquals('the cancelled one ended cancelled', -1, V);
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  Pool.Free();
end;

{ --- many submissions -------------------------------------------------------- }

procedure TExecutorTests.TestMany_ConservationAcrossWorkers;
const
  N = 400;
var
  Pool: TThreadPool;
  Work: TTaskProc;
  F: TTaskFunc<Int32>;
  P: array[0..49] of IPromise<Int32>;
  I: Int32;
  Total: Int32;
begin
  ResetState();
  Pool := TThreadPool.Create(4, 0);
  Work := procedure
    begin
      _AtomicAddInt32(@GCount, 1);
      _AtomicAddInt32(@GSum, 2);
    end;
  F := function: Int32
    begin
      _AtomicAddInt32(@GCount, 1);
      _AtomicAddInt32(@GSum, 2);
      Result := 1;
    end;
  for I := 1 to N do
    Pool.Execute(Work);
  for I := 0 to 49 do
    P[I] := Submit<Int32>(Pool, F);
  Total := 0;
  for I := 0 to 49 do
    Total := Total + GetI32(P[I]);
  AssertEquals('every promise delivered its value', 50, Total);
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('every submission ran exactly once', N + 50, Load(GCount));
  AssertEquals('and its effect was counted exactly once', 2 * (N + 50),
    Load(GSum));
  Pool.Free();
end;

procedure TExecutorTests.TestMany_BoundedQueueConservation;
const
  N = 300;
var
  Pool: TThreadPool;
  Work: TTaskProc;
  I: Int32;
begin
  ResetState();
  { the producer (this thread) waits for room whenever the queue is full }
  Pool := TThreadPool.Create(3, 4);
  Work := procedure
    begin
      _AtomicAddInt32(@GCount, 1);
      _AtomicAddInt32(@GSum, 3);
    end;
  for I := 1 to N do
    Pool.Execute(Work);
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('nothing lost or run twice', N, Load(GCount));
  AssertEquals('the effects add up', 3 * N, Load(GSum));
  Pool.Free();
end;

{ --- destroy ----------------------------------------------------------------- }

procedure TExecutorTests.TestDestroy_JoinsWorkers;
var
  Pool: TThreadPool;
  Work: TTaskProc;
  I: Int32;
begin
  ResetState();
  Pool := TThreadPool.Create(3, 0);
  Work := procedure
    begin
      Sleep(20);
      _AtomicAddInt32(@GCount, 1);
    end;
  for I := 1 to 9 do
    Pool.Execute(Work);
  { no Shutdown: destroying the pool shuts it down, drains and joins }
  Pool.Free();
  AssertEquals('every accepted task ended before Free returned', 9,
    Load(GCount));
end;

{ --- the documented deadlock ------------------------------------------------- }

procedure TExecutorTests.TestDeadlock_ChildOnSaturatedPoolTimesOut;
var
  Pool: TThreadPool;
  Parent: TTaskProc;
begin
  ResetState();
  Pool := TThreadPool.Create(1, 4);
  GPool := Pool;
  GChild := function: Int32
    begin
      _AtomicAddInt32(@GSum, 1);
      Result := 7;
    end;
  Parent := procedure
    begin
      ParentBody();
    end;
  Pool.Execute(Parent);
  AssertTrue('the parent ended', WaitCount(GCount, 1, GET_MS));
  AssertEquals('the child could not run while its parent held the worker',
    1, Load(GSeen));
  AssertEquals('the wait did not complete', 0, Load(GFlag));
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('the cancelled child never ran', 0, Load(GSum));
  GPool := nil;
  GChild := nil;
  Pool.Free();
end;

{ --- TFiberPool -------------------------------------------------------------- }

procedure TFiberPoolTests.TestWorkerReuse_StartsNextWithFreshFibreLocals;
var
  Pool: TFiberPool;
  F1, F2: TTaskFunc<Int32>;
  P1, P2: IPromise<Int32>;
  V1, V2: Int32;
begin
  ResetState();
  Pool := MakeFiberPool(1, 0);
  F1 := function: Int32
    var
      C: PSlotContext;
    begin
      Result := GTv;
      C := CtxCurrent();
      GCtx1 := Int64(C^.Id);
      if (UInt(@GTv) >= UInt(C^.SlotBlock)) and
         (UInt(@GTv) < UInt(C^.SlotBlock) + UInt(C^.SlotSize)) then
        GLocal := 1;
      GTv := 77;
    end;
  F2 := function: Int32
    begin
      GCtx2 := Int64(CtxCurrent()^.Id);
      Result := GTv;
    end;
  P1 := Submit<Int32>(Pool, F1);
  V1 := GetI32(P1);
  P2 := Submit<Int32>(Pool, F2);
  V2 := GetI32(P2);
  AssertEquals('first submission starts from the declared value', 11, V1);
  AssertTrue('each submission ran in a context of its own',
    (GCtx1 <> 0) and (GCtx2 <> 0) and (GCtx1 <> GCtx2));
  if GLocal = 1 then
    AssertEquals('the next submission starts with fresh fibre-local values', 11,
      V2);
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  Pool.Free();
end;

procedure TFiberPoolTests.TestSubmitValue_RoundTrip;
var
  Pool: TFiberPool;
  F: TTaskFunc<Int32>;
  P: IPromise<Int32>;
begin
  ResetState();
  Pool := MakeFiberPool(2, 0);
  F := function: Int32
    begin
      Result := 42;
    end;
  P := Submit<Int32>(Pool, F);
  AssertEquals('the value arrives', 42, GetI32(P));
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  Pool.Free();
end;

procedure TFiberPoolTests.TestFailure_ReachesOnlyItsOwnPromise;
var
  Pool: TFiberPool;
  Bad, Good: TTaskFunc<Int32>;
  PB, PG: IPromise<Int32>;
  Raised: Boolean;
  V: Int32;
begin
  ResetState();
  Pool := MakeFiberPool(2, 0);
  Bad := function: Int32
    begin
      raise Exception.Create('boom');
      Result := 0;
    end;
  Good := function: Int32
    begin
      Result := 5;
    end;
  PB := Submit<Int32>(Pool, Bad);
  PG := Submit<Int32>(Pool, Good);
  Raised := False;
  try
    V := GetI32(PB);
  except
    on E: Exception do
      Raised := True;
  end;
  AssertTrue('the failure reaches its own promise', Raised);
  AssertEquals('the other submission is unaffected', 5, GetI32(PG));
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  Pool.Free();
end;

procedure TFiberPoolTests.TestExecute_FailureDoesNotEndThePool;
var
  Pool: TFiberPool;
  Bad, Good: TTaskProc;
begin
  ResetState();
  Pool := MakeFiberPool(1, 0);
  Bad := procedure
    begin
      raise Exception.Create('dropped');
    end;
  Good := procedure
    begin
      _AtomicAddInt32(@GCount, 1);
    end;
  Pool.Execute(Bad);
  Pool.Execute(Good);
  Pool.Execute(Good);
  AssertTrue('the pool ran the tasks after the failing one',
    WaitCount(GCount, 2, GET_MS));
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  Pool.Free();
end;

procedure TFiberPoolTests.TestTrySubmit_FalseWhenFull;
var
  Pool: TFiberPool;
  Block, Work: TTaskProc;
begin
  ResetState();
  Pool := MakeFiberPool(1, 1);
  { the blocker keeps the one worker busy in the OS: no fibre can start }
  Block := MakeBlocker();
  Work := procedure
    begin
      _AtomicAddInt32(@GSum, 1);
    end;
  AssertTrue('the first task is accepted', Pool.TrySubmit(Block));
  AssertTrue('the worker took it', WaitCount(GStarted, 1, GET_MS));
  AssertTrue('one may wait for the busy worker', Pool.TrySubmit(Work));
  AssertFalse('the queue is full', Pool.TrySubmit(Work));
  AssertFalse('still full', Pool.TrySubmit(Work));
  OpenGate();
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('the refused submissions never ran', 1, Load(GSum));
  Pool.Free();
end;

procedure TFiberPoolTests.TestTrySubmit_FalseWhenShuttingDown;
var
  Pool: TFiberPool;
  Work: TTaskProc;
  Func: TTaskFunc<Int32>;
  Raised: Boolean;
  P: IPromise<Int32>;
begin
  ResetState();
  Pool := MakeFiberPool(2, 0);
  Work := procedure
    begin
      _AtomicAddInt32(@GCount, 1);
    end;
  Func := function: Int32
    begin
      Result := 1;
    end;
  Pool.Shutdown();
  Pool.Shutdown();      { idempotent }
  AssertTrue('IsShutdown', Pool.IsShutdown);
  AssertFalse('TrySubmit is refused', Pool.TrySubmit(Work));
  Raised := False;
  try
    Pool.Execute(Work);
  except
    on E: EExecutorRejected do
      Raised := True;
  end;
  AssertTrue('Execute raises EExecutorRejected', Raised);
  Raised := False;
  try
    P := Submit<Int32>(Pool, Func);
  except
    on E: EExecutorRejected do
      Raised := True;
  end;
  AssertTrue('Submit raises EExecutorRejected', Raised);
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('nothing ran', 0, Load(GCount));
  Pool.Free();
end;

procedure TFiberPoolTests.TestExecute_FullWaitsForRoom;
var
  Pool: TFiberPool;
  Producers: TThreadPool;
  Block, Work, Produce: TTaskProc;
begin
  ResetState();
  Pool := MakeFiberPool(1, 1);
  Producers := TThreadPool.Create(1, 0);
  Block := MakeBlocker();
  Work := procedure
    begin
      _AtomicAddInt32(@GSum, 1);
    end;
  GWork := Work;
  GFPool := Pool;
  Produce := procedure
    begin
      GFPool.Execute(GWork);       { the third: waits for room }
      _AtomicAddInt32(@GFlag, 1);
    end;
  Pool.Execute(Block);
  AssertTrue('the worker took the blocker', WaitCount(GStarted, 1, GET_MS));
  Pool.Execute(Work);              { fills the one place }
  Producers.Execute(Produce);
  Sleep(150);
  AssertEquals('Execute is still waiting for room', 0, Load(GFlag));
  OpenGate();                      { the worker frees a place }
  AssertTrue('the waiting Execute got in', WaitCount(GFlag, 1, GET_MS));
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('both queued tasks ran', 2, Load(GSum));
  Producers.Shutdown();
  AssertTrue('producers drained', Producers.AwaitTermination(GET_MS));
  Producers.Free();
  GFPool := nil;
  GWork := nil;
  Pool.Free();
end;

procedure TFiberPoolTests.TestExecute_FullThenShutdownIsRejected;
var
  Pool: TFiberPool;
  Producers: TThreadPool;
  Block, Work, Produce: TTaskProc;
begin
  ResetState();
  Pool := MakeFiberPool(1, 1);
  Producers := TThreadPool.Create(1, 0);
  Block := MakeBlocker();
  Work := procedure
    begin
      _AtomicAddInt32(@GSum, 1);
    end;
  GWork := Work;
  GFPool := Pool;
  Produce := procedure
    begin
      try
        GFPool.Execute(GWork);
      except
        on E: EExecutorRejected do
          _AtomicAddInt32(@GFlag, 1);
      end;
      _AtomicAddInt32(@GSeen, 1);
    end;
  Pool.Execute(Block);
  AssertTrue('the worker took the blocker', WaitCount(GStarted, 1, GET_MS));
  Pool.Execute(Work);
  Producers.Execute(Produce);
  Sleep(100);
  AssertEquals('the producer is waiting', 0, Load(GSeen));
  Pool.Shutdown();
  AssertTrue('the waiting Execute ended', WaitCount(GSeen, 1, GET_MS));
  AssertEquals('and was rejected', 1, Load(GFlag));
  OpenGate();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('only the accepted task ran', 1, Load(GSum));
  Producers.Shutdown();
  AssertTrue('producers drained', Producers.AwaitTermination(GET_MS));
  Producers.Free();
  GFPool := nil;
  GWork := nil;
  Pool.Free();
end;

procedure TFiberPoolTests.TestShutdown_AwaitTerminationDrainsAcceptedWork;
var
  Pool: TFiberPool;
  Work: TTaskProc;
  I: Int32;
begin
  ResetState();
  Pool := MakeFiberPool(2, 0);
  Work := procedure
    begin
      FiberSleep(2);
      _AtomicAddInt32(@GCount, 1);
    end;
  for I := 1 to 30 do
    Pool.Execute(Work);
  Pool.Shutdown();
  AssertTrue('the accepted work drains', Pool.AwaitTermination(GET_MS));
  AssertEquals('every accepted task ran', 30, Load(GCount));
  AssertTrue('a second wait returns at once', Pool.AwaitTermination(0));
  Pool.Free();
end;

procedure TFiberPoolTests.TestAwaitTermination_TimesOutWhileBusy;
var
  Pool: TFiberPool;
  Block: TTaskProc;
begin
  ResetState();
  Pool := MakeFiberPool(1, 0);
  Block := MakeBlocker();
  Pool.Execute(Block);
  AssertTrue('started', WaitCount(GStarted, 1, GET_MS));
  AssertFalse('not drained before Shutdown', Pool.AwaitTermination(30));
  Pool.Shutdown();
  AssertFalse('a running task keeps the pool from draining',
    Pool.AwaitTermination(50));
  OpenGate();
  AssertTrue('drained once it ends', Pool.AwaitTermination(GET_MS));
  AssertEquals('the task finished', 1, Load(GCount));
  Pool.Free();
end;

procedure TFiberPoolTests.TestCancel_QueuedNeverRunsAndFreesRoom;
var
  Pool: TFiberPool;
  Block, Work: TTaskProc;
  Func: TTaskFunc<Int32>;
  P: IPromise<Int32>;
  Raised: Boolean;
  V: Int32;
begin
  ResetState();
  Pool := MakeFiberPool(1, 1);
  Block := MakeBlocker();
  Work := procedure
    begin
      _AtomicAddInt32(@GSum, 1);
    end;
  Func := function: Int32
    begin
      _AtomicAddInt32(@GFlag, 1);
      Result := 1;
    end;
  Pool.Execute(Block);
  AssertTrue('the worker is busy', WaitCount(GStarted, 1, GET_MS));
  P := Submit<Int32>(Pool, Func);          { queued behind the blocker }
  AssertFalse('the queue is full', Pool.TrySubmit(Work));
  P.Cancel();
  AssertTrue('cancelling a queued submission ends its promise', P.Done);
  Raised := False;
  try
    V := GetI32(P);
  except
    on E: EPromiseCancelled do
      Raised := True;
  end;
  AssertTrue('Get raises EPromiseCancelled', Raised);
  AssertTrue('its room is free again', Pool.TrySubmit(Work));
  OpenGate();
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('the cancelled task never ran', 0, Load(GFlag));
  AssertEquals('the replacement ran', 1, Load(GSum));
  Pool.Free();
end;

procedure TFiberPoolTests.TestCancel_RunningCooperativeTask;
var
  Pool: TFiberPool;
  Func: TTaskFunc<Int32>;
  P: IPromise<Int32>;
  Raised: Boolean;
  V: Int32;
begin
  ResetState();
  Pool := MakeFiberPool(1, 0);
  Func := function: Int32
    begin
      Result := CooperativeBody();
    end;
  P := Submit<Int32>(Pool, Func);
  AssertTrue('started', WaitCount(GStarted, 1, GET_MS));
  P.Cancel();
  Raised := False;
  try
    V := GetI32(P);
  except
    on E: EPromiseCancelled do
      Raised := True;
  end;
  AssertTrue('the promise ends cancelled', Raised);
  AssertTrue('the task unwound (finalisers ran)', WaitCount(GFlag, 1, GET_MS));
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  Pool.Free();
end;

procedure TFiberPoolTests.TestMany_ConservationAcrossWorkers;
const
  N = 400;
var
  Pool: TFiberPool;
  Work: TTaskProc;
  F: TTaskFunc<Int32>;
  P: array[0..49] of IPromise<Int32>;
  I: Int32;
  Total: Int32;
begin
  ResetState();
  Pool := MakeFiberPool(4, 0);
  Work := procedure
    begin
      FiberYield();
      _AtomicAddInt32(@GCount, 1);
      _AtomicAddInt32(@GSum, 2);
    end;
  F := function: Int32
    begin
      FiberYield();
      _AtomicAddInt32(@GCount, 1);
      _AtomicAddInt32(@GSum, 2);
      Result := 1;
    end;
  for I := 1 to N do
    Pool.Execute(Work);
  for I := 0 to 49 do
    P[I] := Submit<Int32>(Pool, F);
  Total := 0;
  for I := 0 to 49 do
    Total := Total + GetI32(P[I]);
  AssertEquals('every promise delivered its value', 50, Total);
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('every submission ran exactly once', N + 50, Load(GCount));
  AssertEquals('and its effect was counted exactly once', 2 * (N + 50),
    Load(GSum));
  Pool.Free();
end;

procedure TFiberPoolTests.TestMany_BoundedQueueConservation;
const
  N = 300;
var
  Pool: TFiberPool;
  Work: TTaskProc;
  I: Int32;
begin
  ResetState();
  { the producer (this thread) waits for room whenever the queue is full }
  Pool := MakeFiberPool(3, 4);
  Work := procedure
    begin
      _AtomicAddInt32(@GCount, 1);
      _AtomicAddInt32(@GSum, 3);
    end;
  for I := 1 to N do
    Pool.Execute(Work);
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('nothing lost or run twice', N, Load(GCount));
  AssertEquals('the effects add up', 3 * N, Load(GSum));
  Pool.Free();
end;

procedure TFiberPoolTests.TestDestroy_DrainsAndJoins;
var
  Pool: TFiberPool;
  Work: TTaskProc;
  I: Int32;
begin
  ResetState();
  Pool := MakeFiberPool(3, 0);
  Work := procedure
    begin
      FiberSleep(20);
      _AtomicAddInt32(@GCount, 1);
    end;
  for I := 1 to 9 do
    Pool.Execute(Work);
  { no Shutdown: destroying the pool shuts it down, drains and joins }
  Pool.Free();
  AssertEquals('every accepted task ended before Free returned', 9,
    Load(GCount));
end;

{ --- M:N --------------------------------------------------------------------- }

procedure TFiberPoolTests.TestOneWorker_InterleavesManyLiveFibres;
const
  N = 20;
var
  Pool: TFiberPool;
  Work: TTaskProc;
  I: Int32;
begin
  ResetState();
  Pool := MakeFiberPool(1, 0);
  Work := procedure
    begin
      _AtomicAddInt32(@GStarted, 1);
      FibreWaitGate();                 { parks: the one worker is free }
      _AtomicAddInt32(@GCount, 1);
    end;
  for I := 1 to N do
    Pool.Execute(Work);
  AssertTrue('all fibres are live at once on the single worker',
    WaitCount(GStarted, N, GET_MS));
  AssertEquals('none has finished yet', 0, Load(GCount));
  OpenGate();
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('all finished', N, Load(GCount));
  Pool.Free();
end;

procedure TFiberPoolTests.TestOneWorker_YieldResumesOlderRunnableFibre;
var
  Pool: TFiberPool;
begin
  ResetState();
  Pool := MakeFiberPool(1, 0);
  Pool.Execute(procedure
    begin
      while Load(GGate) = 0 do FiberYield();
      _AtomicAddInt32(@GCount, 1);
    end);
  Pool.Execute(procedure
    var I: Int32;
    begin
      OpenGate();
      for I := 1 to 10000 do
      begin
        FiberYield();
        if Load(GCount) > 0 then
        begin
          _AtomicAddInt32(@GSeen, 1);
          Break;
        end;
      end;
    end);
  Pool.Shutdown();
  AssertTrue('both fibres drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('the older fibre resumed while its peer yielded', 1, Load(GSeen));
end;

procedure TFiberPoolTests.TestParkedFibre_FreesItsWorker;
var
  Pool: TFiberPool;
  Parker, Other: TTaskProc;
begin
  ResetState();
  Pool := MakeFiberPool(1, 0);
  Parker := procedure
    begin
      _AtomicAddInt32(@GStarted, 1);
      FibreWaitGate();
      _AtomicAddInt32(@GCount, 1);
    end;
  Other := procedure
    begin
      _AtomicAddInt32(@GFlag, 1);
    end;
  Pool.Execute(Parker);
  AssertTrue('the parker runs', WaitCount(GStarted, 1, GET_MS));
  Pool.Execute(Other);
  AssertTrue('another fibre ran on the freed worker',
    WaitCount(GFlag, 1, GET_MS));
  AssertEquals('while the first is still parked', 0, Load(GCount));
  OpenGate();
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('the parker finished', 1, Load(GCount));
  Pool.Free();
end;

procedure TFiberPoolTests.TestBlockingOsWait_RaisesOnSharedWorker;
var
  Pool: TFiberPool;
  Work: TTaskProc;
begin
  ResetState();
  Pool := MakeFiberPool(1, 0);
  Work := procedure
    var
      Q: TWaitQueue;
      W: TWaiter;
      Saved: Boolean;
    begin
      if IsSharedWorkerThread() then
        _AtomicAddInt32(@GSeen, 1);
      Saved := SharedWorkerRaises();
      SetSharedWorkerRaises(True);
      Q := TWaitQueue.Create();
      try
        try
          W := TWaiter.Create(Q, nil, nil);   { an OS-context wait }
          W.Wait(10);
        except
          on E: EBlockingWaitError do
            _AtomicAddInt32(@GFlag, 1);
        end;
      finally
        Q.Free();
        SetSharedWorkerRaises(Saved);
      end;
    end;
  Pool.Execute(Work);
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('the worker thread is a marked shared worker', 1, Load(GSeen));
  AssertEquals('the blocking OS wait raised', 1, Load(GFlag));
  Pool.Free();
end;

procedure TFiberPoolTests.TestBoundFibre_StaysOnItsOsThread;
const
  N = 8;
var
  Pool: TFiberPool;
  Work: TTaskProc;
  I: Int32;
begin
  ResetState();
  Pool := MakeFiberPool(4, 0);
  Work := procedure
    var
      Root: Int64;
      K: Int32;
      Moved: Boolean;
    begin
      FiberBind();
      Root := Int64(CtxRoot()^.Id);
      Moved := False;
      for K := 1 to 40 do
      begin
        if (K mod 2) = 0 then
          FiberYield()
        else
          FiberSleep(1);
        if Int64(CtxRoot()^.Id) <> Root then
          Moved := True;
      end;
      if not FiberUnbind() then
        Moved := True;
      if Moved then
        _AtomicAddInt32(@GFlag, 1);
      _AtomicAddInt32(@GCount, 1);
    end;
  for I := 1 to N do
    Pool.Execute(Work);
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  AssertEquals('every fibre finished', N, Load(GCount));
  AssertEquals('no bound fibre changed OS thread', 0, Load(GFlag));
  Pool.Free();
end;

procedure TFiberPoolTests.TestSeveralPools_CoexistWithTheDefaultPool;
var
  A, B: TFiberPool;
  Work: TTaskProc;
  I: Int32;
begin
  ResetState();
  { the legacy default pool is active; it neither blocks nor is used }
  FiberPoolStart(2);
  try
    A := MakeFiberPool(2, 0);
    B := MakeFiberPool(1, 0);
    Work := procedure
      begin
        FiberYield();
        _AtomicAddInt32(@GCount, 1);
        if CurrentPool() <> DefaultPool() then
          _AtomicAddInt32(@GSum, 1);
      end;
    for I := 1 to 50 do
    begin
      A.Execute(Work);
      B.Execute(Work);
    end;
    A.Shutdown();
    B.Shutdown();
    AssertTrue('A drained', A.AwaitTermination(GET_MS));
    AssertTrue('B drained', B.AwaitTermination(GET_MS));
    AssertEquals('every submission ran', 100, Load(GCount));
    AssertEquals('none ran on the default pool', 100, Load(GSum));
    AssertEquals('the default pool was not used', 0,
      DefaultPool().LiveCount());
    A.Free();
    B.Free();
  finally
    FiberPoolShutdown();
  end;
end;

procedure TFiberPoolTests.TestChildOnOneWorkerPool_DoesNotDeadlock;
var
  Pool: TFiberPool;
  Parent: TTaskProc;
begin
  ResetState();
  Pool := MakeFiberPool(1, 0);
  GFPool := Pool;
  GChild := function: Int32
    begin
      Result := 7;
    end;
  Parent := procedure
    var
      PC: IPromise<Int32>;
      V: Int32;
    begin
      { the parent parks while it waits, so the one worker runs the child }
      V := 0;
      PC := Submit<Int32>(GFPool, GChild);
      if PC.GetWithin(GATE_MS, V) and (V = 7) then
        _AtomicAddInt32(@GFlag, 1);
      _AtomicAddInt32(@GCount, 1);
    end;
  Pool.Execute(Parent);
  AssertTrue('the parent ended', WaitCount(GCount, 1, GET_MS));
  AssertEquals('the child ran and delivered while the parent waited', 1,
    Load(GFlag));
  Pool.Shutdown();
  AssertTrue('drained', Pool.AwaitTermination(GET_MS));
  GFPool := nil;
  GChild := nil;
  Pool.Free();
end;

initialization
  RegisterTest(TExecutorTests);
  RegisterTest(TFiberPoolTests);

end.
