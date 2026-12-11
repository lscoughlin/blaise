{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for TLockFreeBlockingQueue<T> (async.collections, card G4).

  THE FACTORY.  Every copied test runs the same assertions against both
  implementations through MakeQueue: qkLockBased builds TBlockingQueue<T>,
  qkLockFree builds TLockFreeBlockingQueue<T>.  The worker procedures below
  talk to the shared IBlockingQueue<Int> globals, so the assertion code is
  identical for both sides; only the factory argument differs.  No copied
  assertion is weakened: where the original suite used capacity 1, both
  sides run with capacity 2 instead, because the lock-free queue's
  effective bound is the ring capacity (the constructor argument rounded
  up to a power of two, minimum 2 — a capacity of 1 behaves as 2, stated in
  the unit header and in docs/concurrency-api.adoc).  The properties under
  test (blocking when full, FIFO order, wakeups, drain, cancellation) are
  the same with capacity 2; the fill loops count what they put so the
  assertions stay exact.

  NEW TESTS (lock-free side only): Close with many waiters on both sides,
  a parked timed wait expiring on each side, an OS-thread putter cancelled
  through its token, an 8-producer/8-consumer conservation run, a Close
  drain check (parked takers, late enqueues, Close, drain count — the G6
  799/800 conservation interleaving), a string round-trip (managed values
  through the ring), and a bad-capacity constructor check.

  BOUNDED WAITS.  As in blockingqueue.tests.pas: every wait in a worker is
  a timed call (PutWithin/TakeWithin with WAIT_MS), so a broken queue makes
  a worker record a failure and return instead of hanging the run.  The
  untimed Put/Take calls appear only where they cannot block.  Timing is
  asserted only as a lower bound or a loose upper bound.

  NATIVE BACKEND ONLY.  Self-registers via the initialization section. }

unit Lfblockingqueue.Tests;

interface

uses
  blaise.testing, SysUtils, async.errors, async.fibers, async.collections,
  async.wait;

type
  TLFBlockingQueueTests = class(TTestCase)
  published
    procedure TestConservation_BothQueues;
    procedure TestBoundedPut_BlocksUntilRoom_BothQueues;
    procedure TestTimedWaits_BudgetsAndWakeups_BothQueues;
    procedure TestClose_WakesWaitersAndDrains_BothQueues;
    procedure TestCancel_TakerLeavesQueue_BothQueues;
    procedure TestCancel_PutterLeavesQueue_BothQueues;
    procedure TestCancel_OsTakerLeavesQueue_BothQueues;
    procedure TestPingPong_InOrder_BothQueues;
    procedure TestCloseWhileWaiting_ManyWaiters;
    procedure TestTimedExpiry_ParkedWaits;
    procedure TestCancel_OsPutterLeavesQueue;
    procedure TestEightProducersConsumers;
    procedure TestCloseDrain_ParkedTakerLateEnqueue;
    procedure TestString_RoundTrip;
    procedure TestCreate_BadCapacityRaises;
  end;

implementation

uses
  runtime.atomic, runtime.thread;

const
  WAIT_MS = 10000;           { the bound on every wait in these tests }

type
  TQueueKind = (qkLockBased, qkLockFree);

{ --- the factory ---------------------------------------------------------- }

function MakeQueue(AKind: TQueueKind; ACap: Int32): IBlockingQueue<Int>;
begin
  if AKind = qkLockBased then
    Result := TBlockingQueue<Int>.Create(ACap)
  else
    Result := TLockFreeBlockingQueue<Int>.Create(ACap);
end;

{ Fibre wait, bounded: return once the counter at AFlag is nonzero; a bound
  reached is a failure. }
procedure LfbqAwaitFlag(AFlag: Pointer);
var
  N: Int;
begin
  N := 0;
  while (_AtomicAddInt32(AFlag, 0) = 0) and (N < 10000) do
  begin
    FiberSleep(1);
    N := N + 1;
  end;
end;

{ --- conservation: fibres and pthreads, many producers and consumers ------ }

const
  CONS_PRODUCERS = 4;        { 2 fibres + 2 pthreads }
  CONS_PER = 200;            { values P*CONS_PER + I }
  CONS_TOTAL = 800;

var
  CQ: IBlockingQueue<Int>;
  CFails: Int32;             { failed expectations raised inside workers }
  CTaken: Int32;
  CProdDone: Int32;
  CSeen: array[0..799] of Int32;

{ Producer P puts its CONS_PER values.  The producer that finishes last (old
  counter value CONS_PRODUCERS - 1) closes the queue, so consumers drain. }
procedure ConsProducer(AArg: Pointer);
var
  I, P, Old: Int;
begin
  P := Int32(AArg);
  for I := 0 to CONS_PER - 1 do
    if not CQ.PutWithin(P * CONS_PER + I, WAIT_MS) then
      _AtomicAddInt32(@CFails, 1);
  Old := _AtomicAddInt32(@CProdDone, 1);
  if Old = CONS_PRODUCERS - 1 then
    CQ.Close();
end;

{ Take until the queue reports closed and drained.  A timed-out take (the
  queue was not closed) is a failure, and ends the worker. }
procedure ConsConsumer(AArg: Pointer);
var
  V: Int;
begin
  while CQ.TakeWithin(WAIT_MS, V) do
  begin
    if (V < 0) or (V >= CONS_TOTAL) then
      _AtomicAddInt32(@CFails, 1)
    else
      _AtomicAddInt32(@CSeen[V], 1);
    _AtomicAddInt32(@CTaken, 1);
  end;
  if not CQ.Closed then
    _AtomicAddInt32(@CFails, 1);
end;

procedure ConsRun(AKind: TQueueKind);
var
  I: Int;
  TP: array[0..1] of Int64;
  TC: Int64;
begin
  CQ := MakeQueue(AKind, 4);
  CFails := 0;
  CTaken := 0;
  CProdDone := 0;
  for I := 0 to CONS_TOTAL - 1 do
    CSeen[I] := 0;
  TP[0] := 0;
  TP[1] := 0;
  TC := 0;
  pthread_create(@TP[0], nil, Pointer(@ConsProducer), Pointer(2));
  pthread_create(@TP[1], nil, Pointer(@ConsProducer), Pointer(3));
  pthread_create(@TC, nil, Pointer(@ConsConsumer), nil);
  SpawnFiber(@ConsProducer, Pointer(0));
  SpawnFiber(@ConsProducer, Pointer(1));
  SpawnFiber(@ConsConsumer, nil);
  SpawnFiber(@ConsConsumer, nil);
  RunSchedulerMC(4);
  pthread_join(TP[0], nil);
  pthread_join(TP[1], nil);
  pthread_join(TC, nil);
end;

procedure TLFBlockingQueueTests.TestConservation_BothQueues;
var
  I, Bad: Int;
begin
  ConsRun(qkLockBased);
  AssertEquals('no worker expectation failed (lock-based)', 0, CFails);
  AssertEquals('every value put was taken (lock-based)', CONS_TOTAL, CTaken);
  Bad := 0;
  for I := 0 to CONS_TOTAL - 1 do
    if CSeen[I] <> 1 then
      Bad := Bad + 1;
  AssertEquals('every value taken exactly once (lock-based)', 0, Bad);
  AssertEquals('queue empty at the end (lock-based)', 0, CQ.Count);
  CQ := nil;
  ConsRun(qkLockFree);
  AssertEquals('no worker expectation failed (lock-free)', 0, CFails);
  AssertEquals('every value put was taken (lock-free)', CONS_TOTAL, CTaken);
  Bad := 0;
  for I := 0 to CONS_TOTAL - 1 do
    if CSeen[I] <> 1 then
      Bad := Bad + 1;
  AssertEquals('every value taken exactly once (lock-free)', 0, Bad);
  AssertEquals('queue empty at the end (lock-free)', 0, CQ.Count);
  CQ := nil;
end;

{ --- bounded Put blocks until room appears --------------------------------- }

{ Capacity 2 on both sides (see the unit header: capacity 1 would round up
  to 2 on the lock-free side).  Fill both slots, then the third Put has no
  room until a take, so it cannot have returned yet. }

var
  BQ: IBlockingQueue<Int>;
  BFails: Int32;
  BProdDone: Int32;

procedure BpProducer(AArg: Pointer);
begin
  if not BQ.PutWithin(1, WAIT_MS) then
  begin
    _AtomicAddInt32(@BFails, 1);
    Exit;
  end;
  if not BQ.PutWithin(2, WAIT_MS) then
  begin
    _AtomicAddInt32(@BFails, 1);
    Exit;
  end;
  if BQ.PutWithin(3, WAIT_MS) then
    _AtomicAddInt32(@BProdDone, 1)
  else
    _AtomicAddInt32(@BFails, 1);
end;

procedure BpDriver(AArg: Pointer);
var
  V: Int;
begin
  FiberSleep(30);
  { The third Put has no room until a take, so it cannot have returned yet.
    This holds whatever the scheduling, so the check never flakes. }
  if _AtomicAddInt32(@BProdDone, 0) <> 0 then
    _AtomicAddInt32(@BFails, 1);
  if not BQ.TakeWithin(WAIT_MS, V) then
    _AtomicAddInt32(@BFails, 1)
  else if V <> 1 then
    _AtomicAddInt32(@BFails, 1);
  if not BQ.TakeWithin(WAIT_MS, V) then
    _AtomicAddInt32(@BFails, 1)
  else if V <> 2 then
    _AtomicAddInt32(@BFails, 1);
  if not BQ.TakeWithin(WAIT_MS, V) then
    _AtomicAddInt32(@BFails, 1)
  else if V <> 3 then
    _AtomicAddInt32(@BFails, 1);
end;

procedure TLFBlockingQueueTests.TestBoundedPut_BlocksUntilRoom_BothQueues;
var
  K: TQueueKind;
begin
  K := qkLockBased;
  while True do
  begin
    BQ := MakeQueue(K, 2);
    BFails := 0;
    BProdDone := 0;
    SpawnFiber(@BpProducer, nil);
    SpawnFiber(@BpDriver, nil);
    RunSchedulerMC(2);
    if K = qkLockBased then
    begin
      AssertEquals('the blocked Put returned once room appeared (lock-based)',
        1, BProdDone);
      AssertEquals('no expectation failed (lock-based)', 0, BFails);
      AssertEquals('queue empty at the end (lock-based)', 0, BQ.Count);
    end
    else
    begin
      AssertEquals('the blocked Put returned once room appeared (lock-free)',
        1, BProdDone);
      AssertEquals('no expectation failed (lock-free)', 0, BFails);
      AssertEquals('queue empty at the end (lock-free)', 0, BQ.Count);
    end;
    BQ := nil;
    if K = qkLockFree then
      Break;
    K := qkLockFree;
  end;
end;

{ --- timed waits ------------------------------------------------------------ }

var
  TQ: IBlockingQueue<Int>;
  TFails: Int32;
  TTimedOk: Int32;

procedure TmTaker(AArg: Pointer);
var
  V: Int;
begin
  if TQ.TakeWithin(WAIT_MS, V) and (V = 9) then
    _AtomicAddInt32(@TTimedOk, 1)
  else
    _AtomicAddInt32(@TFails, 1);
end;

procedure TmPutter(AArg: Pointer);
begin
  FiberSleep(20);
  if not TQ.PutWithin(9, WAIT_MS) then
    _AtomicAddInt32(@TFails, 1);
end;

procedure TmRun(AKind: TQueueKind);
var
  Elapsed: Int64;
  Start: Int64;
  Ok: Boolean;
  Item: Int;
begin
  { Capacity 2 on both sides (see the unit header). }
  TQ := MakeQueue(AKind, 2);
  TFails := 0;
  TTimedOk := 0;

  { A timed take on an empty queue returns False after its budget. }
  Start := MonotonicNowNs();
  Ok := TQ.TakeWithin(20, Item);
  Elapsed := (MonotonicNowNs() - Start) div Int64(1000000);
  if Ok then
    _AtomicAddInt32(@TFails, 1);
  if Elapsed < 15 then
    _AtomicAddInt32(@TFails, 1);

  { A timed put on a full queue returns False after its budget; the
    non-waiting forms answer at once. }
  if not TQ.TryPut(1) then
    _AtomicAddInt32(@TFails, 1);
  if not TQ.TryPut(2) then
    _AtomicAddInt32(@TFails, 1);
  Start := MonotonicNowNs();
  Ok := TQ.PutWithin(3, 20);
  Elapsed := (MonotonicNowNs() - Start) div Int64(1000000);
  if Ok then
    _AtomicAddInt32(@TFails, 1);
  if Elapsed < 15 then
    _AtomicAddInt32(@TFails, 1);
  if TQ.TryPut(3) then
    _AtomicAddInt32(@TFails, 1);
  if not TQ.TryTake(Item) then
    _AtomicAddInt32(@TFails, 1)
  else if Item <> 1 then
    _AtomicAddInt32(@TFails, 1);
  if not TQ.TryTake(Item) then
    _AtomicAddInt32(@TFails, 1)
  else if Item <> 2 then
    _AtomicAddInt32(@TFails, 1);
  if TQ.TryTake(Item) then
    _AtomicAddInt32(@TFails, 1);

  { A fibre parks in a timed take and a second fibre supplies the item. }
  SpawnFiber(@TmTaker, nil);
  SpawnFiber(@TmPutter, nil);
  RunSchedulerMC(2);

  { A closed and drained queue answers at once rather than waiting out the
    budget. }
  TQ.Close();
  Start := MonotonicNowNs();
  Ok := TQ.TakeWithin(5000, Item);
  Elapsed := (MonotonicNowNs() - Start) div Int64(1000000);
  if Ok then
    _AtomicAddInt32(@TFails, 1);
  if Elapsed >= 2500 then
    _AtomicAddInt32(@TFails, 1);
end;

procedure TLFBlockingQueueTests.TestTimedWaits_BudgetsAndWakeups_BothQueues;
begin
  TmRun(qkLockBased);
  AssertEquals('the timed take received the value put later (lock-based)',
    1, TTimedOk);
  AssertEquals('no expectation failed (lock-based)', 0, TFails);
  TQ := nil;
  TmRun(qkLockFree);
  AssertEquals('the timed take received the value put later (lock-free)',
    1, TTimedOk);
  AssertEquals('no expectation failed (lock-free)', 0, TFails);
  TQ := nil;
end;

{ --- Close wakes waiters and drains ----------------------------------------- }

var
  CQA: IBlockingQueue<Int>;  { empty: takers wait on it }
  CQB: IBlockingQueue<Int>;  { full: a putter waits on it }
  CCloseTakeFalse: Int32;
  CCloseWoken: Int32;
  CCloseRaised: Int32;
  CWQ: IBlockingQueue<Int>;

{ Woken by Close: TakeWithin returns False, and does so well inside the
  budget, so the close (not the timeout) woke it. }
procedure CwTaker(AArg: Pointer);
var
  V: Int;
  Start: Int64;
  Ok: Boolean;
begin
  Start := MonotonicNowNs();
  Ok := CQA.TakeWithin(WAIT_MS, V);
  if not Ok then
  begin
    _AtomicAddInt32(@CCloseTakeFalse, 1);
    if MonotonicNowNs() - Start < Int64(5000) * Int64(1000000) then
      _AtomicAddInt32(@CCloseWoken, 1);
  end;
end;

{ Woken by Close: PutWithin raises EQueueClosed (a timeout would return False). }
procedure CwPutter(AArg: Pointer);
begin
  try
    if CQB.PutWithin(8, WAIT_MS) then
      _AtomicAddInt32(@CFails, 1);
  except
    on E: EQueueClosed do
      _AtomicAddInt32(@CCloseRaised, 1);
  end;
end;

procedure CwCloser(AArg: Pointer);
begin
  FiberSleep(20);
  CQA.Close();
  CQB.Close();
end;

procedure CwRun(AKind: TQueueKind);
var
  V: Int;
  Raised: Boolean;
begin
  { Drain: accepted items come out after Close; then Put and Take raise. }
  CWQ := MakeQueue(AKind, 4);
  CWQ.Put(1);
  CWQ.Put(2);
  CWQ.Close();
  if not CWQ.Closed then
    _AtomicAddInt32(@CFails, 1);
  Raised := False;
  try
    CWQ.Put(3);
  except
    on E: EQueueClosed do
      Raised := True;
  end;
  if not Raised then
    _AtomicAddInt32(@CFails, 1);
  V := CWQ.Take();
  if V <> 1 then
    _AtomicAddInt32(@CFails, 1);
  V := CWQ.Take();
  if V <> 2 then
    _AtomicAddInt32(@CFails, 1);
  Raised := False;
  try
    V := CWQ.Take();
  except
    on E: EQueueClosed do
      Raised := True;
  end;
  if not Raised then
    _AtomicAddInt32(@CFails, 1);
  CWQ := nil;

  { Wake: takers on an empty queue and a putter on a full queue are all
    released by one Close.  Capacity 2 on both sides (unit header). }
  CQA := MakeQueue(AKind, 2);
  CQB := MakeQueue(AKind, 2);
  CQB.Put(7);
  CQB.Put(8);
  CCloseTakeFalse := 0;
  CCloseWoken := 0;
  CCloseRaised := 0;
  CFails := 0;
  SpawnFiber(@CwTaker, nil);
  SpawnFiber(@CwTaker, nil);
  SpawnFiber(@CwPutter, nil);
  SpawnFiber(@CwCloser, nil);
  RunSchedulerMC(4);
end;

procedure TLFBlockingQueueTests.TestClose_WakesWaitersAndDrains_BothQueues;
begin
  CwRun(qkLockBased);
  AssertEquals('Close woke both takers with False (lock-based)',
    2, CCloseTakeFalse);
  AssertEquals('the wakeups came from Close, not the budget (lock-based)',
    2, CCloseWoken);
  AssertEquals('Close woke the putter with EQueueClosed (lock-based)',
    1, CCloseRaised);
  AssertEquals('no expectation failed (lock-based)', 0, CFails);
  CQA := nil;
  CQB := nil;
  CwRun(qkLockFree);
  AssertEquals('Close woke both takers with False (lock-free)',
    2, CCloseTakeFalse);
  AssertEquals('the wakeups came from Close, not the budget (lock-free)',
    2, CCloseWoken);
  AssertEquals('Close woke the putter with EQueueClosed (lock-free)',
    1, CCloseRaised);
  AssertEquals('no expectation failed (lock-free)', 0, CFails);
  CQA := nil;
  CQB := nil;
end;

{ --- cancelled waiters leave their queue ------------------------------------ }

{ Cancel tests: a driver acts only once the victim has reported ready (it is
  about to wait on a queue that is still empty or full) and, after the cancel,
  once it has reported done.  A victim that starts late therefore still meets
  the empty or full queue and must wait, so the cancel reaches a wait; the
  driver never races a victim that has not run yet. }

var
  GCvQ: IBlockingQueue<Int>;
  GCvVictim: TFiberTask;
  GCvCancelled: Int32;
  GCvTook: Int32;
  GCvTimedOut: Int32;
  GCvLiveGot: Int;
  GCvReady: Int32;
  GCvDone: Int32;

procedure CvVictim(AArg: Pointer);
var
  V: Int;
  Ok: Boolean;
begin
  _AtomicAddInt32(@GCvReady, 1);
  try
    Ok := GCvQ.TakeWithin(WAIT_MS, V);
    if Ok then
      _AtomicAddInt32(@GCvTook, 1)
    else
      _AtomicAddInt32(@GCvTimedOut, 1);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GCvCancelled, 1);
  end;
  _AtomicAddInt32(@GCvDone, 1);
end;

procedure CvLive(AArg: Pointer);
var
  V: Int;
begin
  if GCvQ.TakeWithin(WAIT_MS, V) then
    GCvLiveGot := V
  else
    _AtomicAddInt32(@CFails, 1);
end;

procedure CvDriver(AArg: Pointer);
begin
  LfbqAwaitFlag(@GCvReady);           { the victim is about to wait }
  FiberCancel(GCvVictim);             { it leaves the takers' queue }
  LfbqAwaitFlag(@GCvDone);            { its cancellation has run }
  if not GCvQ.PutWithin(7, WAIT_MS) then
    _AtomicAddInt32(@CFails, 1);
end;

procedure CvRun(AKind: TQueueKind);
begin
  GCvQ := MakeQueue(AKind, 2);
  GCvCancelled := 0;
  GCvTook := 0;
  GCvTimedOut := 0;
  GCvLiveGot := -1;
  GCvReady := 0;
  GCvDone := 0;
  CFails := 0;
  GCvVictim := SpawnFiber(@CvVictim, nil);
  SpawnFiber(@CvLive, nil);
  SpawnFiber(@CvDriver, nil);
  RunSchedulerMC(4);
end;

procedure TLFBlockingQueueTests.TestCancel_TakerLeavesQueue_BothQueues;
begin
  CvRun(qkLockBased);
  AssertEquals('the cancelled taker raised EFiberCancelled once (lock-based)',
    1, GCvCancelled);
  AssertEquals('the cancelled taker took nothing (lock-based)', 0, GCvTook);
  AssertEquals('the cancelled taker did not time out (lock-based)',
    0, GCvTimedOut);
  AssertEquals('the live taker received the later put (lock-based)',
    7, GCvLiveGot);
  AssertEquals('no expectation failed (lock-based)', 0, CFails);
  AssertEquals('queue empty at the end (lock-based)', 0, GCvQ.Count);
  GCvQ := nil;
  CvRun(qkLockFree);
  AssertEquals('the cancelled taker raised EFiberCancelled once (lock-free)',
    1, GCvCancelled);
  AssertEquals('the cancelled taker took nothing (lock-free)', 0, GCvTook);
  AssertEquals('the cancelled taker did not time out (lock-free)',
    0, GCvTimedOut);
  AssertEquals('the live taker received the later put (lock-free)',
    7, GCvLiveGot);
  AssertEquals('no expectation failed (lock-free)', 0, CFails);
  AssertEquals('queue empty at the end (lock-free)', 0, GCvQ.Count);
  GCvQ := nil;
end;

var
  GCpQ: IBlockingQueue<Int>;
  GCpVictim: TFiberTask;
  GCpCancelled: Int32;
  GCpPutDone: Int32;
  GCpReady: Int32;
  GCpDone: Int32;

{ Blocked on a full queue; the cancellation must remove it, so the value it
  was trying to add never lands.  Capacity 2 on both sides (unit header):
  two puts fill the queue and the victim blocks on the third. }
procedure CpVictim(AArg: Pointer);
begin
  _AtomicAddInt32(@GCpReady, 1);
  try
    if GCpQ.PutWithin(3, WAIT_MS) then
      _AtomicAddInt32(@GCpPutDone, 1);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GCpCancelled, 1);
  end;
  _AtomicAddInt32(@GCpDone, 1);
end;

procedure CpDriver(AArg: Pointer);
var
  V: Int;
begin
  LfbqAwaitFlag(@GCpReady);           { the victim is about to wait on a full queue }
  FiberCancel(GCpVictim);
  LfbqAwaitFlag(@GCpDone);            { its cancellation has run; the slots are still full }
  if not GCpQ.TakeWithin(WAIT_MS, V) then
    _AtomicAddInt32(@CFails, 1)
  else if V <> 1 then
    _AtomicAddInt32(@CFails, 1);
  { One slot is free and the cancelled putter must not claim it: a TryPut
    succeeds, and the takes return the earlier values, not the victim's. }
  if not GCpQ.TryPut(9) then
    _AtomicAddInt32(@CFails, 1);
  if not GCpQ.TakeWithin(WAIT_MS, V) then
    _AtomicAddInt32(@CFails, 1)
  else if V <> 2 then
    _AtomicAddInt32(@CFails, 1);
  if not GCpQ.TakeWithin(WAIT_MS, V) then
    _AtomicAddInt32(@CFails, 1)
  else if V <> 9 then
    _AtomicAddInt32(@CFails, 1);
end;

procedure CpRun(AKind: TQueueKind);
begin
  GCpQ := MakeQueue(AKind, 2);
  GCpQ.Put(1);
  GCpQ.Put(2);
  GCpCancelled := 0;
  GCpPutDone := 0;
  GCpReady := 0;
  GCpDone := 0;
  CFails := 0;
  GCpVictim := SpawnFiber(@CpVictim, nil);
  SpawnFiber(@CpDriver, nil);
  RunSchedulerMC(2);
end;

procedure TLFBlockingQueueTests.TestCancel_PutterLeavesQueue_BothQueues;
begin
  CpRun(qkLockBased);
  AssertEquals('the cancelled putter raised EFiberCancelled once (lock-based)',
    1, GCpCancelled);
  AssertEquals('the cancelled putter never put (lock-based)', 0, GCpPutDone);
  AssertEquals('no expectation failed (lock-based)', 0, CFails);
  AssertEquals('queue empty at the end (lock-based)', 0, GCpQ.Count);
  GCpQ := nil;
  CpRun(qkLockFree);
  AssertEquals('the cancelled putter raised EFiberCancelled once (lock-free)',
    1, GCpCancelled);
  AssertEquals('the cancelled putter never put (lock-free)', 0, GCpPutDone);
  AssertEquals('no expectation failed (lock-free)', 0, CFails);
  AssertEquals('queue empty at the end (lock-free)', 0, GCpQ.Count);
  GCpQ := nil;
end;

{ An OS-thread taker cancelled through its token leaves the queue the same way. }

var
  GOsQ: IBlockingQueue<Int>;
  GOsTok: TOsCancelToken;
  GOsCancelled: Int32;
  GOsNotCancelled: Int32;
  GOsReady: Int32;
  GOsDone: Int32;

procedure OsVictim(AArg: Pointer);
var
  V: Int;
begin
  SetOsCancelToken(GOsTok);
  _AtomicAddInt32(@GOsReady, 1);
  try
    { Only a cancellation is the expected outcome; a return is a failure. }
    if GOsQ.TakeWithin(WAIT_MS, V) then
      _AtomicAddInt32(@GOsNotCancelled, 1)
    else
      _AtomicAddInt32(@GOsNotCancelled, 1);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GOsCancelled, 1);
  end;
  _AtomicAddInt32(@GOsDone, 1);
  SetOsCancelToken(nil);
end;

{ The OS victim is cancelled through its token (the request latches, so it
  lands whether or not the victim is parked yet); then the driver waits for
  the victim to report done before the later put. }
procedure OsCanceller(AArg: Pointer);
begin
  LfbqAwaitFlag(@GOsReady);
  GOsTok.RequestCancel();
  LfbqAwaitFlag(@GOsDone);
  if not GOsQ.PutWithin(5, WAIT_MS) then
    _AtomicAddInt32(@CFails, 1);
end;

procedure OsRun(AKind: TQueueKind);
var
  T: Int64;
begin
  GOsQ := MakeQueue(AKind, 2);
  GOsTok := TOsCancelToken.Create();
  GOsCancelled := 0;
  GOsNotCancelled := 0;
  GOsReady := 0;
  GOsDone := 0;
  CFails := 0;
  T := 0;
  pthread_create(@T, nil, Pointer(@OsVictim), nil);
  SpawnFiber(@OsCanceller, nil);
  RunSchedulerMC(2);
  pthread_join(T, nil);
end;

procedure TLFBlockingQueueTests.TestCancel_OsTakerLeavesQueue_BothQueues;
var
  V: Int;
  Ok: Boolean;
begin
  OsRun(qkLockBased);
  AssertEquals('the OS taker raised EFiberCancelled once (lock-based)',
    1, GOsCancelled);
  AssertEquals('the cancelled OS taker returned nothing (lock-based)',
    0, GOsNotCancelled);
  AssertEquals('no expectation failed (lock-based)', 0, CFails);
  Ok := GOsQ.TakeWithin(WAIT_MS, V);
  AssertTrue('the later put is still in the queue (lock-based)', Ok);
  AssertEquals('the later put is the value taken (lock-based)', 5, V);
  GOsTok.Free();
  GOsQ := nil;
  OsRun(qkLockFree);
  AssertEquals('the OS taker raised EFiberCancelled once (lock-free)',
    1, GOsCancelled);
  AssertEquals('the cancelled OS taker returned nothing (lock-free)',
    0, GOsNotCancelled);
  AssertEquals('no expectation failed (lock-free)', 0, CFails);
  Ok := GOsQ.TakeWithin(WAIT_MS, V);
  AssertTrue('the later put is still in the queue (lock-free)', Ok);
  AssertEquals('the later put is the value taken (lock-free)', 5, V);
  GOsTok.Free();
  GOsQ := nil;
end;

{ --- ping-pong: FIFO order and the producer's writes ----------------------- }

const
  PP_N = 500;

var
  GPpQ: IBlockingQueue<Int>;
  GPpData: array[0..600] of Int;
  GPpFails: Int32;

{ Write the payload, then enqueue it: the consumer must see the payload. }
procedure PpProducer(AArg: Pointer);
var
  I: Int;
  Stop: Boolean;
begin
  I := 1;
  Stop := False;
  while (I <= PP_N) and (not Stop) do
  begin
    GPpData[I] := I * 3;
    if not GPpQ.PutWithin(I, WAIT_MS) then
    begin
      _AtomicAddInt32(@GPpFails, 1);
      Stop := True;
    end;
    I := I + 1;
  end;
end;

procedure PpConsumer(AArg: Pointer);
var
  I, V: Int;
  Stop: Boolean;
begin
  I := 1;
  Stop := False;
  while (I <= PP_N) and (not Stop) do
  begin
    if not GPpQ.TakeWithin(WAIT_MS, V) then
    begin
      _AtomicAddInt32(@GPpFails, 1);
      Stop := True;
    end
    else if (V <> I) or (GPpData[V] <> V * 3) then
    begin
      _AtomicAddInt32(@GPpFails, 1);
      Stop := True;
    end;
    I := I + 1;
  end;
end;

procedure TLFBlockingQueueTests.TestPingPong_InOrder_BothQueues;
begin
  { Capacity 2 on both sides (unit header); order and payload assertions. }
  GPpQ := MakeQueue(qkLockBased, 2);
  GPpFails := 0;
  SpawnFiber(@PpProducer, nil);
  SpawnFiber(@PpConsumer, nil);
  RunSchedulerMC(2);
  AssertEquals('every value passed in order with its payload (lock-based)',
    0, GPpFails);
  AssertEquals('queue empty at the end (lock-based)', 0, GPpQ.Count);
  GPpQ := nil;
  GPpQ := MakeQueue(qkLockFree, 2);
  GPpFails := 0;
  SpawnFiber(@PpProducer, nil);
  SpawnFiber(@PpConsumer, nil);
  RunSchedulerMC(2);
  AssertEquals('every value passed in order with its payload (lock-free)',
    0, GPpFails);
  AssertEquals('queue empty at the end (lock-free)', 0, GPpQ.Count);
  GPpQ := nil;
end;

{ --- managed payloads and bad capacities (lock-free side) ------------------- }

var
  SQ: TLockFreeBlockingQueue<string>;
  SFails: Int32;

{ Every string is a genuine heap allocation (built with IntToStr, not a
  literal), so a missing retain or an early release in the ring handoff
  surfaces as a wrong value or a crash here. }
procedure StrProducer(AArg: Pointer);
var
  I: Int;
begin
  for I := 0 to 999 do
    if not SQ.PutWithin('q-' + IntToStr(I), WAIT_MS) then
    begin
      _AtomicAddInt32(@SFails, 1);
      Exit;
    end;
end;

procedure StrConsumer(AArg: Pointer);
var
  I: Int;
  V: string;
begin
  for I := 0 to 999 do
  begin
    if not SQ.TakeWithin(WAIT_MS, V) then
    begin
      _AtomicAddInt32(@SFails, 1);
      Exit;
    end;
    if V <> 'q-' + IntToStr(I) then
    begin
      _AtomicAddInt32(@SFails, 1);
      Exit;
    end;
  end;
end;

procedure TLFBlockingQueueTests.TestString_RoundTrip;
begin
  SQ := TLockFreeBlockingQueue<string>.Create(4);
  SFails := 0;
  SpawnFiber(@StrProducer, nil);
  SpawnFiber(@StrConsumer, nil);
  RunSchedulerMC(2);
  AssertEquals('every string passed intact and ordered', 0, SFails);
  AssertEquals('queue empty at the end', 0, SQ.Count);
  SQ.Free();
end;

procedure TLFBlockingQueueTests.TestCreate_BadCapacityRaises;
var
  Q: TLockFreeBlockingQueue<Int>;
  Raised: Boolean;
begin
  Raised := False;
  try
    Q := TLockFreeBlockingQueue<Int>.Create(0);
  except
    on E: EConcurrencyError do
      Raised := True;
  end;
  AssertTrue('Create(0) raises EConcurrencyError', Raised);
  Raised := False;
  try
    Q := TLockFreeBlockingQueue<Int>.Create(-4);
  except
    on E: EConcurrencyError do
      Raised := True;
  end;
  AssertTrue('Create(-4) raises EConcurrencyError', Raised);
  Q := TLockFreeBlockingQueue<Int>.Create(2);
  AssertTrue('a fresh queue reports open', not Q.Closed);
  Q.Free();
end;

{ --- Close with many waiters on both sides (lock-free) ---------------------- }

{ Two queues, one batch.  CMA starts empty with three takers parked on it;
  CMB starts full (both slots) with two putters parked on it; one closer
  fibre then closes both.  Close releases all five at once.  The outcomes
  are the same whether Close lands before or during a park: the closed flag
  is checked on every loop pass, so a waiter that never parked reports the
  closed outcome without waiting out its budget. }

var
  CMA: TLockFreeBlockingQueue<Int>;  { empty: takers wait on it }
  CMB: TLockFreeBlockingQueue<Int>;  { full: putters wait on it }
  CMTakerFalse: Int32;
  CMTakerWoken: Int32;
  CMPutRaised: Int32;
  CMFails: Int32;

procedure CmTaker(AArg: Pointer);
var
  V: Int;
  Start: Int64;
  Ok: Boolean;
begin
  Start := MonotonicNowNs();
  Ok := CMA.TakeWithin(WAIT_MS, V);
  if not Ok then
  begin
    _AtomicAddInt32(@CMTakerFalse, 1);
    if MonotonicNowNs() - Start < Int64(5000) * Int64(1000000) then
      _AtomicAddInt32(@CMTakerWoken, 1);
  end
  else
    _AtomicAddInt32(@CMFails, 1);
end;

procedure CmPutter(AArg: Pointer);
begin
  try
    if CMB.PutWithin(99, WAIT_MS) then
      _AtomicAddInt32(@CMFails, 1);
  except
    on E: EQueueClosed do
      _AtomicAddInt32(@CMPutRaised, 1);
  end;
end;

procedure CmCloser(AArg: Pointer);
begin
  FiberSleep(30);
  CMA.Close();
  CMB.Close();
end;

procedure TLFBlockingQueueTests.TestCloseWhileWaiting_ManyWaiters;
begin
  CMA := TLockFreeBlockingQueue<Int>.Create(2);
  CMB := TLockFreeBlockingQueue<Int>.Create(2);
  CMB.Put(1);
  CMB.Put(2);
  CMTakerFalse := 0;
  CMTakerWoken := 0;
  CMPutRaised := 0;
  CMFails := 0;
  SpawnFiber(@CmTaker, nil);
  SpawnFiber(@CmTaker, nil);
  SpawnFiber(@CmTaker, nil);
  SpawnFiber(@CmPutter, nil);
  SpawnFiber(@CmPutter, nil);
  SpawnFiber(@CmCloser, nil);
  RunSchedulerMC(6);
  AssertEquals('Close woke all three takers with False', 3, CMTakerFalse);
  AssertEquals('the taker wakeups came from Close, not the budget',
    3, CMTakerWoken);
  AssertEquals('Close woke both putters with EQueueClosed', 2, CMPutRaised);
  AssertEquals('no expectation failed', 0, CMFails);
  AssertEquals('taker queue empty at the end', 0, CMA.Count);
  AssertEquals('putter queue still holds its items', 2, CMB.Count);
  CMA.Free();
  CMB.Free();
end;

{ --- parked timed waits expire (lock-free) ---------------------------------- }

var
  TEQ: TLockFreeBlockingQueue<Int>;
  TEFails: Int32;

procedure TeTaker(AArg: Pointer);
var
  V: Int;
  Start: Int64;
  Elapsed: Int64;
begin
  { Parks on an empty queue with a 60 ms budget: must expire, not hang. }
  Start := MonotonicNowNs();
  if TEQ.TakeWithin(60, V) then
    _AtomicAddInt32(@TEFails, 1)
  else
  begin
    Elapsed := (MonotonicNowNs() - Start) div Int64(1000000);
    if Elapsed < 50 then
      _AtomicAddInt32(@TEFails, 1);
  end;
end;

procedure TePutter(AArg: Pointer);
var
  Start: Int64;
  Elapsed: Int64;
begin
  { Parks on a full queue with a 60 ms budget: must expire, not hang. }
  Start := MonotonicNowNs();
  if TEQ.PutWithin(77, 60) then
    _AtomicAddInt32(@TEFails, 1)
  else
  begin
    Elapsed := (MonotonicNowNs() - Start) div Int64(1000000);
    if Elapsed < 50 then
      _AtomicAddInt32(@TEFails, 1);
  end;
end;

procedure TLFBlockingQueueTests.TestTimedExpiry_ParkedWaits;
begin
  { Taker side: the queue starts empty, so the taker parks and expires. }
  TEQ := TLockFreeBlockingQueue<Int>.Create(2);
  TEFails := 0;
  SpawnFiber(@TeTaker, nil);
  RunSchedulerMC(1);
  AssertEquals('the parked taker expired without taking', 0, TEFails);
  AssertEquals('queue still empty', 0, TEQ.Count);
  { Putter side: fill both slots, so the putter parks and expires. }
  TEQ.Put(1);
  TEQ.Put(2);
  SpawnFiber(@TePutter, nil);
  RunSchedulerMC(1);
  AssertEquals('the parked putter expired without putting', 0, TEFails);
  AssertEquals('queue still full', 2, TEQ.Count);
  TEQ.Free();
end;

{ --- an OS-thread putter cancelled through its token (lock-free) ------------ }

var
  OPQ: TLockFreeBlockingQueue<Int>;
  OPTok: TOsCancelToken;
  OPCancelled: Int32;
  OPNotCancelled: Int32;
  OPReady: Int32;
  OPDone: Int32;
  OPFails: Int32;

procedure OpVictim(AArg: Pointer);
begin
  SetOsCancelToken(OPTok);
  _AtomicAddInt32(@OPReady, 1);
  try
    { Only a cancellation is the expected outcome; a return is a failure. }
    if OPQ.PutWithin(99, WAIT_MS) then
      _AtomicAddInt32(@OPNotCancelled, 1)
    else
      _AtomicAddInt32(@OPNotCancelled, 1);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@OPCancelled, 1);
  end;
  _AtomicAddInt32(@OPDone, 1);
  SetOsCancelToken(nil);
end;

procedure OpCanceller(AArg: Pointer);
var
  V: Int;
begin
  LfbqAwaitFlag(@OPReady);
  OPTok.RequestCancel();
  LfbqAwaitFlag(@OPDone);
  { Both slots are still full and the victim's value never landed. }
  if not OPQ.TakeWithin(WAIT_MS, V) then
    _AtomicAddInt32(@OPFails, 1)
  else if V <> 1 then
    _AtomicAddInt32(@OPFails, 1);
  if not OPQ.TakeWithin(WAIT_MS, V) then
    _AtomicAddInt32(@OPFails, 1)
  else if V <> 2 then
    _AtomicAddInt32(@OPFails, 1);
end;

procedure TLFBlockingQueueTests.TestCancel_OsPutterLeavesQueue;
var
  T: Int64;
begin
  OPQ := TLockFreeBlockingQueue<Int>.Create(2);
  OPQ.Put(1);
  OPQ.Put(2);
  OPTok := TOsCancelToken.Create();
  OPCancelled := 0;
  OPNotCancelled := 0;
  OPReady := 0;
  OPDone := 0;
  OPFails := 0;
  T := 0;
  pthread_create(@T, nil, Pointer(@OpVictim), nil);
  SpawnFiber(@OpCanceller, nil);
  RunSchedulerMC(2);
  pthread_join(T, nil);
  AssertEquals('the OS putter raised EFiberCancelled once', 1, OPCancelled);
  AssertEquals('the cancelled OS putter returned nothing', 0, OPNotCancelled);
  AssertEquals('no expectation failed', 0, OPFails);
  AssertEquals('queue empty at the end', 0, OPQ.Count);
  OPTok.Free();
  OPQ.Free();
end;

{ --- 8 producers + 8 consumers, one fixed set, no loss (lock-free) --------- }

const
  E8_PROD = 8;
  E8_CONS = 8;
  E8_PER = 100;              { values P*E8_PER + I }
  E8_TOTAL = 800;

var
  E8Q: TLockFreeBlockingQueue<Int>;
  E8Fails: Int32;
  E8Taken: Int32;
  E8ProdDone: Int32;
  E8Seen: array[0..799] of Int32;

procedure E8Producer(AArg: Pointer);
var
  I, P, Old: Int;
begin
  P := Int32(AArg);
  for I := 0 to E8_PER - 1 do
    if not E8Q.PutWithin(P * E8_PER + I, WAIT_MS) then
    begin
      _AtomicAddInt32(@E8Fails, 1);
      Exit;
    end;
  Old := _AtomicAddInt32(@E8ProdDone, 1);
  if Old = E8_PROD - 1 then
    E8Q.Close();
end;

procedure E8Consumer(AArg: Pointer);
var
  V: Int;
begin
  while E8Q.TakeWithin(WAIT_MS, V) do
  begin
    if (V < 0) or (V >= E8_TOTAL) then
    begin
      _AtomicAddInt32(@E8Fails, 1);
      Exit;
    end;
    _AtomicAddInt32(@E8Seen[V], 1);
    _AtomicAddInt32(@E8Taken, 1);
  end;
  if not E8Q.Closed then
    _AtomicAddInt32(@E8Fails, 1);
end;

procedure TLFBlockingQueueTests.TestEightProducersConsumers;
var
  I, Bad: Int;
  TP: array[0..3] of Int64;
  TC: array[0..3] of Int64;
begin
  E8Q := TLockFreeBlockingQueue<Int>.Create(8);
  E8Fails := 0;
  E8Taken := 0;
  E8ProdDone := 0;
  for I := 0 to E8_TOTAL - 1 do
    E8Seen[I] := 0;
  for I := 0 to 3 do
  begin
    TP[I] := 0;
    TC[I] := 0;
  end;
  { 4 producers + 4 consumers on pthreads, the same on fibres. }
  pthread_create(@TP[0], nil, Pointer(@E8Producer), Pointer(4));
  pthread_create(@TP[1], nil, Pointer(@E8Producer), Pointer(5));
  pthread_create(@TP[2], nil, Pointer(@E8Producer), Pointer(6));
  pthread_create(@TP[3], nil, Pointer(@E8Producer), Pointer(7));
  pthread_create(@TC[0], nil, Pointer(@E8Consumer), nil);
  pthread_create(@TC[1], nil, Pointer(@E8Consumer), nil);
  pthread_create(@TC[2], nil, Pointer(@E8Consumer), nil);
  pthread_create(@TC[3], nil, Pointer(@E8Consumer), nil);
  SpawnFiber(@E8Producer, Pointer(0));
  SpawnFiber(@E8Producer, Pointer(1));
  SpawnFiber(@E8Producer, Pointer(2));
  SpawnFiber(@E8Producer, Pointer(3));
  SpawnFiber(@E8Consumer, nil);
  SpawnFiber(@E8Consumer, nil);
  SpawnFiber(@E8Consumer, nil);
  SpawnFiber(@E8Consumer, nil);
  RunSchedulerMC(8);
  for I := 0 to 3 do
  begin
    pthread_join(TP[I], nil);
    pthread_join(TC[I], nil);
  end;
  AssertEquals('no worker expectation failed', 0, E8Fails);
  AssertEquals('every value put was taken', E8_TOTAL, E8Taken);
  Bad := 0;
  for I := 0 to E8_TOTAL - 1 do
    if E8Seen[I] <> 1 then
      Bad := Bad + 1;
  AssertEquals('every value taken exactly once', 0, Bad);
  AssertEquals('queue empty at the end', 0, E8Q.Count);
  E8Q.Free();
end;

{ --- Close drain: parked taker, late enqueue, Close, drain count ---------- }

{ The G6 conservation finding: ring empty; taker C misses on TryDequeue and
  takes its ticket; producer P enqueues item #N and bumps FPutSeq; Close
  sets FClosed and wakes all; every path that observes closed (or times
  out) must retry the ring before reporting drained, so C drains #N
  instead of exiting closed-and-drained while it strands.  Shape: a
  sustained non-parking burst (TryPut spin, never Put) keeps every taker
  churning contended through Poll, and Close lands immediately at the end
  of the burst while takers are mid-Poll and items are still in flight —
  the drained total must equal what was put, every round.  Unlike the
  parking-producer conservation runs, the burst never stalls, so takers
  cannot settle parked before Close. }

const
  GD_ROUNDS = 100;
  GD_TAKERS = 8;
  GD_PRODS = 4;
  GD_PER = 64;               { GD_PRODS * GD_PER = 256 items }
  GD_ITEMS = 256;

var
  GDQ: TLockFreeBlockingQueue<Int>;
  GDFails: Int32;
  GDDrained: Int32;
  GDProdDone: Int32;
  GDSeen: array[0..255] of Int32;

{ One share of the burst.  TryPut never parks, so all producers keep the
  ring hot and every taker churns contended through Poll instead of
  settling parked.  The last producer closes immediately at the end of
  the burst, while takers are mid-Poll and items are still in flight. }
procedure GdProducer(AArg: Pointer);
var
  I, P, Old, Spins: Int;
begin
  P := Int32(AArg);
  for I := 0 to GD_PER - 1 do
  begin
    Spins := 0;
    while not GDQ.TryPut(P * GD_PER + I) do
    begin
      Spins := Spins + 1;
      if Spins > 100000000 then
      begin
        _AtomicAddInt32(@GDFails, 1);
        Break;
      end;
    end;
  end;
  Old := _AtomicAddInt32(@GDProdDone, 1);
  if Old = GD_PRODS - 1 then
    GDQ.Close();
end;

procedure GdTaker(AArg: Pointer);
var
  V: Int;
begin
  while GDQ.TakeWithin(WAIT_MS, V) do
  begin
    if (V < 0) or (V >= GD_ITEMS) then
      _AtomicAddInt32(@GDFails, 1)
    else
      _AtomicAddInt32(@GDSeen[V], 1);
    _AtomicAddInt32(@GDDrained, 1);
  end;
  if not GDQ.Closed then
    _AtomicAddInt32(@GDFails, 1);
end;

procedure TLFBlockingQueueTests.TestCloseDrain_ParkedTakerLateEnqueue;
var
  R, I, Bad, Drained, Fails, Left: Int;
  T: array[0..7] of Int64;
  TP: array[0..3] of Int64;
begin
  for R := 0 to GD_ROUNDS - 1 do
  begin
    GDQ := TLockFreeBlockingQueue<Int>.Create(2);
    GDFails := 0;
    GDDrained := 0;
    GDProdDone := 0;
    for I := 0 to GD_ITEMS - 1 do
      GDSeen[I] := 0;
    for I := 0 to GD_TAKERS - 1 do
      T[I] := 0;
    for I := 0 to GD_PRODS - 1 do
      TP[I] := 0;
    for I := 0 to GD_TAKERS - 1 do
      pthread_create(@T[I], nil, Pointer(@GdTaker), nil);
    for I := 0 to GD_PRODS - 1 do
      pthread_create(@TP[I], nil, Pointer(@GdProducer), Pointer(I));
    for I := 0 to GD_PRODS - 1 do
      pthread_join(TP[I], nil);
    for I := 0 to GD_TAKERS - 1 do
      pthread_join(T[I], nil);
    Drained := GDDrained;
    Fails := GDFails;
    Left := GDQ.Count;
    GDQ.Free();
    GDQ := nil;
    AssertEquals('no worker expectation failed', 0, Fails);
    AssertEquals('every put item drained after Close', GD_ITEMS, Drained);
    AssertEquals('nothing stranded in the ring', 0, Left);
    Bad := 0;
    for I := 0 to GD_ITEMS - 1 do
      if GDSeen[I] <> 1 then
        Bad := Bad + 1;
    AssertEquals('every item drained exactly once', 0, Bad);
  end;
end;

initialization
  RegisterTest(TLFBlockingQueueTests);

end.
