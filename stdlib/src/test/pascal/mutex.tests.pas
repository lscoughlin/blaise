{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for the shared TMutex (async.mutex, card B3): mutual exclusion for
  fibres of a pool and for OS threads in the same run, FIFO hand-off across
  caller kinds, timeout and cancel races with no leaked ownership, the
  EMutexError cases, and an off-scheduler caller that now blocks while another
  context holds the lock.

  OS-context callers are plain pthreads (no fibre, no scheduler).  Races are
  checked with per-iteration equivalences, never with timing.

  NATIVE BACKEND ONLY.  Self-registers via the initialization section. }

unit Mutex.Tests;

interface

uses
  blaise.testing, SysUtils, async.fibers, async.wait, async.errors,
  async.mutex;

type
  TMutexTests = class(TTestCase)
  private
    procedure TimedLockIn(AMode: Int);
  published
    procedure TestMutualExclusionFibrePool;
    procedure TestMutualExclusionFibresAndOsThreads;
    procedure TestFifoAcrossKinds;
    procedure TestTimeoutRaceFibres;
    procedure TestTimeoutRaceOsThread;
    procedure TestCancelRaceFibres;
    procedure TestCancelAfterHandOffReleases;
    procedure TestOsCancelLeavesNoLeak;
    procedure TestRelockByOwnerRaises;
    procedure TestUnlockByNonOwnerRaises;
    procedure TestTryLock;
    procedure TestOffSchedulerCallerBlocks;
    { card B2b: timed Lock parks through the scheduler's timer heap }
    procedure TestTimedLock_RunScheduler;
    procedure TestTimedLock_RunSchedulerMC;
    procedure TestTimedLock_OwnPool;
  end;

implementation

uses
  runtime.atomic, runtime.thread;

const
  MAXN = 256;

var
  GM: TMutex;
  GMs: array[0..MAXN - 1] of TMutex;
  GTasks: array[0..MAXN - 1] of TFiberTask;
  GRes: array[0..MAXN - 1] of Int32;
  GShared: Int;                  { protected by GM; non-atomic on purpose }
  GFlag: Int32;
  GFlag2: Int32;
  GOrder: array[0..15] of Int32;
  GRecN: Int32;
  GTok: TOsCancelToken;

procedure Reset;
var
  I: Int;
begin
  for I := 0 to MAXN - 1 do
  begin
    GRes[I] := -1;
    GTasks[I] := nil;
  end;
  for I := 0 to 15 do
    GOrder[I] := 0;
  GRecN := 0;
  GFlag := 0;
  GFlag2 := 0;
  GShared := 0;
end;

procedure SpinNs(ANs: Int64);
var
  Start: Int64;
begin
  Start := MonotonicNowNs();
  while MonotonicNowNs() - Start < ANs do
    ;
end;

{ --- mutual exclusion ------------------------------------------------------- }

const
  NFIB = 8;
  NOS = 3;
  ITERS = 40;

procedure FibreWorker(Arg: Pointer);
var
  I, V: Int;
begin
  for I := 0 to ITERS - 1 do
  begin
    GM.Lock();
    V := GShared;
    FiberYield();               { suspend while holding the lock }
    GShared := V + 1;
    GM.Unlock();
  end;
end;

procedure OsWorker(Arg: Pointer);
var
  I, V: Int;
begin
  for I := 0 to ITERS - 1 do
  begin
    GM.Lock();
    V := GShared;
    SpinNs(20000);
    GShared := V + 1;
    GM.Unlock();
  end;
end;

procedure TMutexTests.TestMutualExclusionFibrePool;
var
  I: Int;
begin
  Reset();
  GM := TMutex.Create();
  for I := 0 to NFIB - 1 do
    SpawnFiber(@FibreWorker, nil);
  RunSchedulerMC(4);
  ResetScheduler();
  AssertEquals('every critical section was exclusive',
    NFIB * ITERS, GShared);
  AssertTrue('free afterwards', GM.TryLock());
  GM.Unlock();
  GM.Free();
end;

procedure TMutexTests.TestMutualExclusionFibresAndOsThreads;
var
  I: Int;
  T: array[0..NOS - 1] of Int64;
begin
  Reset();
  GM := TMutex.Create();
  for I := 0 to NOS - 1 do
  begin
    T[I] := 0;
    pthread_create(@T[I], nil, Pointer(@OsWorker), nil);
  end;
  for I := 0 to NFIB - 1 do
    SpawnFiber(@FibreWorker, nil);
  RunSchedulerMC(4);
  ResetScheduler();
  for I := 0 to NOS - 1 do
    pthread_join(T[I], nil);
  AssertEquals('fibres and OS threads excluded each other',
    (NFIB + NOS) * ITERS, GShared);
  AssertTrue('free afterwards', GM.TryLock());
  GM.Unlock();
  GM.Free();
end;

{ --- FIFO across kinds ------------------------------------------------------ }

procedure NoteServed(AId: Int32);
var
  K: Int32;
begin
  K := _AtomicAddInt32(@GRecN, 1);
  GOrder[K] := AId;
end;

procedure FifoFibreWaiter(Arg: Pointer);
begin
  GM.Lock();
  NoteServed(Int32(Arg));
  GM.Unlock();
end;

procedure FifoOsWaiter(Arg: Pointer);
begin
  GM.Lock();
  NoteServed(Int32(Arg));
  GM.Unlock();
end;

procedure FifoOrchestrator(Arg: Pointer);
var
  T: array[0..3] of Int64;
  I: Int;
  Deadline: Int64;
begin
  GM.Lock();
  { Waiters 1..4 alternate fibre, OS thread, fibre, OS thread; each is given
    time to block before the next arrives. }
  for I := 1 to 4 do
  begin
    if (I mod 2) = 1 then
      SpawnFiber(@FifoFibreWaiter, Pointer(I))
    else
    begin
      T[I - 1] := 0;
      pthread_create(@T[I - 1], nil, Pointer(@FifoOsWaiter), Pointer(I));
    end;
    FiberSleep(40);
  end;
  GM.Unlock();
  { Bounded (10 s): a stalled waiter leaves GRecN short, which the test reports. }
  Deadline := MonotonicNowNs() + Int64(10000000000);
  while (_AtomicAddInt32(@GRecN, 0) < 4) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  pthread_join(T[1], nil);
  pthread_join(T[3], nil);
end;

procedure TMutexTests.TestFifoAcrossKinds;
var
  I: Int;
begin
  Reset();
  GM := TMutex.Create();
  SpawnFiber(@FifoOrchestrator, nil);
  RunScheduler();
  ResetScheduler();
  for I := 0 to 3 do
    AssertEquals('served in arrival order', I + 1, GOrder[I]);
  AssertTrue('free afterwards', GM.TryLock());
  GM.Unlock();
  GM.Free();
end;

{ --- timeout and cancel races ----------------------------------------------- }

const
  RACE_N = 100;

procedure RaceHolder(Arg: Pointer);
var
  I: Int32;
begin
  I := Int32(Arg);
  GMs[I].Lock();
  FiberSleep(1 + (I mod 3));
  GMs[I].Unlock();
end;

procedure TimedWaiter(Arg: Pointer);
var
  I: Int32;
begin
  I := Int32(Arg);
  if GMs[I].Lock(2) then
  begin
    GRes[I] := 1;
    GMs[I].Unlock();
  end
  else
    GRes[I] := 2;
end;

procedure TMutexTests.TestTimeoutRaceFibres;
var
  I: Int;
begin
  Reset();
  for I := 0 to RACE_N - 1 do
    GMs[I] := TMutex.Create();
  for I := 0 to RACE_N - 1 do
  begin
    SpawnFiber(@RaceHolder, Pointer(I));
    SpawnFiber(@TimedWaiter, Pointer(I));
  end;
  RunSchedulerMC(4);
  ResetScheduler();
  for I := 0 to RACE_N - 1 do
  begin
    AssertTrue('waiter finished (got the lock or timed out)',
      (GRes[I] = 1) or (GRes[I] = 2));
    AssertTrue('no leaked ownership', GMs[I].TryLock());
    GMs[I].Unlock();
    GMs[I].Free();
  end;
end;

procedure CancelWaiter(Arg: Pointer);
var
  I: Int32;
begin
  I := Int32(Arg);
  try
    GMs[I].Lock();
    GRes[I] := 1;
    GMs[I].Unlock();
  except
    on E: EFiberCancelled do
      GRes[I] := 3;
  end;
end;

procedure Canceller(Arg: Pointer);
var
  I: Int32;
begin
  I := Int32(Arg);
  FiberSleep(1 + (I mod 3));
  FiberCancel(GTasks[I]);
end;

procedure TMutexTests.TestCancelRaceFibres;
var
  I: Int;
begin
  Reset();
  for I := 0 to RACE_N - 1 do
    GMs[I] := TMutex.Create();
  for I := 0 to RACE_N - 1 do
  begin
    SpawnFiber(@RaceHolder, Pointer(I));
    GTasks[I] := SpawnFiber(@CancelWaiter, Pointer(I));
    SpawnFiber(@Canceller, Pointer(I));
  end;
  RunSchedulerMC(4);
  ResetScheduler();
  for I := 0 to RACE_N - 1 do
  begin
    AssertTrue('waiter got the lock or was cancelled',
      (GRes[I] = 1) or (GRes[I] = 3));
    AssertTrue('no leaked ownership', GMs[I].TryLock());
    GMs[I].Unlock();
    GMs[I].Free();
  end;
end;

{ Unlock hands the mutex to a waiter, then the waiter is cancelled before it
  runs: nobody else is queued, so the departing waiter must release it. }
procedure HandOffWaiter(Arg: Pointer);
begin
  try
    GM.Lock();
    GRes[0] := 1;
    GM.Unlock();
  except
    on E: EFiberCancelled do
      GRes[0] := 3;
  end;
end;

procedure HandOffOrchestrator(Arg: Pointer);
var
  Deadline: Int64;
begin
  GM.Lock();
  GTasks[0] := SpawnFiber(@HandOffWaiter, nil);
  FiberSleep(20);                 { the waiter is parked }
  if Int32(Arg) = 0 then
  begin
    GM.Unlock();                  { chooses the waiter ... }
    FiberCancel(GTasks[0]);       { ... which is then cancelled }
  end
  else
  begin
    FiberCancel(GTasks[0]);       { cancelled first ... }
    GM.Unlock();                  { ... so Unlock must find nobody }
  end;
  { Bounded (10 s): if the waiter never reports, GRes[0] stays -1 and the
    test's 'waiter finished' assertion fails instead of the run hanging. }
  Deadline := MonotonicNowNs() + Int64(10000000000);
  while (GRes[0] = -1) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
end;

procedure TMutexTests.TestCancelAfterHandOffReleases;
var
  K: Int;
begin
  for K := 0 to 1 do
  begin
    Reset();
    GM := TMutex.Create();
    SpawnFiber(@HandOffOrchestrator, Pointer(K));
    RunScheduler();
    ResetScheduler();
    AssertTrue('waiter finished', (GRes[0] = 1) or (GRes[0] = 3));
    AssertTrue('mutex not leaked', GM.TryLock());
    GM.Unlock();
    GM.Free();
  end;
end;

procedure OsTimedWaiter(Arg: Pointer);
begin
  if GM.Lock(1) then
  begin
    GRes[0] := 1;
    GM.Unlock();
  end
  else
    GRes[0] := 2;
end;

procedure TMutexTests.TestTimeoutRaceOsThread;
var
  I: Int;
  T: Int64;
begin
  GM := TMutex.Create();
  for I := 0 to 99 do
  begin
    Reset();
    GM.Lock();
    T := 0;
    pthread_create(@T, nil, Pointer(@OsTimedWaiter), nil);
    SpinNs(Int64(700000) + Int64(I mod 60) * Int64(10000));
    GM.Unlock();
    pthread_join(T, nil);
    AssertTrue('waiter got the lock or timed out',
      (GRes[0] = 1) or (GRes[0] = 2));
    AssertTrue('no leaked ownership', GM.TryLock());
    GM.Unlock();
  end;
  GM.Free();
end;

procedure OsCancelWaiter(Arg: Pointer);
begin
  SetOsCancelToken(GTok);
  try
    GM.Lock();
    GRes[0] := 1;
    GM.Unlock();
  except
    on E: EFiberCancelled do
      GRes[0] := 3;
  end;
  SetOsCancelToken(nil);
end;

procedure TMutexTests.TestOsCancelLeavesNoLeak;
var
  T: Int64;
begin
  Reset();
  GM := TMutex.Create();
  GTok := TOsCancelToken.Create();
  GM.Lock();
  T := 0;
  pthread_create(@T, nil, Pointer(@OsCancelWaiter), nil);
  FiberSleep(50);                 { let it block }
  GTok.RequestCancel();
  pthread_join(T, nil);
  AssertEquals('OS waiter was cancelled', 3, GRes[0]);
  GM.Unlock();
  AssertTrue('mutex not leaked', GM.TryLock());
  GM.Unlock();
  GTok.Free();
  GM.Free();
end;

{ --- errors, TryLock -------------------------------------------------------- }

procedure RelockFibre(Arg: Pointer);
begin
  GM.Lock();
  try
    GM.Lock();
  except
    on E: EMutexError do
      GFlag := 1;
  end;
  GM.Unlock();
  try
    GM.Unlock();
  except
    on E: EMutexError do
      GFlag2 := 1;
  end;
end;

procedure TMutexTests.TestRelockByOwnerRaises;
begin
  Reset();
  GM := TMutex.Create();
  SpawnFiber(@RelockFibre, nil);
  RunScheduler();
  ResetScheduler();
  AssertEquals('relock by the owner raised EMutexError', 1, GFlag);
  AssertEquals('unlock of a free mutex raised EMutexError', 1, GFlag2);
  AssertTrue('still usable', GM.TryLock());
  GM.Unlock();
  GM.Free();
end;

procedure NonOwnerUnlockOs(Arg: Pointer);
begin
  try
    GM.Unlock();
  except
    on E: EMutexError do
      GFlag := 1;
  end;
end;

procedure NonOwnerUnlockFibre(Arg: Pointer);
begin
  try
    GM.Unlock();
  except
    on E: EMutexError do
      GFlag2 := 1;
  end;
end;

procedure TMutexTests.TestUnlockByNonOwnerRaises;
var
  T: Int64;
begin
  Reset();
  GM := TMutex.Create();
  GM.Lock();                      { owned by this thread's root context }
  T := 0;
  pthread_create(@T, nil, Pointer(@NonOwnerUnlockOs), nil);
  pthread_join(T, nil);
  SpawnFiber(@NonOwnerUnlockFibre, nil);
  RunScheduler();
  ResetScheduler();
  AssertEquals('OS thread non-owner unlock raised', 1, GFlag);
  AssertEquals('fibre non-owner unlock raised', 1, GFlag2);
  AssertFalse('ownership unchanged', GM.TryLock());
  GM.Unlock();
  GM.Free();
end;

procedure TryLockOs(Arg: Pointer);
begin
  GFlag := Ord(GM.TryLock());
  if GFlag = 1 then
    GM.Unlock();
end;

procedure TMutexTests.TestTryLock;
var
  T: Int64;
begin
  Reset();
  GM := TMutex.Create();
  AssertTrue('free mutex', GM.TryLock());
  T := 0;
  pthread_create(@T, nil, Pointer(@TryLockOs), nil);
  pthread_join(T, nil);
  AssertEquals('held mutex: TryLock fails from another context', 0, GFlag);
  GM.Unlock();
  T := 0;
  pthread_create(@T, nil, Pointer(@TryLockOs), nil);
  pthread_join(T, nil);
  AssertEquals('released mutex: TryLock succeeds', 1, GFlag);
  AssertTrue('and it was released again', GM.TryLock());
  GM.Unlock();
  GM.Free();
end;

{ --- off-scheduler caller blocks -------------------------------------------- }

procedure OffSchedulerCaller(Arg: Pointer);
begin
  GM.Lock();
  { The fibre sets GFlag before it unlocks; the old TFiberMutex returned from
    Lock at once, with GFlag still 0. }
  GRes[0] := _AtomicAddInt32(@GFlag, 0);
  GM.Unlock();
end;

procedure OffSchedulerHolder(Arg: Pointer);
var
  T: Int64;
begin
  GM.Lock();
  T := 0;
  pthread_create(@T, nil, Pointer(@OffSchedulerCaller), nil);
  FiberSleep(80);
  _AtomicAddInt32(@GFlag, 1);
  GM.Unlock();
  pthread_join(T, nil);
end;

procedure TMutexTests.TestOffSchedulerCallerBlocks;
begin
  Reset();
  GM := TMutex.Create();
  SpawnFiber(@OffSchedulerHolder, nil);
  RunScheduler();
  ResetScheduler();
  AssertEquals('OS caller waited for the holder to release', 1, GRes[0]);
  AssertTrue('free afterwards', GM.TryLock());
  GM.Unlock();
  GM.Free();
end;

{ --- card B2b: timed Lock in the three scheduler modes ----------------------
  A holder keeps the mutex for 150 ms.  One fibre's Lock(30) must time out; a
  second fibre's Lock(20000) must be handed the mutex when the holder lets go.
  Mode 0 = RunScheduler (a stall would raise), 1 = RunSchedulerMC(4), 2 = an
  own-threads pool.  Every spin is bounded (10 s). }

var
  GPool: TSchedPool;
  GHeld: Int32;                 { atomic: the holder owns the mutex }
  GGaveUp: Int32;               { atomic: a bounded spin timed out }

procedure SpinHeld;
var
  Deadline: Int64;
begin
  Deadline := MonotonicNowNs() + Int64(10000000000);
  while (_AtomicAddInt32(@GHeld, 0) = 0) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  if _AtomicAddInt32(@GHeld, 0) = 0 then
    _AtomicAddInt32(@GGaveUp, 1);
end;

procedure TimedHolder(Arg: Pointer);
begin
  GM.Lock();
  _AtomicAddInt32(@GHeld, 1);
  FiberSleep(150);
  GM.Unlock();
end;

procedure TimedLockShort(Arg: Pointer);
var
  T0: Int64;
begin
  SpinHeld();
  T0 := MonotonicNowNs();
  if GM.Lock(30) then
  begin
    GRes[0] := 1;
    GM.Unlock();
  end
  else
    GRes[0] := 2;
  GRes[2] := Int32((MonotonicNowNs() - T0) div Int64(1000000));
end;

procedure TimedLockLong(Arg: Pointer);
begin
  SpinHeld();
  if GM.Lock(20000) then
  begin
    GRes[1] := 1;
    GM.Unlock();
  end
  else
    GRes[1] := 2;
end;

procedure TMutexTests.TimedLockIn(AMode: Int);
var
  Deadline: Int64;
begin
  Reset();
  GHeld := 0;
  GGaveUp := 0;
  GM := TMutex.Create();
  if AMode = 2 then
  begin
    GPool := TSchedPool.Create();
    GPool.Start(2, True);
    GPool.Spawn(@TimedHolder, nil, 0);
    GPool.Spawn(@TimedLockShort, nil, 0);
    GPool.Spawn(@TimedLockLong, nil, 0);
    Deadline := MonotonicNowNs() + Int64(15000000000);
    while (GPool.LiveCount() > 0) and (MonotonicNowNs() < Deadline) do
      FiberSleep(1);
    if GPool.LiveCount() > 0 then
      GGaveUp := GGaveUp + 1;
    GPool.Shutdown();
    GPool := nil;
  end
  else
  begin
    SpawnFiber(@TimedHolder, nil);
    SpawnFiber(@TimedLockShort, nil);
    SpawnFiber(@TimedLockLong, nil);
    if AMode = 0 then
    begin
      RunScheduler();
      ResetScheduler();
    end
    else
      RunSchedulerMC(4);
  end;
  AssertEquals('no bounded spin gave up', 0, Int(GGaveUp));
  AssertEquals('the short timed Lock timed out', 2, GRes[0]);
  AssertTrue('it waited for its deadline', GRes[2] >= 25);
  AssertEquals('the long timed Lock acquired after the release', 1, GRes[1]);
  AssertTrue('free afterwards', GM.TryLock());
  GM.Unlock();
  GM.Free();
end;

procedure TMutexTests.TestTimedLock_RunScheduler;
begin
  Self.TimedLockIn(0);
end;

procedure TMutexTests.TestTimedLock_RunSchedulerMC;
begin
  Self.TimedLockIn(1);
end;

procedure TMutexTests.TestTimedLock_OwnPool;
begin
  Self.TimedLockIn(2);
end;

initialization
  RegisterTest(TMutexTests);

end.
