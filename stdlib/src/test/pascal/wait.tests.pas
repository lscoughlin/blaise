{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for the caller-aware wait queue (async.wait, card B2): a fibre waiter
  parks, an OS-context waiter blocks its thread, both are served in arrival
  order from one queue, a timeout racing a wake never loses or misdelivers it,
  and a cancelled waiter leaves the queue and is cancelled exactly once.

  OS-context waiters are plain pthreads (no fibre, no scheduler), fibre
  waiters run under the scheduler.  Races are checked with per-iteration
  equivalences and atomic counters, never with timing.  Every spin is bounded
  (10 s) and fails the test on timeout; the OS-thread race syncs on an announce
  flag set just before Wait, never on queue state a timeout can erase.

  NATIVE BACKEND ONLY.  Self-registers via the initialization section. }

unit Wait.Tests;

interface

uses
  blaise.testing, SysUtils, async.fibers, async.fibers.context, async.wait,
  async.errors;

type
  TWaitTests = class(TTestCase)
  private
    procedure TimedWaitTimesOutIn(AMode: Int);
    procedure TimedWaitWokenIn(AMode: Int);
    procedure TimeoutRaceIn(AMode: Int);
    procedure TimedCancelOnceIn(AMode: Int);
    procedure TimedNonCancellableIn(AMode: Int);
  published
    procedure TestFibreWaiterWoken;
    procedure TestOsWaiterWokenFromFibre;
    procedure TestOsWaiterTimesOut;
    procedure TestTimeoutRaceFibres;
    procedure TestTimeoutRaceOsThreads;
    procedure TestCancelRemovesMiddleWaiterFifo;
    procedure TestCancelHeadWakeGoesToNext;
    procedure TestCancelDeliveredOnceFibre;
    procedure TestCancelDeliveredOnceOs;
    procedure TestOsNonCancellableDefersCancel;
    procedure TestMixedQueueServedInArrivalOrder;
    procedure TestSharedWorkerThreadRaises;
    { card B2b: timed fibre waits park through the scheduler's timer heap }
    procedure TestTimedWaitTimesOut_RunScheduler;
    procedure TestTimedWaitTimesOut_RunSchedulerMC;
    procedure TestTimedWaitTimesOut_OwnPool;
    procedure TestTimedWaitWoken_RunScheduler;
    procedure TestTimedWaitWoken_RunSchedulerMC;
    procedure TestTimedWaitWoken_OwnPool;
    procedure TestTimeoutRace_RunScheduler;
    procedure TestTimeoutRace_OwnPool;
    procedure TestTimedCancelDeliveredOnce_RunScheduler;
    procedure TestTimedCancelDeliveredOnce_OwnPool;
    procedure TestTimedWaitInNonCancellableNotCutShort_RunScheduler;
    procedure TestTimedWaitInNonCancellableNotCutShort_OwnPool;
    { card B5c: a cancel racing the waiter's commit to park is never lost }
    procedure TestCancelRacesParkCommit_OwnPool;
  end;

implementation

uses
  runtime.atomic, runtime.thread;

const
  MAXN = 256;

var
  GQ: TWaitQueue;
  GRes: array[0..MAXN - 1] of Int32;      { per-waiter result }
  GRes2: array[0..MAXN - 1] of Int32;     { per-waker result }
  GQs: array[0..MAXN - 1] of TWaitQueue;
  GOrder: array[0..15] of Int32;
  GRecN: Int32;                           { atomic: waiters recorded so far }
  GCancelled: array[0..7] of Int32;
  GTasks: array[0..7] of TFiberTask;
  GCancelIdx: Int32;
  GTok: TOsCancelToken;
  GFlag1, GFlag2: Int32;
  GSpinGaveUp: Int32;                     { atomic: bounded spins that timed out }
  GOsReady: Int32;                        { atomic: OS waiter is about to call Wait }

procedure Reset;
var
  I: Int;
begin
  for I := 0 to MAXN - 1 do
  begin
    GRes[I] := -1;
    GRes2[I] := -1;
  end;
  for I := 0 to 15 do
    GOrder[I] := 0;
  for I := 0 to 7 do
  begin
    GCancelled[I] := 0;
    GTasks[I] := nil;
  end;
  GRecN := 0;
  GFlag1 := 0;
  GFlag2 := 0;
  GSpinGaveUp := 0;
  GOsReady := 0;
end;

{ Every spin in this unit is bounded (10 s).  On timeout it gives up and
  counts itself in GSpinGaveUp; each test asserts that count is zero, so a
  stalled waiter fails the test with a message instead of hanging the run. }
procedure SpinUntilCount(AQ: TWaitQueue; AN: Int);
var
  Deadline: Int64;
begin
  Deadline := MonotonicNowNs() + Int64(10000000000);
  while (AQ.Count() < AN) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  if AQ.Count() < AN then
    _AtomicAddInt32(@GSpinGaveUp, 1);
end;

procedure SpinUntilRec(AN: Int32);
var
  Deadline: Int64;
begin
  Deadline := MonotonicNowNs() + Int64(10000000000);
  while (_AtomicAddInt32(@GRecN, 0) < AN) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  if _AtomicAddInt32(@GRecN, 0) < AN then
    _AtomicAddInt32(@GSpinGaveUp, 1);
end;

{ Record a served waiter's id in service order. }
procedure NoteServed(AId: Int32);
var
  K: Int32;
begin
  K := _AtomicAddInt32(@GRecN, 1);
  GOrder[K] := AId;
end;

{ --- 1. fibre waiter woken ------------------------------------------------- }

procedure FibreWaiter(Arg: Pointer);
begin
  GRes[0] := Ord(GQ.Wait(-1));
end;

procedure FibreWaker(Arg: Pointer);
begin
  SpinUntilCount(GQ, 1);
  GRes2[0] := Ord(GQ.WakeOne());
end;

procedure TWaitTests.TestFibreWaiterWoken;
begin
  Reset();
  GQ := TWaitQueue.Create();
  SpawnFiber(@FibreWaiter, nil);
  SpawnFiber(@FibreWaker, nil);
  RunScheduler();
  ResetScheduler();
  AssertEquals('no bounded spin gave up', 0, Int(GSpinGaveUp));
  AssertEquals('waiter woken', Ord(wrWoken), GRes[0]);
  AssertEquals('wake reported a waiter', 1, GRes2[0]);
  AssertEquals('queue empty', 0, GQ.Count());
  GQ.Free();
end;

{ --- 2. OS-context waiter woken from a fibre -------------------------------- }

procedure OsWaiterBody(Arg: Pointer);
begin
  GRes[0] := Ord(GQ.Wait(20000));
end;

procedure TWaitTests.TestOsWaiterWokenFromFibre;
var
  T: Int64;
begin
  Reset();
  GQ := TWaitQueue.Create();
  T := 0;
  pthread_create(@T, nil, Pointer(@OsWaiterBody), nil);
  SpawnFiber(@FibreWaker, nil);
  RunScheduler();
  ResetScheduler();
  pthread_join(T, nil);
  AssertEquals('no bounded spin gave up', 0, Int(GSpinGaveUp));
  AssertEquals('OS waiter woken', Ord(wrWoken), GRes[0]);
  AssertEquals('wake reported a waiter', 1, GRes2[0]);
  AssertEquals('queue empty', 0, GQ.Count());
  GQ.Free();
end;

procedure TWaitTests.TestOsWaiterTimesOut;
begin
  GQ := TWaitQueue.Create();
  AssertEquals('timed out', Ord(wrTimedOut), Ord(GQ.Wait(20)));
  AssertEquals('poll times out', Ord(wrTimedOut), Ord(GQ.Wait(0)));
  AssertEquals('left the queue', 0, GQ.Count());
  AssertFalse('a later wake finds nobody', GQ.WakeOne());
  GQ.Free();
end;

{ --- 3. timeout racing a wake ----------------------------------------------- }

const
  RACE_N = 200;

procedure RaceWaiter(Arg: Pointer);
var
  I: Int32;
begin
  I := Int32(Arg);
  GRes[I] := Ord(GQs[I].Wait(2));            { 2 ms deadline }
end;

procedure RaceWaker(Arg: Pointer);
var
  I: Int32;
begin
  I := Int32(Arg);
  FiberSleep(1 + (I mod 3));                 { 1, 2 or 3 ms: straddles it }
  GRes2[I] := Ord(GQs[I].WakeOne());
end;

procedure TWaitTests.TestTimeoutRaceFibres;
var
  I, Woken, Wakes: Int;
begin
  Reset();
  for I := 0 to RACE_N - 1 do
    GQs[I] := TWaitQueue.Create();
  for I := 0 to RACE_N - 1 do
  begin
    SpawnFiber(@RaceWaiter, Pointer(I));
    SpawnFiber(@RaceWaker, Pointer(I));
  end;
  RunSchedulerMC(4);
  Woken := 0;
  Wakes := 0;
  for I := 0 to RACE_N - 1 do
  begin
    { The wake reported a waiter if and only if that waiter reports woken:
      no wakeup is lost and none goes to a waiter that timed out. }
    AssertEquals('wake and waiter agree', GRes2[I],
      Ord(GRes[I] = Ord(wrWoken)));
    AssertEquals('queue drained', 0, GQs[I].Count());
    if GRes[I] = Ord(wrWoken) then
      Woken := Woken + 1;
    Wakes := Wakes + GRes2[I];
  end;
  AssertEquals('wakes equal woken waiters', Wakes, Woken);
  for I := 0 to RACE_N - 1 do
    GQs[I].Free();
end;

{ The waiter announces itself through GOsReady immediately before it calls
  Wait.  The test never looks at the queue: the waiter's own 1 ms deadline can
  empty the queue before the test would observe it, so queue state is not a
  safe signal. }
procedure RaceOsWaiter(Arg: Pointer);
begin
  _AtomicAddInt32(@GOsReady, 1);
  GRes[0] := Ord(GQ.Wait(1));
end;

procedure TWaitTests.TestTimeoutRaceOsThreads;
var
  I: Int;
  T: Int64;
  Start, Delay, Deadline: Int64;
  R, Started: Boolean;
begin
  GQ := TWaitQueue.Create();
  for I := 0 to 149 do
  begin
    Reset();
    T := 0;
    pthread_create(@T, nil, Pointer(@RaceOsWaiter), nil);
    Deadline := MonotonicNowNs() + Int64(10000000000);
    while (_AtomicAddInt32(@GOsReady, 0) = 0) and (MonotonicNowNs() < Deadline) do
      ;
    Started := _AtomicAddInt32(@GOsReady, 0) <> 0;
    { Land the wake around the 1 ms deadline, measured from the announce. }
    Delay := Int64(700000) + Int64(I mod 60) * Int64(10000);
    Start := MonotonicNowNs();
    while MonotonicNowNs() - Start < Delay do
      ;
    R := GQ.WakeOne();
    pthread_join(T, nil);
    AssertTrue('OS waiter reached Wait within 10 s', Started);
    AssertEquals('wake and waiter agree', Ord(R),
      Ord(GRes[0] = Ord(wrWoken)));
    AssertEquals('queue drained', 0, GQ.Count());
  end;
  GQ.Free();
end;

{ --- 4. cancel removes the waiter; the next wake goes to the next ----------- }

procedure CancelWaiter(Arg: Pointer);
var
  Id: Int32;
begin
  Id := Int32(Arg);
  try
    if GQ.Wait(-1) = wrWoken then
      NoteServed(Id);
  except
    on E: EFiberCancelled do
      GCancelled[Id] := 1;
  end;
end;

procedure CancelOrchestrator(Arg: Pointer);
begin
  GTasks[1] := SpawnFiber(@CancelWaiter, Pointer(1));
  SpinUntilCount(GQ, 1);
  GTasks[2] := SpawnFiber(@CancelWaiter, Pointer(2));
  SpinUntilCount(GQ, 2);
  GTasks[3] := SpawnFiber(@CancelWaiter, Pointer(3));
  SpinUntilCount(GQ, 3);
  FiberCancel(GTasks[GCancelIdx]);
  SpinUntilCount(GQ, 2);                      { the cancelled one left }
  GQ.WakeOne();
  SpinUntilRec(1);
  GQ.WakeOne();
  SpinUntilRec(2);
end;

procedure TWaitTests.TestCancelRemovesMiddleWaiterFifo;
begin
  Reset();
  GQ := TWaitQueue.Create();
  GCancelIdx := 2;
  SpawnFiber(@CancelOrchestrator, nil);
  RunSchedulerMC(4);
  AssertEquals('no bounded spin gave up', 0, Int(GSpinGaveUp));
  AssertEquals('cancelled waiter saw the cancel', 1, GCancelled[2]);
  AssertEquals('first wake went to the head', 1, GOrder[0]);
  AssertEquals('second wake skipped the cancelled one', 3, GOrder[1]);
  AssertEquals('queue empty', 0, GQ.Count());
  GQ.Free();
end;

procedure TWaitTests.TestCancelHeadWakeGoesToNext;
begin
  Reset();
  GQ := TWaitQueue.Create();
  GCancelIdx := 1;
  SpawnFiber(@CancelOrchestrator, nil);
  RunSchedulerMC(4);
  AssertEquals('no bounded spin gave up', 0, Int(GSpinGaveUp));
  AssertEquals('cancelled head saw the cancel', 1, GCancelled[1]);
  AssertEquals('first wake went past the head', 2, GOrder[0]);
  AssertEquals('second wake', 3, GOrder[1]);
  AssertEquals('queue empty', 0, GQ.Count());
  GQ.Free();
end;

{ --- 5. cancel is delivered once -------------------------------------------- }

procedure OnceWaiter(Arg: Pointer);
begin
  try
    GQ.Wait(-1);
  except
    on E: EFiberCancelled do
      GFlag1 := 1;
  end;
  { Unwinding: the next wait blocks normally and times out. }
  GRes[0] := Ord(GQ.Wait(10));
  GFlag2 := 1;
end;

procedure OnceCanceller(Arg: Pointer);
begin
  SpinUntilCount(GQ, 1);
  FiberCancel(GTasks[0]);
end;

procedure TWaitTests.TestCancelDeliveredOnceFibre;
begin
  Reset();
  GQ := TWaitQueue.Create();
  GTasks[0] := SpawnFiber(@OnceWaiter, nil);
  SpawnFiber(@OnceCanceller, nil);
  RunSchedulerMC(2);
  AssertEquals('no bounded spin gave up', 0, Int(GSpinGaveUp));
  AssertEquals('first wait raised', 1, GFlag1);
  AssertEquals('second wait ran to completion', 1, GFlag2);
  AssertEquals('second wait timed out, no second raise',
    Ord(wrTimedOut), GRes[0]);
  AssertTrue('Cancelled stays set for polling', GTasks[0].Cancelled);
  AssertEquals('queue empty', 0, GQ.Count());
  GQ.Free();
end;

procedure OnceOsBody(Arg: Pointer);
begin
  SetOsCancelToken(GTok);
  try
    GQ.Wait(-1);
  except
    on E: EFiberCancelled do
      GFlag1 := 1;
  end;
  GRes[0] := Ord(GQ.Wait(10));
  GFlag2 := 1;
  SetOsCancelToken(nil);
end;

procedure TWaitTests.TestCancelDeliveredOnceOs;
var
  T, Deadline: Int64;
  Queued: Boolean;
begin
  Reset();
  GQ := TWaitQueue.Create();
  GTok := TOsCancelToken.Create();
  T := 0;
  pthread_create(@T, nil, Pointer(@OnceOsBody), nil);
  Deadline := MonotonicNowNs() + Int64(10000000000);
  while (GQ.Count() < 1) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  Queued := GQ.Count() >= 1;
  { Cancel even on timeout, so the OS thread cannot be left parked for the join. }
  GTok.RequestCancel();
  pthread_join(T, nil);
  AssertTrue('OS waiter queued within 10 s', Queued);
  AssertEquals('first wait raised', 1, GFlag1);
  AssertEquals('second wait ran to completion', 1, GFlag2);
  AssertEquals('second wait timed out, no second raise',
    Ord(wrTimedOut), GRes[0]);
  AssertEquals('queue empty', 0, GQ.Count());
  GTok.Free();
  GQ.Free();
end;

procedure TWaitTests.TestOsNonCancellableDefersCancel;
var
  Tok: TOsCancelToken;
  Raised: Boolean;
begin
  GQ := TWaitQueue.Create();
  Tok := TOsCancelToken.Create();
  SetOsCancelToken(Tok);
  Tok.EnterNonCancellable();
  Tok.RequestCancel();
  AssertEquals('wait inside the block is not interrupted',
    Ord(wrTimedOut), Ord(GQ.Wait(10)));
  Tok.LeaveNonCancellable();
  Raised := False;
  try
    GQ.Wait(10);
  except
    on E: EFiberCancelled do
      Raised := True;
  end;
  AssertTrue('first wait after the block raises', Raised);
  AssertEquals('then waits block normally', Ord(wrTimedOut),
    Ord(GQ.Wait(10)));
  SetOsCancelToken(nil);
  Tok.Free();
  GQ.Free();
end;

{ --- 6. mixed fibre and OS waiters served in arrival order ------------------ }

procedure MixedOsWaiter(Arg: Pointer);
begin
  if GQ.Wait(20000) = wrWoken then
    NoteServed(Int32(Arg));
end;

procedure MixedFibreWaiter(Arg: Pointer);
begin
  if GQ.Wait(-1) = wrWoken then
    NoteServed(Int32(Arg));
end;

procedure MixedOrchestrator(Arg: Pointer);
var
  T1, T3: Int64;
  I: Int;
begin
  T1 := 0;
  T3 := 0;
  pthread_create(@T1, nil, Pointer(@MixedOsWaiter), Pointer(1));
  SpinUntilCount(GQ, 1);
  SpawnFiber(@MixedFibreWaiter, Pointer(2));
  SpinUntilCount(GQ, 2);
  pthread_create(@T3, nil, Pointer(@MixedOsWaiter), Pointer(3));
  SpinUntilCount(GQ, 3);
  SpawnFiber(@MixedFibreWaiter, Pointer(4));
  SpinUntilCount(GQ, 4);
  for I := 1 to 4 do
  begin
    GQ.WakeOne();
    SpinUntilRec(I);
  end;
  pthread_join(T1, nil);
  pthread_join(T3, nil);
end;

procedure TWaitTests.TestMixedQueueServedInArrivalOrder;
begin
  Reset();
  GQ := TWaitQueue.Create();
  SpawnFiber(@MixedOrchestrator, nil);
  RunSchedulerMC(4);
  AssertEquals('no bounded spin gave up', 0, Int(GSpinGaveUp));
  AssertEquals('1st served', 1, GOrder[0]);
  AssertEquals('2nd served', 2, GOrder[1]);
  AssertEquals('3rd served', 3, GOrder[2]);
  AssertEquals('4th served', 4, GOrder[3]);
  AssertEquals('queue empty', 0, GQ.Count());
  GQ.Free();
end;

{ --- 7. shared-worker check ------------------------------------------------- }

procedure TWaitTests.TestSharedWorkerThreadRaises;
var
  Raised: Boolean;
begin
  AssertFalse('false until B4 sets it', IsSharedWorkerThread());
  GQ := TWaitQueue.Create();
  SetSharedWorkerThread(True);
  Raised := False;
  try
    try
      GQ.Wait(10);
    except
      on E: EBlockingWaitError do
        Raised := True;
    end;
  finally
    SetSharedWorkerThread(False);
  end;
  AssertTrue('blocking wait on a shared worker raises', Raised);
  AssertEquals('the refused wait left no waiter', 0, GQ.Count());
  AssertFalse('flag cleared', IsSharedWorkerThread());
  GQ.Free();
end;

{ --- 8. card B2b: timed fibre waits through the scheduler -------------------
  Mode 0 = single-worker RunScheduler, 1 = RunSchedulerMC(4), 2 = an own-threads
  pool.  Every wait for the pool to drain is bounded (15 s). }

var
  GPool: TSchedPool;
  GElapsedMs: Int64;

procedure BeginMode(AMode: Int);
begin
  if AMode = 2 then
  begin
    GPool := TSchedPool.Create();
    GPool.Start(2, True);
  end;
end;

function SpawnIn(AMode: Int; AProc: TFiberProc; AArg: Pointer): TFiberTask;
begin
  if AMode = 2 then
    Result := GPool.Spawn(AProc, AArg, 0)
  else
    Result := SpawnFiber(AProc, AArg);
end;

procedure EndMode(AMode: Int);
var
  Deadline: Int64;
begin
  if AMode = 0 then
  begin
    RunScheduler();
    ResetScheduler();
  end
  else if AMode = 1 then
    RunSchedulerMC(4)
  else
  begin
    Deadline := MonotonicNowNs() + Int64(15000000000);
    while (GPool.LiveCount() > 0) and (MonotonicNowNs() < Deadline) do
      FiberSleep(1);
    if GPool.LiveCount() > 0 then
      _AtomicAddInt32(@GSpinGaveUp, 1);
    GPool.Shutdown();
    GPool := nil;
  end;
end;

procedure TimedOutFibre(Arg: Pointer);
var
  T0: Int64;
begin
  T0 := MonotonicNowNs();
  GRes[0] := Ord(GQ.Wait(30));
  GElapsedMs := (MonotonicNowNs() - T0) div Int64(1000000);
end;

procedure TWaitTests.TimedWaitTimesOutIn(AMode: Int);
begin
  Reset();
  GElapsedMs := -1;
  GQ := TWaitQueue.Create();
  BeginMode(AMode);
  SpawnIn(AMode, @TimedOutFibre, nil);
  EndMode(AMode);          { under RunScheduler a stall would raise here }
  AssertEquals('no bounded spin gave up', 0, Int(GSpinGaveUp));
  AssertEquals('timed out', Ord(wrTimedOut), GRes[0]);
  AssertTrue('waited for the deadline', GElapsedMs >= 25);
  AssertEquals('queue empty', 0, GQ.Count());
  GQ.Free();
end;

procedure TWaitTests.TestTimedWaitTimesOut_RunScheduler;
begin
  Self.TimedWaitTimesOutIn(0);
end;

procedure TWaitTests.TestTimedWaitTimesOut_RunSchedulerMC;
begin
  Self.TimedWaitTimesOutIn(1);
end;

procedure TWaitTests.TestTimedWaitTimesOut_OwnPool;
begin
  Self.TimedWaitTimesOutIn(2);
end;

procedure TimedWokenWaiter(Arg: Pointer);
var
  T0: Int64;
begin
  T0 := MonotonicNowNs();
  GRes[0] := Ord(GQ.Wait(20000));
  GElapsedMs := (MonotonicNowNs() - T0) div Int64(1000000);
end;

procedure TimedWokenWaker(Arg: Pointer);
begin
  SpinUntilCount(GQ, 1);
  FiberSleep(3);
  GRes2[0] := Ord(GQ.WakeOne());
end;

procedure TWaitTests.TimedWaitWokenIn(AMode: Int);
begin
  Reset();
  GElapsedMs := -1;
  GQ := TWaitQueue.Create();
  BeginMode(AMode);
  SpawnIn(AMode, @TimedWokenWaiter, nil);
  SpawnIn(AMode, @TimedWokenWaker, nil);
  EndMode(AMode);
  AssertEquals('no bounded spin gave up', 0, Int(GSpinGaveUp));
  AssertEquals('woken before the deadline', Ord(wrWoken), GRes[0]);
  AssertEquals('wake reported a waiter', 1, GRes2[0]);
  AssertTrue('well before the 20 s deadline', GElapsedMs < 15000);
  AssertEquals('queue empty', 0, GQ.Count());
  GQ.Free();
end;

procedure TWaitTests.TestTimedWaitWoken_RunScheduler;
begin
  Self.TimedWaitWokenIn(0);
end;

procedure TWaitTests.TestTimedWaitWoken_RunSchedulerMC;
begin
  Self.TimedWaitWokenIn(1);
end;

procedure TWaitTests.TestTimedWaitWoken_OwnPool;
begin
  Self.TimedWaitWokenIn(2);
end;

{ The timeout-versus-wake race of test 3, in the other scheduler modes.  The
  wake reported a waiter if and only if that waiter reports woken. }
procedure TWaitTests.TimeoutRaceIn(AMode: Int);
var
  I, Woken, Wakes: Int;
begin
  Reset();
  for I := 0 to RACE_N - 1 do
    GQs[I] := TWaitQueue.Create();
  BeginMode(AMode);
  for I := 0 to RACE_N - 1 do
  begin
    SpawnIn(AMode, @RaceWaiter, Pointer(I));
    SpawnIn(AMode, @RaceWaker, Pointer(I));
  end;
  EndMode(AMode);
  AssertEquals('no bounded spin gave up', 0, Int(GSpinGaveUp));
  Woken := 0;
  Wakes := 0;
  for I := 0 to RACE_N - 1 do
  begin
    AssertEquals('wake and waiter agree', GRes2[I],
      Ord(GRes[I] = Ord(wrWoken)));
    AssertEquals('queue drained', 0, GQs[I].Count());
    if GRes[I] = Ord(wrWoken) then
      Woken := Woken + 1;
    Wakes := Wakes + GRes2[I];
  end;
  AssertEquals('wakes equal woken waiters', Wakes, Woken);
  for I := 0 to RACE_N - 1 do
    GQs[I].Free();
end;

procedure TWaitTests.TestTimeoutRace_RunScheduler;
begin
  Self.TimeoutRaceIn(0);
end;

procedure TWaitTests.TestTimeoutRace_OwnPool;
begin
  Self.TimeoutRaceIn(2);
end;

{ Cancel while parked in a TIMED wait: raised once, then a later timed wait
  during unwinding blocks normally and times out. }
procedure TimedOnceWaiter(Arg: Pointer);
var
  T0: Int64;
begin
  T0 := MonotonicNowNs();
  try
    GQ.Wait(20000);
  except
    on E: EFiberCancelled do
      GFlag1 := 1;
  end;
  GElapsedMs := (MonotonicNowNs() - T0) div Int64(1000000);
  GRes[0] := Ord(GQ.Wait(10));
  GFlag2 := 1;
end;

procedure TWaitTests.TimedCancelOnceIn(AMode: Int);
begin
  Reset();
  GElapsedMs := -1;
  GQ := TWaitQueue.Create();
  BeginMode(AMode);
  GTasks[0] := SpawnIn(AMode, @TimedOnceWaiter, nil);
  SpawnIn(AMode, @OnceCanceller, nil);
  EndMode(AMode);
  AssertEquals('no bounded spin gave up', 0, Int(GSpinGaveUp));
  AssertEquals('first wait raised', 1, GFlag1);
  AssertTrue('the cancel woke the parked fibre', GElapsedMs < 15000);
  AssertEquals('second wait ran to completion', 1, GFlag2);
  AssertEquals('second wait timed out, no second raise',
    Ord(wrTimedOut), GRes[0]);
  AssertTrue('Cancelled stays set for polling', GTasks[0].Cancelled);
  AssertEquals('queue empty', 0, GQ.Count());
  GQ.Free();
end;

procedure TWaitTests.TestTimedCancelDeliveredOnce_RunScheduler;
begin
  Self.TimedCancelOnceIn(0);
end;

procedure TWaitTests.TestTimedCancelDeliveredOnce_OwnPool;
begin
  Self.TimedCancelOnceIn(2);
end;

{ A timed wait inside NonCancellable is not cut short by FiberCancel; the
  pending cancel is delivered at the first wait after the block. }
procedure NcTimedWaiter(Arg: Pointer);
var
  T0: Int64;
begin
  try
    NonCancellable(
      procedure
      begin
        T0 := MonotonicNowNs();
        GRes[0] := Ord(GQ.Wait(150));
        GElapsedMs := (MonotonicNowNs() - T0) div Int64(1000000);
      end);
    GFlag1 := 1;
    GQ.Wait(20000);              { first wait after the block raises }
    GFlag1 := 99;
  except
    on E: EFiberCancelled do
      GFlag2 := 1;
  end;
end;

procedure TWaitTests.TimedNonCancellableIn(AMode: Int);
begin
  Reset();
  GElapsedMs := -1;
  GQ := TWaitQueue.Create();
  BeginMode(AMode);
  GTasks[0] := SpawnIn(AMode, @NcTimedWaiter, nil);
  SpawnIn(AMode, @OnceCanceller, nil);
  EndMode(AMode);
  AssertEquals('no bounded spin gave up', 0, Int(GSpinGaveUp));
  AssertEquals('the shielded wait ran to its deadline', Ord(wrTimedOut), GRes[0]);
  AssertTrue('not cut short by the cancel', GElapsedMs >= 120);
  AssertEquals('the block completed', 1, GFlag1);
  AssertEquals('delivered at the first wait after the block', 1, GFlag2);
  AssertEquals('queue empty', 0, GQ.Count());
  GQ.Free();
end;

procedure TWaitTests.TestTimedWaitInNonCancellableNotCutShort_RunScheduler;
begin
  Self.TimedNonCancellableIn(0);
end;

procedure TWaitTests.TestTimedWaitInNonCancellableNotCutShort_OwnPool;
begin
  Self.TimedNonCancellableIn(2);
end;

{ Cancel racing the waiter's commit to park (card B5c).  The canceller spins
  on the queue count WITHOUT sleeping and cancels the moment the waiter is
  enqueued, which lands in the waiter's window between its CancelPending check
  and its park.  A cancel that falls in that window used to be lost: the timed
  park slept to its 15 s deadline.  Each trial is bounded; a trial whose waiter
  does not finish within 5 s counts as a lost wake and ends the test. }
var
  GRaceTask: TFiberTask;
  GRaceDone: Int32;
  GRaceRaised: Int32;

procedure CommitWaiter(Arg: Pointer);
begin
  try
    GQ.Wait(15000);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GRaceRaised, 1);
  end;
  _AtomicAddInt32(@GRaceDone, 1);
end;

procedure CommitCanceller(Arg: Pointer);
var
  Deadline: Int64;
begin
  Deadline := MonotonicNowNs() + Int64(10000000000);
  while (GQ.Count() < 1) and (MonotonicNowNs() < Deadline) do
    ;
  if GQ.Count() < 1 then
    _AtomicAddInt32(@GSpinGaveUp, 1);
  FiberCancel(GRaceTask);
end;

procedure TWaitTests.TestCancelRacesParkCommit_OwnPool;
const
  TRIALS = 300;
var
  I: Int;
  Lost: Boolean;
  Deadline: Int64;
begin
  Reset();
  GRaceDone := 0;
  GRaceRaised := 0;
  GQ := TWaitQueue.Create();
  BeginMode(2);
  Lost := False;
  I := 0;
  while (I < TRIALS) and (not Lost) do
  begin
    GRaceTask := GPool.Spawn(@CommitWaiter, nil, 0);
    GPool.Spawn(@CommitCanceller, nil, 0);
    Deadline := MonotonicNowNs() + Int64(5000000000);
    while (_AtomicAddInt32(@GRaceDone, 0) < I + 1) and
          (MonotonicNowNs() < Deadline) do
      FiberSleep(1);
    Lost := _AtomicAddInt32(@GRaceDone, 0) < I + 1;
    I := I + 1;
  end;
  EndMode(2);
  AssertFalse('a cancel racing the park commit was lost', Lost);
  AssertEquals('no bounded spin gave up', 0, Int(GSpinGaveUp));
  AssertEquals('every trial raised the cancel exactly once', TRIALS,
    Int(GRaceRaised));
  AssertEquals('queue empty', 0, GQ.Count());
  GQ.Free();
end;

initialization
  RegisterTest(TWaitTests);

end.
