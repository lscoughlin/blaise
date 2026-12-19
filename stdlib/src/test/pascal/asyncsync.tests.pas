{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for the fiber-aware synchronisation primitives (async.sync,
  docs/async-networking-design.adoc, [#scheduler]): TFiberMutex, TFiberEvent,
  TFiberWaitGroup and TChannel<T>.  Each test drives real fibers under the
  multicore scheduler and asserts on atomic counters / channel ordering.

  Card B6 adds the OS-thread caller cases: a plain pthread (not a scheduled
  fibre) waits on an event, joins a wait group, or sends and receives on a
  channel, with a fibre on the other side; a cancelled waiter leaves its queue
  and the object stays usable; Close wakes OS-thread and fibre waiters alike.
  OS-thread callers are checked by their final counts, never by timing.

  NATIVE BACKEND ONLY.  Self-registers via the initialization section. }

unit AsyncSync.Tests;

interface

uses
  blaise.testing, SysUtils, async.fibers, async.sync, async.wait;

type
  TFiberSyncTests = class(TTestCase)
  published
    procedure TestMutex_MutualExclusionUnderContention;
    procedure TestEvent_SignalWakesAllWaiters;
    procedure TestEvent_AutoResetWakesOne;
    procedure TestWaitGroup_JoinsAllWorkers;
    procedure TestChannel_SendRecvOrdering;
    procedure TestChannel_BoundedBackpressure;
    procedure TestChannel_CloseWakesReceivers;
    procedure TestEvent_OsThreadWaitsForFibreSignal;
    procedure TestEvent_FibreWaitsForOsThreadSignal;
    procedure TestWaitGroup_OsThreadJoinsFibres;
    procedure TestChannel_OsReceiverFibreSender;
    procedure TestChannel_FibreReceiverOsSender;
    procedure TestEvent_CancelledAutoWaiterLeavesQueue;
    procedure TestEvent_CancelledOsWaiterLeavesQueue;
    procedure TestWaitGroup_CancelledWaiterLeavesQueue;
    procedure TestChannel_CancelledReceiverLeavesQueue;
    procedure TestChannel_CloseWakesOsAndFibreWaiters;
    { GH #280: a fiber may be resumed without cause, and a wait that took any
      resume for its own ended too early }
    procedure TestEarlyResume_MutexStaysExclusive;
    procedure TestEarlyResume_EventAndWaitGroupKeepWaiting;
    { a cancelled waiter stayed queued, and was then handed the mutex or the
      signal, which nobody ever got }
    procedure TestCancelledWaiter_MutexPassesOn;
    procedure TestCancelledWaiter_SignalPassesOn;
    { the same when the waiter has not run yet to see that it is cancelled }
    procedure TestCancelledWaiter_NotGrantedBeforeItRuns;
    { capacity 0: sender and receiver both parked, for ever }
    procedure TestChannel_CapacityZeroHandsOver;
    { a resume meant for a cancelled receiver was lost with it }
    procedure TestCancelledWaiter_ChannelServesNext;
    procedure TestCancelledWaiter_ChannelSkipsBeforeItRuns;
  end;

implementation

uses
  runtime.atomic, runtime.thread;

{ --- mutex ---------------------------------------------------------------- }

var
  GMtx: TFiberMutex;
  GShared: Int;         { protected by GMtx; non-atomic on purpose }
  GMaxConcurrent: Int;
  GInside: Int;

procedure MutexWorker(Arg: Pointer);
var
  I, V: Int;
begin
  for I := 0 to 49 do
  begin
    GMtx.Lock();
    { Inside the critical section: prove no two fibers are here at once by a
      non-atomic read-modify-write that would corrupt under a real race. }
    V := GShared;
    FiberYield();           { force a suspension while holding the lock }
    GShared := V + 1;
    GMtx.Unlock();
  end;
end;

procedure TFiberSyncTests.TestMutex_MutualExclusionUnderContention;
const
  NF = 8;
  ITERS = 50;
var
  I: Int;
begin
  GMtx := TFiberMutex.Create();
  GShared := 0;
  for I := 0 to NF - 1 do
    SpawnFiber(@MutexWorker, nil);
  RunSchedulerMC(4);
  { If the mutex truly serialised every read-modify-write, the count is exact
    despite the yield inside the critical section. }
  AssertEquals('mutex serialised all critical sections',
    NF * ITERS, GShared);
  GMtx.Free();
end;

{ --- event (manual reset, wake all) --------------------------------------- }

var
  GEvt: TFiberEvent;
  GEvtWoken: Int;

procedure EventWaiterWorker(Arg: Pointer);
begin
  GEvt.Wait();
  _AtomicAddInt32(@GEvtWoken, 1);
end;

procedure EventSignallerWorker(Arg: Pointer);
begin
  FiberSleep(10);           { let the waiters park first }
  GEvt.Signal();
end;

procedure TFiberSyncTests.TestEvent_SignalWakesAllWaiters;
const
  NW = 10;
var
  I: Int;
begin
  GEvt := TFiberEvent.Create(False);   { manual reset }
  GEvtWoken := 0;
  for I := 0 to NW - 1 do
    SpawnFiber(@EventWaiterWorker, nil);
  SpawnFiber(@EventSignallerWorker, nil);
  RunSchedulerMC(4);
  AssertEquals('manual-reset Signal woke every waiter', NW, GEvtWoken);
  GEvt.Free();
end;

{ --- event (auto reset, wake one per signal) ------------------------------ }

const
  AUTO_NW = 4;

var
  GAutoEvt: TFiberEvent;
  GAutoWoken: Int;

{ Baton relay: each waiter, once woken, re-signals so the NEXT waiter wakes.
  This wakes all N waiters with exactly one external Signal and no dependence
  on when each waiter parks — auto-reset must release precisely one per Signal,
  so a lost or doubled wake shows up as a wrong final count (or a hang). }
procedure AutoWaiterWorker(Arg: Pointer);
begin
  GAutoEvt.Wait();
  _AtomicAddInt32(@GAutoWoken, 1);
  GAutoEvt.Signal();          { pass the baton to the next waiter }
end;

procedure AutoSignallerWorker(Arg: Pointer);
begin
  FiberSleep(10);             { let the waiters park }
  GAutoEvt.Signal();          { release the first; the relay does the rest }
end;

procedure TFiberSyncTests.TestEvent_AutoResetWakesOne;
var
  I: Int;
begin
  GAutoEvt := TFiberEvent.Create(True);    { auto reset }
  GAutoWoken := 0;
  for I := 0 to AUTO_NW - 1 do
    SpawnFiber(@AutoWaiterWorker, nil);
  SpawnFiber(@AutoSignallerWorker, nil);
  RunSchedulerMC(4);
  { The single external Signal, relayed by each woken waiter, releases exactly
    one waiter at a time until all N have woken. }
  AssertEquals('auto-reset releases exactly one waiter per signal',
    AUTO_NW, GAutoWoken);
  GAutoEvt.Free();
end;

{ --- wait group ----------------------------------------------------------- }

var
  GWg: TFiberWaitGroup;
  GWgDone: Int;
  GWgAfterWait: Int;

procedure WgChildWorker(Arg: Pointer);
begin
  FiberSleep(Int32(Arg));
  _AtomicAddInt32(@GWgDone, 1);
  GWg.Done();
end;

procedure WgJoinerWorker(Arg: Pointer);
begin
  GWg.Wait();
  { Every child must have finished before Wait returns. }
  GWgAfterWait := GWgDone;
end;

procedure TFiberSyncTests.TestWaitGroup_JoinsAllWorkers;
const
  NC = 6;
var
  I: Int;
begin
  GWg := TFiberWaitGroup.Create();
  GWgDone := 0;
  GWgAfterWait := -1;
  GWg.Add(NC);
  for I := 0 to NC - 1 do
    SpawnFiber(@WgChildWorker, Pointer((I mod 3) + 1));
  SpawnFiber(@WgJoinerWorker, nil);
  RunSchedulerMC(4);
  AssertEquals('all children ran', NC, GWgDone);
  AssertEquals('Wait returned only after every Done', NC, GWgAfterWait);
  GWg.Free();
end;

{ --- channel: ordering ---------------------------------------------------- }

var
  GCh: TChannel<Int>;
  GRecvSum: Int;
  GRecvOrdered: Int;    { 1 if values came out in send order }

procedure ChSenderWorker(Arg: Pointer);
var
  I: Int;
begin
  for I := 1 to 100 do
    GCh.Send(I);
  GCh.Close();
end;

procedure ChReceiverWorker(Arg: Pointer);
var
  V, Prev: Int;
begin
  Prev := 0;
  GRecvOrdered := 1;
  while GCh.Recv(V) do
  begin
    if V <> Prev + 1 then
      GRecvOrdered := 0;
    Prev := V;
    _AtomicAddInt32(@GRecvSum, V);
  end;
end;

procedure TFiberSyncTests.TestChannel_SendRecvOrdering;
begin
  GCh := TChannel<Int>.Create(4);     { small bounded buffer }
  GRecvSum := 0;
  SpawnFiber(@ChSenderWorker, nil);
  SpawnFiber(@ChReceiverWorker, nil);
  RunSchedulerMC(4);
  AssertEquals('every value received (1..100 sum)', 5050, GRecvSum);
  AssertEquals('FIFO ordering preserved', 1, GRecvOrdered);
  GCh.Free();
end;

{ --- channel: bounded backpressure ---------------------------------------- }

var
  GBpCh: TChannel<Int>;
  GBpSent: Int;         { values the sender has finished pushing }
  GBpReceived: Int;
  GBpOverflow: Int;     { 1 if the sender ever got too far ahead }

procedure BpSenderWorker(Arg: Pointer);
var
  I: Int;
begin
  for I := 1 to 50 do
  begin
    GBpCh.Send(I);
    _AtomicAddInt32(@GBpSent, 1);
    { With a cap of 3 and a slow receiver, the sender must be held back:
      the number of sends that have RETURNED can lead the receiver by at most
      the capacity plus one in-flight hand-off.  A larger lead means the bound
      was not enforced. }
    if (GBpSent - GBpReceived) > 5 then
      GBpOverflow := 1;
  end;
  GBpCh.Close();
end;

procedure BpReceiverWorker(Arg: Pointer);
var
  V: Int;
begin
  while GBpCh.Recv(V) do
  begin
    FiberSleep(1);          { slow receiver forces the sender to park }
    _AtomicAddInt32(@GBpReceived, 1);
  end;
end;

procedure TFiberSyncTests.TestChannel_BoundedBackpressure;
begin
  GBpCh := TChannel<Int>.Create(3);    { capacity 3 }
  GBpSent := 0;
  GBpReceived := 0;
  GBpOverflow := 0;
  SpawnFiber(@BpSenderWorker, nil);
  SpawnFiber(@BpReceiverWorker, nil);
  RunSchedulerMC(4);
  AssertEquals('all values eventually received', 50, GBpReceived);
  AssertEquals('sender held to the bound (never ran far ahead)',
    0, GBpOverflow);
  GBpCh.Free();
end;

{ --- channel: close wakes receivers --------------------------------------- }

var
  GCloseCh: TChannel<Int>;
  GCloseWoken: Int;

procedure CloseWaiterWorker(Arg: Pointer);
var
  V: Int;
begin
  { Blocks on an empty channel; Close must wake it with a False result. }
  if not GCloseCh.Recv(V) then
    _AtomicAddInt32(@GCloseWoken, 1);
end;

procedure CloserWorker(Arg: Pointer);
begin
  FiberSleep(10);
  GCloseCh.Close();
end;

procedure TFiberSyncTests.TestChannel_CloseWakesReceivers;
const
  NR = 5;
var
  I: Int;
begin
  GCloseCh := TChannel<Int>.Create(0);
  GCloseWoken := 0;
  for I := 0 to NR - 1 do
    SpawnFiber(@CloseWaiterWorker, nil);
  SpawnFiber(@CloserWorker, nil);
  RunSchedulerMC(4);
  AssertEquals('close woke every parked receiver', NR, GCloseWoken);
  GCloseCh.Free();
end;

{ --- OS-thread callers (card B6) ------------------------------------------- }

var
  GXEvt: TFiberEvent;
  GXWg: TFiberWaitGroup;
  GXCh: TChannel<Int>;
  GXCh2: TChannel<Int>;
  GXRes: Int32;
  GXRes2: Int32;
  GXSum: Int;
  GXFlag: Int32;
  GXTok: TOsCancelToken;
  GXVictim: TFiberTask;

procedure XOsEventWaiter(Arg: Pointer);
begin
  GXEvt.Wait();                  { no fibre here: this OS thread blocks }
  _AtomicAddInt32(@GXRes, 1);
end;

procedure XFibreEventSignaller(Arg: Pointer);
begin
  FiberSleep(20);                { the OS thread is parked by now, most likely }
  GXEvt.Signal();
end;

procedure TFiberSyncTests.TestEvent_OsThreadWaitsForFibreSignal;
var
  T: Int64;
begin
  GXEvt := TFiberEvent.Create(False);
  GXRes := 0;
  T := 0;
  pthread_create(@T, nil, Pointer(@XOsEventWaiter), nil);
  SpawnFiber(@XFibreEventSignaller, nil);
  RunSchedulerMC(2);
  pthread_join(T, nil);
  AssertEquals('OS-thread waiter released by a fibre Signal', 1, GXRes);
  GXEvt.Free();
end;

{ The OS thread raises the flag only after it has started; the fibre sets its
  flag before it waits, so the signal comes from the OS thread either before or
  after the fibre has parked.  Both orders must release the fibre. }
procedure XOsEventSignaller(Arg: Pointer);
var
  N: Int;
  Deadline: Int64;
begin
  N := 0;
  { Bounded (10 s): if the fibre never started, the signal goes out anyway and
    the test's 'released' assertion fails instead of the run hanging. }
  Deadline := MonotonicNowNs() + Int64(10000000000);
  while (_AtomicAddInt32(@GXFlag, 0) = 0) and (MonotonicNowNs() < Deadline) do
    N := N + 1;
  GXEvt.Signal();
end;

procedure XFibreEventWaiter(Arg: Pointer);
begin
  _AtomicAddInt32(@GXFlag, 1);
  GXEvt.Wait();
  _AtomicAddInt32(@GXRes, 1);
end;

procedure TFiberSyncTests.TestEvent_FibreWaitsForOsThreadSignal;
var
  T: Int64;
begin
  GXEvt := TFiberEvent.Create(True);      { auto reset }
  GXRes := 0;
  GXFlag := 0;
  T := 0;
  pthread_create(@T, nil, Pointer(@XOsEventSignaller), nil);
  SpawnFiber(@XFibreEventWaiter, nil);
  RunSchedulerMC(2);
  pthread_join(T, nil);
  AssertEquals('fibre waiter released by an OS-thread Signal', 1, GXRes);
  GXEvt.Free();
end;

procedure XWgChild(Arg: Pointer);
begin
  FiberSleep(Int32(Arg));
  _AtomicAddInt32(@GXSum, 1);
  GXWg.Done();
end;

procedure XOsWgJoiner(Arg: Pointer);
begin
  GXWg.Wait();                   { blocks this OS thread until the count is zero }
  GXRes := Int32(GXSum);         { the group's lock orders every child's add }
end;

procedure TFiberSyncTests.TestWaitGroup_OsThreadJoinsFibres;
const
  NC = 3;
var
  I: Int;
  T: Int64;
begin
  GXWg := TFiberWaitGroup.Create();
  GXSum := 0;
  GXRes := -1;
  GXWg.Add(NC);
  T := 0;
  pthread_create(@T, nil, Pointer(@XOsWgJoiner), nil);
  for I := 0 to NC - 1 do
    SpawnFiber(@XWgChild, Pointer(5 + I));
  RunSchedulerMC(4);
  pthread_join(T, nil);
  AssertEquals('OS-thread Wait returned only after every Done',
    NC, GXRes);
  GXWg.Free();
end;

procedure XOsRecvLoop(Arg: Pointer);
var
  V: Int;
begin
  while GXCh.Recv(V) do
    _AtomicAddInt32(@GXSum, V);
end;

procedure XFibreSendLoop(Arg: Pointer);
var
  I: Int;
begin
  for I := 1 to 20 do
    GXCh.Send(I);
  GXCh.Close();
end;

procedure TFiberSyncTests.TestChannel_OsReceiverFibreSender;
var
  T: Int64;
begin
  GXCh := TChannel<Int>.Create(2);
  GXSum := 0;
  T := 0;
  pthread_create(@T, nil, Pointer(@XOsRecvLoop), nil);
  SpawnFiber(@XFibreSendLoop, nil);
  RunSchedulerMC(2);
  pthread_join(T, nil);
  AssertEquals('OS-thread receiver got every value (1..20 sum)', 210, GXSum);
  GXCh.Free();
end;

procedure XFibreRecvLoop(Arg: Pointer);
var
  V: Int;
begin
  while GXCh.Recv(V) do
    _AtomicAddInt32(@GXSum, V);
end;

procedure XOsSendLoop(Arg: Pointer);
var
  I: Int;
begin
  for I := 1 to 20 do
    GXCh.Send(I);
  GXCh.Close();
end;

procedure TFiberSyncTests.TestChannel_FibreReceiverOsSender;
var
  T: Int64;
begin
  GXCh := TChannel<Int>.Create(2);
  GXSum := 0;
  T := 0;
  pthread_create(@T, nil, Pointer(@XOsSendLoop), nil);
  SpawnFiber(@XFibreRecvLoop, nil);
  RunSchedulerMC(2);
  pthread_join(T, nil);
  AssertEquals('fibre receiver got every value (1..20 sum)', 210, GXSum);
  GXCh.Free();
end;

{ --- cancelled waiters leave their queue -------------------------------------- }

procedure XCancelledEvtVictim(Arg: Pointer);
begin
  try
    GXEvt.Wait();
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GXRes, 1);
  end;
end;

{ The signal hands a wakeup to the victim, and the victim is cancelled before
  it runs.  The victim raises, and the signal must not be lost: the next Wait
  returns at once. }
procedure XCancelledEvtDriver(Arg: Pointer);
begin
  FiberSleep(10);
  GXEvt.Signal();
  FiberCancel(GXVictim);
  FiberSleep(10);
  GXEvt.Wait();
  _AtomicAddInt32(@GXRes2, 1);
end;

procedure TFiberSyncTests.TestEvent_CancelledAutoWaiterLeavesQueue;
begin
  GXEvt := TFiberEvent.Create(True);      { auto reset }
  GXRes := 0;
  GXRes2 := 0;
  GXVictim := SpawnFiber(@XCancelledEvtVictim, nil);
  SpawnFiber(@XCancelledEvtDriver, nil);
  RunSchedulerMC(2);
  AssertEquals('victim raised EFiberCancelled once', 1, GXRes);
  AssertEquals('the signal survived the cancelled waiter', 1, GXRes2);
  GXEvt.Free();
end;

procedure XOsCancelVictim(Arg: Pointer);
begin
  SetOsCancelToken(GXTok);
  try
    GXEvt.Wait();
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GXRes, 1);
  end;
  SetOsCancelToken(nil);
end;

procedure XOsCancelDriver(Arg: Pointer);
begin
  FiberSleep(20);
  GXTok.RequestCancel();         { the OS waiter leaves the queue }
  FiberSleep(20);
  GXEvt.Signal();                { must reach the fibre waiter, not the departed one }
end;

procedure XFibreManualWaiter(Arg: Pointer);
begin
  GXEvt.Wait();
  _AtomicAddInt32(@GXRes2, 1);
end;

procedure TFiberSyncTests.TestEvent_CancelledOsWaiterLeavesQueue;
var
  T: Int64;
begin
  GXEvt := TFiberEvent.Create(False);    { manual reset }
  GXTok := TOsCancelToken.Create();
  GXRes := 0;
  GXRes2 := 0;
  T := 0;
  pthread_create(@T, nil, Pointer(@XOsCancelVictim), nil);
  SpawnFiber(@XFibreManualWaiter, nil);
  SpawnFiber(@XOsCancelDriver, nil);
  RunSchedulerMC(4);
  pthread_join(T, nil);
  AssertEquals('OS waiter raised EFiberCancelled once', 1, GXRes);
  AssertEquals('fibre waiter released by the later Signal', 1, GXRes2);
  GXTok.Free();
  GXEvt.Free();
end;

procedure XWgVictim(Arg: Pointer);
begin
  try
    GXWg.Wait();
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GXRes, 1);
  end;
end;

procedure XWgJoiner(Arg: Pointer);
begin
  GXWg.Wait();
  _AtomicAddInt32(@GXRes2, 1);
end;

procedure XWgDriver(Arg: Pointer);
begin
  FiberSleep(10);
  FiberCancel(GXVictim);         { the victim leaves the group's queue }
  FiberSleep(10);
  GXWg.Done();                   { the zero crossing must reach the joiner }
end;

procedure TFiberSyncTests.TestWaitGroup_CancelledWaiterLeavesQueue;
begin
  GXWg := TFiberWaitGroup.Create();
  GXRes := 0;
  GXRes2 := 0;
  GXWg.Add(1);
  GXVictim := SpawnFiber(@XWgVictim, nil);
  SpawnFiber(@XWgJoiner, nil);
  SpawnFiber(@XWgDriver, nil);
  RunSchedulerMC(4);
  AssertEquals('victim raised EFiberCancelled once', 1, GXRes);
  AssertEquals('joiner released by the zero crossing', 1, GXRes2);
  GXWg.Free();
end;

procedure XChVictim(Arg: Pointer);
var
  V: Int;
begin
  try
    GXCh.Recv(V);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GXRes, 1);
  end;
end;

procedure XChLiveReceiver(Arg: Pointer);
var
  V: Int;
begin
  if GXCh.Recv(V) then
    GXSum := V;
  _AtomicAddInt32(@GXRes2, 1);
end;

procedure XChDriver(Arg: Pointer);
begin
  FiberSleep(10);
  FiberCancel(GXVictim);         { the victim leaves the receivers' queue }
  FiberSleep(10);
  GXCh.Send(7);                  { must reach the live receiver }
end;

procedure TFiberSyncTests.TestChannel_CancelledReceiverLeavesQueue;
begin
  GXCh := TChannel<Int>.Create(0);
  GXRes := 0;
  GXRes2 := 0;
  GXSum := 0;
  GXVictim := SpawnFiber(@XChVictim, nil);
  SpawnFiber(@XChLiveReceiver, nil);
  SpawnFiber(@XChDriver, nil);
  RunSchedulerMC(4);
  AssertEquals('victim raised EFiberCancelled once', 1, GXRes);
  AssertEquals('live receiver got the value', 7, GXSum);
  AssertEquals('live receiver returned', 1, GXRes2);
  GXCh.Free();
end;

{ --- Close wakes OS-thread and fibre waiters ----------------------------------- }

procedure XCloseOsRecv(Arg: Pointer);
var
  V: Int;
begin
  if not GXCh.Recv(V) then
    _AtomicAddInt32(@GXRes, 1);
end;

procedure XCloseFibreRecv(Arg: Pointer);
var
  V: Int;
begin
  if not GXCh.Recv(V) then
    _AtomicAddInt32(@GXRes, 1);
end;

procedure XCloseOsSend(Arg: Pointer);
begin
  if not GXCh2.Send(1) then
    _AtomicAddInt32(@GXRes2, 1);
end;

procedure XCloseFibreSend(Arg: Pointer);
begin
  if not GXCh2.Send(1) then
    _AtomicAddInt32(@GXRes2, 1);
end;

procedure XCloseDriver(Arg: Pointer);
begin
  FiberSleep(20);
  GXCh.Close();
  GXCh2.Close();
end;

procedure TFiberSyncTests.TestChannel_CloseWakesOsAndFibreWaiters;
var
  T1, T2: Int64;
begin
  { GXCh: receivers only.  GXCh2: senders only, unbuffered, so a sender blocks. }
  GXCh := TChannel<Int>.Create(0);
  GXCh2 := TChannel<Int>.Create(0);
  GXRes := 0;
  GXRes2 := 0;
  T1 := 0;
  T2 := 0;
  pthread_create(@T1, nil, Pointer(@XCloseOsRecv), nil);
  pthread_create(@T2, nil, Pointer(@XCloseOsSend), nil);
  SpawnFiber(@XCloseFibreRecv, nil);
  SpawnFiber(@XCloseFibreSend, nil);
  SpawnFiber(@XCloseDriver, nil);
  RunSchedulerMC(4);
  pthread_join(T1, nil);
  pthread_join(T2, nil);
  AssertEquals('Close woke the OS and fibre receivers', 2, GXRes);
  AssertEquals('Close woke the OS and fibre senders', 2, GXRes2);
  GXCh.Free();
  GXCh2.Free();
end;

{ --- resumes without cause ------------------------------------------------ }

var
  GWaitLog: string;
  GWaitEvt: TFiberEvent;
  GWaitGrp: TFiberWaitGroup;
  GVictim: TFiberTask;

procedure HoldMutexFiber(AArg: Pointer);
begin
  GMtx.Lock();
  FiberSleep(20);
  GWaitLog := GWaitLog + 'release ';
  GMtx.Unlock();
end;

procedure EarlyMutexFiber(AArg: Pointer);
begin
  FiberResume(CurrentFiberTask());     { the next park returns at once }
  GMtx.Lock();
  GWaitLog := GWaitLog + 'locked ';
  GMtx.Unlock();
end;

procedure TFiberSyncTests.TestEarlyResume_MutexStaysExclusive;
begin
  GWaitLog := '';
  GMtx := TFiberMutex.Create();
  SpawnFiber(@HoldMutexFiber, nil);
  SpawnFiber(@EarlyMutexFiber, nil);
  RunScheduler();
  ResetScheduler();
  GMtx.Free();
  AssertEquals('locked only once released', 'release locked ', GWaitLog);
end;

procedure EarlyEventFiber(AArg: Pointer);
begin
  FiberResume(CurrentFiberTask());
  GWaitEvt.Wait();
  GWaitLog := GWaitLog + 'event ';
end;

procedure EarlyGroupFiber(AArg: Pointer);
begin
  FiberResume(CurrentFiberTask());
  GWaitGrp.Wait();
  GWaitLog := GWaitLog + 'group ';
end;

procedure LateSignalFiber(AArg: Pointer);
begin
  FiberSleep(10);
  GWaitLog := GWaitLog + 'signal ';
  GWaitEvt.Signal();
  FiberSleep(10);
  GWaitLog := GWaitLog + 'done ';
  GWaitGrp.Done();
end;

procedure TFiberSyncTests.TestEarlyResume_EventAndWaitGroupKeepWaiting;
begin
  GWaitLog := '';
  GWaitEvt := TFiberEvent.Create(False);
  GWaitGrp := TFiberWaitGroup.Create();
  GWaitGrp.Add(1);
  SpawnFiber(@EarlyEventFiber, nil);
  SpawnFiber(@EarlyGroupFiber, nil);
  SpawnFiber(@LateSignalFiber, nil);
  RunScheduler();
  ResetScheduler();
  GWaitEvt.Free();
  GWaitGrp.Free();
  AssertEquals('each wait ended with its own cause', 'signal event done group ',
    GWaitLog);
end;

{ --- cancelled waiters ----------------------------------------------------- }

procedure LockFiber(AArg: Pointer);
begin
  GMtx.Lock();
  GWaitLog := GWaitLog + 'locked' + IntToStr(Int(AArg)) + ' ';
  GMtx.Unlock();
end;

procedure WaitEventFiber(AArg: Pointer);
begin
  GWaitEvt.Wait();
  GWaitLog := GWaitLog + 'event' + IntToStr(Int(AArg)) + ' ';
end;

procedure CancelVictimFiber(AArg: Pointer);
begin
  FiberSleep(5);
  FiberCancel(GVictim);
end;

procedure TFiberSyncTests.TestCancelledWaiter_MutexPassesOn;
begin
  GWaitLog := '';
  GMtx := TFiberMutex.Create();
  SpawnFiber(@HoldMutexFiber, nil);
  GVictim := SpawnFiber(@LockFiber, Pointer(1));
  SpawnFiber(@LockFiber, Pointer(2));
  SpawnFiber(@CancelVictimFiber, nil);
  RunScheduler();
  AssertTrue('the waiter was cancelled', GVictim.State = fsCancelled);
  GVictim := nil;
  ResetScheduler();
  GMtx.Free();
  AssertEquals('the next waiter got the mutex', 'release locked2 ', GWaitLog);
end;

procedure TFiberSyncTests.TestCancelledWaiter_SignalPassesOn;
begin
  GWaitLog := '';
  GWaitEvt := TFiberEvent.Create(True);
  GWaitGrp := TFiberWaitGroup.Create();
  GVictim := SpawnFiber(@WaitEventFiber, Pointer(1));
  SpawnFiber(@WaitEventFiber, Pointer(2));
  SpawnFiber(@CancelVictimFiber, nil);
  SpawnFiber(@LateSignalFiber, nil);
  RunScheduler();
  AssertTrue('the waiter was cancelled', GVictim.State = fsCancelled);
  GVictim := nil;
  ResetScheduler();
  GWaitEvt.Free();
  GWaitGrp.Free();
  AssertEquals('the next waiter got the signal', 'signal event2 done ', GWaitLog);
end;

procedure CancelAndSignalFiber(AArg: Pointer);
begin
  FiberSleep(5);
  FiberCancel(GVictim);
  GWaitEvt.Signal();
end;

procedure TFiberSyncTests.TestCancelledWaiter_NotGrantedBeforeItRuns;
begin
  GWaitLog := '';
  GWaitEvt := TFiberEvent.Create(True);
  GVictim := SpawnFiber(@WaitEventFiber, Pointer(1));
  SpawnFiber(@WaitEventFiber, Pointer(2));
  SpawnFiber(@CancelAndSignalFiber, nil);
  RunScheduler();
  AssertTrue('the waiter was cancelled', GVictim.State = fsCancelled);
  GVictim := nil;
  ResetScheduler();
  GWaitEvt.Free();
  AssertEquals('the next waiter got the signal', 'event2 ', GWaitLog);
end;

{ --- channel hand-over ------------------------------------------------------ }

var
  GTextChan: TChannel<string>;

procedure SendTextFiber(AArg: Pointer);
var
  I: Int;
begin
  for I := 0 to 2 do
  begin
    if GTextChan.Send('v' + IntToStr(I)) then
      GWaitLog := GWaitLog + 's' + IntToStr(I) + ' ';
  end;
  GTextChan.Close();
end;

procedure RecvTextFiber(AArg: Pointer);
var
  V: string;
begin
  while GTextChan.Recv(V) do
    GWaitLog := GWaitLog + V + ' ';
  GWaitLog := GWaitLog + 'end' + IntToStr(Int(AArg)) + ' ';
end;

procedure TFiberSyncTests.TestChannel_CapacityZeroHandsOver;
begin
  { the sender first, then the receiver first }
  GWaitLog := '';
  GTextChan := TChannel<string>.Create(0);
  SpawnFiber(@SendTextFiber, nil);
  SpawnFiber(@RecvTextFiber, nil);
  RunScheduler();
  ResetScheduler();
  AssertEquals('every value crossed, sender first', 'v0 s0 s1 v1 v2 s2 end0 ',
    GWaitLog);
  GWaitLog := '';
  GTextChan := TChannel<string>.Create(0);
  SpawnFiber(@RecvTextFiber, nil);
  SpawnFiber(@SendTextFiber, nil);
  RunScheduler();
  ResetScheduler();
  AssertTrue('every value crossed, receiver first: ' + GWaitLog,
    (Pos('v0 ', GWaitLog) >= 0) and (Pos('v2 ', GWaitLog) >= 0) and
    (Pos('end0 ', GWaitLog) >= 0));
  GTextChan := nil;
end;

procedure SendOneFiber(AArg: Pointer);
begin
  FiberSleep(10);
  GTextChan.Send('only');
  FiberSleep(10);
  GTextChan.Close();
end;

procedure TFiberSyncTests.TestCancelledWaiter_ChannelServesNext;
begin
  GWaitLog := '';
  GTextChan := TChannel<string>.Create(4);
  GVictim := SpawnFiber(@RecvTextFiber, Pointer(1));
  SpawnFiber(@RecvTextFiber, Pointer(2));
  SpawnFiber(@CancelVictimFiber, nil);
  SpawnFiber(@SendOneFiber, nil);
  RunScheduler();
  AssertTrue('the waiter was cancelled', GVictim.State = fsCancelled);
  GVictim := nil;
  ResetScheduler();
  GTextChan := nil;
  AssertEquals('the next receiver got the value', 'only end2 ', GWaitLog);
end;

procedure CancelAndSendFiber(AArg: Pointer);
begin
  FiberSleep(5);
  FiberCancel(GVictim);
  GTextChan.Send('only');
  GTextChan.Close();
end;

procedure CancelAndRecvFiber(AArg: Pointer);
var
  V: string;
begin
  FiberSleep(5);
  FiberCancel(GVictim);
  if GTextChan.Recv(V) then
    GWaitLog := GWaitLog + V + ' ';
end;

procedure SendArgFiber(AArg: Pointer);
begin
  GTextChan.Send('from' + IntToStr(Int(AArg)));
end;

procedure TFiberSyncTests.TestCancelledWaiter_ChannelSkipsBeforeItRuns;
begin
  { a cancelled receiver, then a cancelled sender }
  GWaitLog := '';
  GTextChan := TChannel<string>.Create(0);
  GVictim := SpawnFiber(@RecvTextFiber, Pointer(1));
  SpawnFiber(@RecvTextFiber, Pointer(2));
  SpawnFiber(@CancelAndSendFiber, nil);
  RunScheduler();
  AssertTrue('the receiver was cancelled', GVictim.State = fsCancelled);
  ResetScheduler();
  AssertEquals('the next receiver got the value', 'only end2 ', GWaitLog);
  GWaitLog := '';
  GTextChan := TChannel<string>.Create(0);
  GVictim := SpawnFiber(@SendArgFiber, Pointer(1));
  SpawnFiber(@SendArgFiber, Pointer(2));
  SpawnFiber(@CancelAndRecvFiber, nil);
  RunScheduler();
  AssertTrue('the sender was cancelled', GVictim.State = fsCancelled);
  GVictim := nil;
  ResetScheduler();
  GTextChan := nil;
  AssertEquals('the next sender was served', 'from2 ', GWaitLog);
end;

initialization
  RegisterTest(TFiberSyncTests);

end.
