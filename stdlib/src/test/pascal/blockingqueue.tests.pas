{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for IBlockingQueue<T> / TBlockingQueue<T> (async.collections, card C8).

  Producers and consumers run as fibres under RunSchedulerMC and as plain
  pthreads (OS-thread callers); the conservation check counts every value
  with an atomic per-value counter and asserts each is taken exactly once.

  BOUNDED WAITS.  Every wait in a worker is a timed call (PutWithin or
  TakeWithin with WAIT_MS), so a broken queue makes a worker record a failure
  and return instead of hanging the run or pthread_join.  The untimed Put and
  Take calls in the body are made where they cannot block: on a queue with room
  or an item, or on a closed queue.  Timing is asserted only as a lower
  bound (a timed wait waited its budget) or as a loose upper bound on a call
  that must return at once (2500 ms against a 5000 ms budget); a correct queue
  meets both regardless of load.

  NATIVE BACKEND ONLY.  Self-registers via the initialization section. }

unit BlockingQueue.Tests;

interface

uses
  blaise.testing, SysUtils, async.errors, async.fibers, async.collections,
  async.wait;

type
  TBlockingQueueTests = class(TTestCase)
  published
    procedure TestConservation_FibresAndOsThreads;
    procedure TestBoundedPut_BlocksUntilRoom;
    procedure TestTimedWaits_BudgetsAndWakeups;
    procedure TestClose_WakesWaitersAndDrains;
    procedure TestCancel_TakerLeavesQueue;
    procedure TestCancel_PutterLeavesQueue;
    procedure TestCancel_OsTakerLeavesQueue;
    procedure TestPingPong_CapacityOneInOrder;
  end;

implementation

uses
  runtime.atomic, runtime.thread;

const
  WAIT_MS = 10000;           { the bound on every wait in these tests }
  CONS_PRODUCERS = 4;        { 2 fibres + 2 pthreads }
  CONS_PER = 200;            { values P*CONS_PER + I }
  CONS_TOTAL = 800;
  PP_N = 500;

var
  GQ: TBlockingQueue<Int>;
  GFails: Int32;             { failed expectations raised inside workers }
  GTaken: Int32;
  GProdDone: Int32;
  GSeen: array[0..799] of Int32;

{ --- conservation: fibres and pthreads, many producers and consumers ------ }

{ Producer P puts its CONS_PER values.  The producer that finishes last (old
  counter value CONS_PRODUCERS - 1) closes the queue, so consumers drain. }
procedure ConsProducer(AArg: Pointer);
var
  I, P, Old: Int;
begin
  P := Int32(AArg);
  for I := 0 to CONS_PER - 1 do
    if not GQ.PutWithin(P * CONS_PER + I, WAIT_MS) then
      _AtomicAddInt32(@GFails, 1);
  Old := _AtomicAddInt32(@GProdDone, 1);
  if Old = CONS_PRODUCERS - 1 then
    GQ.Close();
end;

{ Take until the queue reports closed and drained.  A timed-out take (the
  queue was not closed) is a failure, and ends the worker. }
procedure ConsConsumer(AArg: Pointer);
var
  V: Int;
begin
  while GQ.TakeWithin(WAIT_MS, V) do
  begin
    if (V < 0) or (V >= CONS_TOTAL) then
      _AtomicAddInt32(@GFails, 1)
    else
      _AtomicAddInt32(@GSeen[V], 1);
    _AtomicAddInt32(@GTaken, 1);
  end;
  if not GQ.Closed then
    _AtomicAddInt32(@GFails, 1);
end;

procedure TBlockingQueueTests.TestConservation_FibresAndOsThreads;
var
  I, Bad: Int;
  TP: array[0..1] of Int64;
  TC: Int64;
begin
  GQ := TBlockingQueue<Int>.Create(4);
  GFails := 0;
  GTaken := 0;
  GProdDone := 0;
  for I := 0 to CONS_TOTAL - 1 do
    GSeen[I] := 0;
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
  AssertEquals('no worker expectation failed', 0, GFails);
  AssertEquals('every value put was taken', CONS_TOTAL, GTaken);
  Bad := 0;
  for I := 0 to CONS_TOTAL - 1 do
    if GSeen[I] <> 1 then
      Bad := Bad + 1;
  AssertEquals('every value taken exactly once', 0, Bad);
  AssertEquals('queue empty at the end', 0, GQ.Count);
  GQ.Free();
end;

{ --- bounded Put blocks and wakes when room appears ------------------------ }

{ Fill the single slot, then try to add a second value.  GProdDone is set only
  when that second PutWithin returns True. }
procedure BpProducer(AArg: Pointer);
begin
  if not GQ.PutWithin(1, WAIT_MS) then
  begin
    _AtomicAddInt32(@GFails, 1);
    Exit;
  end;
  if GQ.PutWithin(2, WAIT_MS) then
    _AtomicAddInt32(@GProdDone, 1)
  else
    _AtomicAddInt32(@GFails, 1);
end;

procedure BpDriver(AArg: Pointer);
var
  V: Int;
begin
  FiberSleep(30);
  { The second Put has no room until a take, so it cannot have returned yet.
    This holds whatever the scheduling, so the check never flakes. }
  if _AtomicAddInt32(@GProdDone, 0) <> 0 then
    _AtomicAddInt32(@GFails, 1);
  if not GQ.TakeWithin(WAIT_MS, V) then
    _AtomicAddInt32(@GFails, 1)
  else if V <> 1 then
    _AtomicAddInt32(@GFails, 1);
  if not GQ.TakeWithin(WAIT_MS, V) then
    _AtomicAddInt32(@GFails, 1)
  else if V <> 2 then
    _AtomicAddInt32(@GFails, 1);
end;

procedure TBlockingQueueTests.TestBoundedPut_BlocksUntilRoom;
begin
  GQ := TBlockingQueue<Int>.Create(1);
  GFails := 0;
  GProdDone := 0;
  SpawnFiber(@BpProducer, nil);
  SpawnFiber(@BpDriver, nil);
  RunSchedulerMC(2);
  AssertEquals('the blocked Put returned once room appeared', 1, GProdDone);
  AssertEquals('no expectation failed', 0, GFails);
  AssertEquals('queue empty at the end', 0, GQ.Count);
  GQ.Free();
end;

{ --- timed waits ------------------------------------------------------------ }

var
  GTimedOk: Int32;

procedure TmTaker(AArg: Pointer);
var
  V: Int;
begin
  if GQ.TakeWithin(WAIT_MS, V) and (V = 9) then
    _AtomicAddInt32(@GTimedOk, 1)
  else
    _AtomicAddInt32(@GFails, 1);
end;

procedure TmPutter(AArg: Pointer);
begin
  FiberSleep(20);
  if not GQ.PutWithin(9, WAIT_MS) then
    _AtomicAddInt32(@GFails, 1);
end;

procedure TBlockingQueueTests.TestTimedWaits_BudgetsAndWakeups;
var
  Elapsed: Int64;
  Start: Int64;
  Ok: Boolean;
  Item: Int;
begin
  GQ := TBlockingQueue<Int>.Create(1);
  GFails := 0;
  GTimedOk := 0;

  { A timed take on an empty queue returns False after its budget. }
  Start := MonotonicNowNs();
  Ok := GQ.TakeWithin(20, Item);
  Elapsed := (MonotonicNowNs() - Start) div Int64(1000000);
  AssertFalse('TakeWithin on an empty queue times out', Ok);
  AssertTrue('TakeWithin waited for its budget', Elapsed >= 15);

  { A timed put on a full queue returns False after its budget; the non-waiting
    forms answer at once. }
  AssertTrue('TryPut into a free slot', GQ.TryPut(1));
  Start := MonotonicNowNs();
  Ok := GQ.PutWithin(2, 20);
  Elapsed := (MonotonicNowNs() - Start) div Int64(1000000);
  AssertFalse('PutWithin on a full queue times out', Ok);
  AssertTrue('PutWithin waited for its budget', Elapsed >= 15);
  Ok := GQ.TryPut(2);
  AssertFalse('TryPut on a full queue is False', Ok);
  Ok := GQ.TryTake(Item);
  AssertTrue('TryTake takes the item', Ok);
  AssertEquals('TryTake got the first item', 1, Item);
  Ok := GQ.TryTake(Item);
  AssertFalse('TryTake on an empty queue is False', Ok);

  { A fibre parks in a timed take and a second fibre supplies the item. }
  SpawnFiber(@TmTaker, nil);
  SpawnFiber(@TmPutter, nil);
  RunSchedulerMC(2);
  AssertEquals('the timed take received the value put later', 1, GTimedOk);
  AssertEquals('no expectation failed', 0, GFails);

  { A closed and drained queue answers at once rather than waiting out the
    budget. }
  GQ.Close();
  Start := MonotonicNowNs();
  Ok := GQ.TakeWithin(5000, Item);
  Elapsed := (MonotonicNowNs() - Start) div Int64(1000000);
  AssertFalse('TakeWithin on a closed, drained queue is False', Ok);
  AssertTrue('a closed, drained queue does not wait out the budget', Elapsed < 2500);
  GQ.Free();
end;

{ --- Close wakes waiters and drains ----------------------------------------- }

var
  GQA: TBlockingQueue<Int>;  { empty: takers wait on it }
  GQB: TBlockingQueue<Int>;  { full: a putter waits on it }
  GCloseTakeFalse: Int32;
  GCloseWoken: Int32;
  GCloseRaised: Int32;

{ Woken by Close: TakeWithin returns False, and does so well inside the
  budget, so the close (not the timeout) woke it. }
procedure CwTaker(AArg: Pointer);
var
  V: Int;
  Start: Int64;
  Ok: Boolean;
begin
  Start := MonotonicNowNs();
  Ok := GQA.TakeWithin(WAIT_MS, V);
  if not Ok then
  begin
    _AtomicAddInt32(@GCloseTakeFalse, 1);
    if MonotonicNowNs() - Start < Int64(5000) * Int64(1000000) then
      _AtomicAddInt32(@GCloseWoken, 1);
  end;
end;

{ Woken by Close: PutWithin raises EQueueClosed (a timeout would return False). }
procedure CwPutter(AArg: Pointer);
begin
  try
    if GQB.PutWithin(8, WAIT_MS) then
      _AtomicAddInt32(@GFails, 1);
  except
    on E: EQueueClosed do
      _AtomicAddInt32(@GCloseRaised, 1);
  end;
end;

procedure CwCloser(AArg: Pointer);
begin
  FiberSleep(20);
  GQA.Close();
  GQB.Close();
end;

procedure TBlockingQueueTests.TestClose_WakesWaitersAndDrains;
var
  GQC: TBlockingQueue<Int>;
  V: Int;
  Raised: Boolean;
begin
  { Drain: accepted items come out after Close; then Take and Put raise. }
  GQC := TBlockingQueue<Int>.Create(4);
  GQC.Put(1);
  GQC.Put(2);
  GQC.Close();
  AssertTrue('the queue reports closed', GQC.Closed);
  Raised := False;
  try
    GQC.Put(3);
  except
    on E: EQueueClosed do
      Raised := True;
  end;
  AssertTrue('Put after Close raises EQueueClosed', Raised);
  V := GQC.Take();
  AssertEquals('first drained item', 1, V);
  V := GQC.Take();
  AssertEquals('second drained item', 2, V);
  Raised := False;
  try
    V := GQC.Take();
  except
    on E: EQueueClosed do
      Raised := True;
  end;
  AssertTrue('Take on a closed, drained queue raises EQueueClosed', Raised);
  GQC.Free();

  { Wake: takers on an empty queue and a putter on a full queue are all
    released by one Close. }
  GQA := TBlockingQueue<Int>.Create(2);
  GQB := TBlockingQueue<Int>.Create(1);
  GQB.Put(7);
  GCloseTakeFalse := 0;
  GCloseWoken := 0;
  GCloseRaised := 0;
  GFails := 0;
  SpawnFiber(@CwTaker, nil);
  SpawnFiber(@CwTaker, nil);
  SpawnFiber(@CwPutter, nil);
  SpawnFiber(@CwCloser, nil);
  RunSchedulerMC(4);
  AssertEquals('Close woke both takers with False', 2, GCloseTakeFalse);
  AssertEquals('the wakeups came from Close, not the budget', 2, GCloseWoken);
  AssertEquals('Close woke the putter with EQueueClosed', 1, GCloseRaised);
  AssertEquals('no expectation failed', 0, GFails);
  GQA.Free();
  GQB.Free();
end;

{ --- cancelled waiters leave their queue ------------------------------------ }

{ Cancel tests: a driver acts only once the victim has reported ready (it is
  about to wait on a queue that is still empty or full) and, after the cancel,
  once it has reported done.  A victim that starts late therefore still meets
  the empty or full queue and must wait, so the cancel reaches a wait; the
  driver never races a victim that has not run yet.  Every wait in the driver
  is bounded by AwaitFlag. }

{ Fibre wait, bounded: return once the counter at AFlag is nonzero; a bound
  reached is a failure. }
procedure AwaitFlag(AFlag: Pointer);
var
  N: Int;
begin
  N := 0;
  while (_AtomicAddInt32(AFlag, 0) = 0) and (N < 10000) do
  begin
    FiberSleep(1);
    N := N + 1;
  end;
  if _AtomicAddInt32(AFlag, 0) = 0 then
    _AtomicAddInt32(@GFails, 1);
end;

var
  GCvQ: TBlockingQueue<Int>;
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
    _AtomicAddInt32(@GFails, 1);
end;

procedure CvDriver(AArg: Pointer);
begin
  AwaitFlag(@GCvReady);           { the victim is about to wait }
  FiberCancel(GCvVictim);         { it leaves the takers' queue }
  AwaitFlag(@GCvDone);            { its cancellation has run }
  if not GCvQ.PutWithin(7, WAIT_MS) then
    _AtomicAddInt32(@GFails, 1);
end;

procedure TBlockingQueueTests.TestCancel_TakerLeavesQueue;
begin
  GCvQ := TBlockingQueue<Int>.Create(2);
  GCvCancelled := 0;
  GCvTook := 0;
  GCvTimedOut := 0;
  GCvLiveGot := -1;
  GCvReady := 0;
  GCvDone := 0;
  GFails := 0;
  GCvVictim := SpawnFiber(@CvVictim, nil);
  SpawnFiber(@CvLive, nil);
  SpawnFiber(@CvDriver, nil);
  RunSchedulerMC(4);
  AssertEquals('the cancelled taker raised EFiberCancelled once', 1, GCvCancelled);
  AssertEquals('the cancelled taker took nothing', 0, GCvTook);
  AssertEquals('the cancelled taker did not time out', 0, GCvTimedOut);
  AssertEquals('the live taker received the later put', 7, GCvLiveGot);
  AssertEquals('no expectation failed', 0, GFails);
  AssertEquals('queue empty at the end', 0, GCvQ.Count);
  GCvQ.Free();
end;

var
  GCpQ: TBlockingQueue<Int>;
  GCpVictim: TFiberTask;
  GCpCancelled: Int32;
  GCpPutDone: Int32;
  GCpReady: Int32;
  GCpDone: Int32;

{ Blocked on a full queue; the cancellation must remove it, so the value it
  was trying to add never lands. }
procedure CpVictim(AArg: Pointer);
begin
  _AtomicAddInt32(@GCpReady, 1);
  try
    if GCpQ.PutWithin(2, WAIT_MS) then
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
  AwaitFlag(@GCpReady);           { the victim is about to wait on a full queue }
  FiberCancel(GCpVictim);
  AwaitFlag(@GCpDone);            { its cancellation has run; the slot is still full }
  if not GCpQ.TakeWithin(WAIT_MS, V) then
    _AtomicAddInt32(@GFails, 1)
  else if V <> 1 then
    _AtomicAddInt32(@GFails, 1);
  { The slot is free and the cancelled putter must not claim it: a TryPut
    succeeds, and the next take returns the value put, not the victim's. }
  if not GCpQ.TryPut(3) then
    _AtomicAddInt32(@GFails, 1);
  if not GCpQ.TakeWithin(WAIT_MS, V) then
    _AtomicAddInt32(@GFails, 1)
  else if V <> 3 then
    _AtomicAddInt32(@GFails, 1);
end;

procedure TBlockingQueueTests.TestCancel_PutterLeavesQueue;
begin
  GCpQ := TBlockingQueue<Int>.Create(1);
  GCpQ.Put(1);
  GCpCancelled := 0;
  GCpPutDone := 0;
  GCpReady := 0;
  GCpDone := 0;
  GFails := 0;
  GCpVictim := SpawnFiber(@CpVictim, nil);
  SpawnFiber(@CpDriver, nil);
  RunSchedulerMC(2);
  AssertEquals('the cancelled putter raised EFiberCancelled once', 1, GCpCancelled);
  AssertEquals('the cancelled putter never put', 0, GCpPutDone);
  AssertEquals('no expectation failed', 0, GFails);
  AssertEquals('queue empty at the end', 0, GCpQ.Count);
  GCpQ.Free();
end;

{ An OS-thread taker cancelled through its token leaves the queue the same way. }

var
  GOsQ: TBlockingQueue<Int>;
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
  AwaitFlag(@GOsReady);
  GOsTok.RequestCancel();
  AwaitFlag(@GOsDone);
  if not GOsQ.PutWithin(5, WAIT_MS) then
    _AtomicAddInt32(@GFails, 1);
end;

procedure TBlockingQueueTests.TestCancel_OsTakerLeavesQueue;
var
  T: Int64;
  V: Int;
  Ok: Boolean;
begin
  GOsQ := TBlockingQueue<Int>.Create(1);
  GOsTok := TOsCancelToken.Create();
  GOsCancelled := 0;
  GOsNotCancelled := 0;
  GOsReady := 0;
  GOsDone := 0;
  GFails := 0;
  T := 0;
  pthread_create(@T, nil, Pointer(@OsVictim), nil);
  SpawnFiber(@OsCanceller, nil);
  RunSchedulerMC(2);
  pthread_join(T, nil);
  AssertEquals('the OS taker raised EFiberCancelled once', 1, GOsCancelled);
  AssertEquals('the cancelled OS taker returned nothing', 0, GOsNotCancelled);
  AssertEquals('no expectation failed', 0, GFails);
  Ok := GOsQ.TakeWithin(WAIT_MS, V);
  AssertTrue('the later put is still in the queue', Ok);
  AssertEquals('the later put is the value taken', 5, V);
  GOsTok.Free();
  GOsQ.Free();
end;

{ --- capacity one: ping-pong, FIFO order and the producer's writes ---------- }

var
  GPpQ: TBlockingQueue<Int>;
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

procedure TBlockingQueueTests.TestPingPong_CapacityOneInOrder;
begin
  GPpQ := TBlockingQueue<Int>.Create(1);
  GPpFails := 0;
  SpawnFiber(@PpProducer, nil);
  SpawnFiber(@PpConsumer, nil);
  RunSchedulerMC(2);
  AssertEquals('every value passed in order with its payload', 0, GPpFails);
  AssertEquals('queue empty at the end', 0, GPpQ.Count);
  GPpQ.Free();
end;

initialization
  RegisterTest(TBlockingQueueTests);

end.
