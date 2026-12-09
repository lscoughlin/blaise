{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for TLockFreeQueue<T> (async.lfqueue, docs/lock-free-design.adoc,
  [#queue]).

  Single-threaded tests pin FIFO order, empty reporting, the advisory
  IsEmpty, string payloads (every string a genuine heap allocation) and an
  interface live-count that proves drained and freed queues release every
  reference (no *leak* harness exists in stdlib/src/test/pascal, so the
  live count is the leak check, as in ring.tests.pas).

  The concurrent tests run 4 producers and 4 consumers, once on OS threads
  (pthreads) and once as fibres on a TFiberPool: every producer enqueues N
  distinct values, the consumers' union must equal the produced set (no
  loss, no duplication) and each producer's subsequence must stay ordered
  (serialized admission per producer through a CAS word).  The queue never
  blocks, so a broken queue would spin, not hang: every worker spin is
  bounded by a deadline (MonotonicNowNs) that records a failure and returns
  instead of hanging the run or pthread_join.  The long run hammers the
  queue single-threaded for two million operations and asserts the retired
  but unfreed count stays bounded throughout and drains to zero after.

  Dequeue racing with destruction is not tested: the destructor is
  single-threaded by contract.

  NATIVE BACKEND ONLY (spawns pthreads; the queue atomics are full
  barriers).

  Self-registers via the initialization section. }

unit Lfqueue.Tests;

interface

uses
  blaise.testing, SysUtils, async.lfqueue, async.fibers, async.executors;

type
  TLFQueueSingleTests = class(TTestCase)
  published
    procedure TestFifo_Order;
    procedure TestEmpty_DequeueFalseAndIsEmpty;
    procedure TestIsEmpty_Advisory;
    procedure TestString_RoundTrip;
    procedure TestManaged_DrainAndFreeReleaseAll;
    procedure TestLongRun_PendingStaysBounded;
  end;

  TLFQueueConcurrentTests = class(TTestCase)
  published
    procedure TestConcurrent_OsThreads_UniqueSetAndOrder;
    procedure TestConcurrent_Fibers_UniqueSetAndOrder;
  end;

implementation

uses
  async.reclaim, runtime.atomic, runtime.thread;

const
  DRAIN_ITERS = 100;            { bound on every collect-drain loop }

{ Drain until nothing is retired-but-unfreed or the bound hits; returns the
  pending count left (0 when the drain completed). }
function LFQDrain: Int64;
var
  I: Int;
begin
  I := 0;
  Result := EpochPendingCount();
  while (Result > 0) and (I < DRAIN_ITERS) do
  begin
    EpochCollect();
    Result := EpochPendingCount();
    I := I + 1;
  end;
end;

{ --- single-threaded ------------------------------------------------------ }

procedure TLFQueueSingleTests.TestFifo_Order;
var
  Q: TLockFreeQueue<Int>;
  I: Int;
  V: Int;
begin
  AssertEquals('drain leaves nothing', 0, LFQDrain());
  Q := TLockFreeQueue<Int>.Create();
  for I := 1 to 100 do
    Q.Enqueue(I);
  for I := 1 to 100 do
  begin
    AssertTrue('dequeue while draining', Q.TryDequeue(V));
    AssertEquals('FIFO order', I, V);
  end;
  AssertFalse('empty after draining', Q.TryDequeue(V));
  Q.Free();
  AssertEquals('nothing pending', 0, LFQDrain());
end;

procedure TLFQueueSingleTests.TestEmpty_DequeueFalseAndIsEmpty;
var
  Q: TLockFreeQueue<Int>;
  V: Int;
begin
  AssertEquals('drain leaves nothing', 0, LFQDrain());
  Q := TLockFreeQueue<Int>.Create();
  AssertTrue('fresh queue reads empty', Q.IsEmpty());
  V := 42;
  AssertFalse('fresh queue dequeues False', Q.TryDequeue(V));
  AssertEquals('False dequeue leaves the out value untouched', 42, V);
  Q.Enqueue(7);
  AssertFalse('non-empty queue not empty', Q.IsEmpty());
  AssertTrue('dequeue the item', Q.TryDequeue(V));
  AssertEquals('value kept', 7, V);
  AssertTrue('drained queue reads empty', Q.IsEmpty());
  AssertFalse('drained queue dequeues False', Q.TryDequeue(V));
  Q.Free();
  AssertEquals('nothing pending', 0, LFQDrain());
end;

procedure TLFQueueSingleTests.TestIsEmpty_Advisory;
var
  Q: TLockFreeQueue<Int>;
  V: Int;
begin
  { Quiescent checks: with no concurrency the advisory read is exact, so
    this pins the True-when-empty / False-when-full ends of the contract. }
  AssertEquals('drain leaves nothing', 0, LFQDrain());
  Q := TLockFreeQueue<Int>.Create();
  AssertTrue('empty at start', Q.IsEmpty());
  Q.Enqueue(1);
  Q.Enqueue(2);
  AssertFalse('full above empty', Q.IsEmpty());
  AssertTrue('take one', Q.TryDequeue(V));
  AssertFalse('one left still not empty', Q.IsEmpty());
  AssertTrue('take last', Q.TryDequeue(V));
  AssertTrue('empty at end', Q.IsEmpty());
  Q.Free();
  AssertEquals('nothing pending', 0, LFQDrain());
end;

procedure TLFQueueSingleTests.TestString_RoundTrip;
var
  Q: TLockFreeQueue<string>;
  I: Int;
  V: string;
begin
  { Managed payloads: every string is a genuine heap allocation (built with
    IntToStr, not a literal), so a missing retain or an early release would
    surface as a wrong value or a crash here. }
  AssertEquals('drain leaves nothing', 0, LFQDrain());
  Q := TLockFreeQueue<string>.Create();
  for I := 0 to 999 do
    Q.Enqueue('q-' + IntToStr(I));
  for I := 0 to 999 do
  begin
    AssertTrue('dequeue string', Q.TryDequeue(V));
    AssertEquals('string intact and ordered', 'q-' + IntToStr(I), V);
  end;
  AssertTrue('empty after draining strings', Q.IsEmpty());
  Q.Free();
  AssertEquals('nothing pending', 0, LFQDrain());
end;

{ --- managed-value release: interface live count --------------------------- }

type
  { Empty payload interface: its only job is to be reference-counted, so a
    leaked node shows up as a live instance at the end of the test. }
  ILFQProbe = interface
  end;

  TLFQProbe = class(ILFQProbe)
  public
    constructor Create;
    destructor Destroy; override;
  end;

var
  GLFQProbeLive: Int32;

constructor TLFQProbe.Create;
begin
  inherited Create();
  GLFQProbeLive := GLFQProbeLive + 1;
end;

destructor TLFQProbe.Destroy;
begin
  GLFQProbeLive := GLFQProbeLive - 1;
  inherited Destroy();
end;

procedure TLFQueueSingleTests.TestManaged_DrainAndFreeReleaseAll;
var
  Q: TLockFreeQueue<ILFQProbe>;
  I: Int;
  V: ILFQProbe;
begin
  { Drain path: every dequeued value is released by the dummy clear plus
    the caller's handoff; nothing may stay retained by the queue. }
  AssertEquals('drain leaves nothing', 0, LFQDrain());
  GLFQProbeLive := 0;
  Q := TLockFreeQueue<ILFQProbe>.Create();
  for I := 0 to 999 do
    Q.Enqueue(TLFQProbe.Create());
  for I := 0 to 999 do
  begin
    AssertTrue('dequeue probe', Q.TryDequeue(V));
    V := nil;
  end;
  AssertEquals('drained queue retains nothing', 0, GLFQProbeLive);
  Q.Free();
  AssertEquals('nothing pending', 0, LFQDrain());

  { Destructor path: freeing a non-empty queue must release what is left. }
  GLFQProbeLive := 0;
  Q := TLockFreeQueue<ILFQProbe>.Create();
  for I := 0 to 99 do
    Q.Enqueue(TLFQProbe.Create());
  Q.Free();
  AssertEquals('freed queue retains nothing', 0, GLFQProbeLive);
  AssertEquals('nothing pending', 0, LFQDrain());
end;

{ --- long run: pending stays bounded --------------------------------------- }

const
  LONGRUN_PAIRS = 1000000;      { Enqueue+TryDequeue pairs: 2M operations }
  LONGRUN_SAMPLE_EVERY = 10000; { sample EpochPendingCount this often }
  LONGRUN_PEAK_BOUND = 8192;    { peak retired-but-unfreed must stay below }
  LONGRUN_DEADLINE_MS = 120000; { the whole run must finish inside this }

procedure TLFQueueSingleTests.TestLongRun_PendingStaysBounded;
var
  Q: TLockFreeQueue<Int>;
  I: Int;
  V: Int;
  Peak, Cur: Int64;
  T0: Int64;
begin
  AssertEquals('drain leaves nothing', 0, LFQDrain());
  Q := TLockFreeQueue<Int>.Create();
  Peak := 0;
  T0 := MonotonicNowNs();
  I := 0;
  while I < LONGRUN_PAIRS do
  begin
    Q.Enqueue(I);
    AssertTrue('long-run dequeue keeps up', Q.TryDequeue(V));
    AssertEquals('long-run order kept', I, V);
    if I mod LONGRUN_SAMPLE_EVERY = 0 then
    begin
      Cur := EpochPendingCount();
      if Cur > Peak then
        Peak := Cur;
    end;
    if (MonotonicNowNs() - T0) div 1000000 > LONGRUN_DEADLINE_MS then
    begin
      AssertTrue('long run finished inside its deadline', False);
      Break;
    end;
    I := I + 1;
  end;
  AssertTrue('pending stayed bounded during the run', Peak < LONGRUN_PEAK_BOUND);
  Q.Free();
  AssertEquals('nothing pending after the run', 0, LFQDrain());
end;

{ --- concurrent: 4 producers + 4 consumers on OS threads ------------------- }

const
  OSPROD = 4;
  OSCONS = 4;
  OSPER = 2000;
  OSTOTAL = 8000;
  OSDEADLINE_MS = 60000;

var
  LFQQueue: TLockFreeQueue<Int>;
  LFQProdDone: Int32;
  LFQTaken: Int64;
  LFQFails: Int32;
  LFQT0: Int64;
  { Per-producer admission counter: LFQNext[P] is the next sequence of
    producer P the consumers will accept.  A dequeued value (P, S) is
    admitted only when LFQNext[P] = S, via CAS to S+1, so admission per
    producer is exactly 0, 1, 2, ... in order, however the dequeues
    interleave across consumers.  A duplicate delivery sees LFQNext[P] > S;
    a lost value stalls its successors until the deadline fires. }
  LFQNext: array[0..3] of Int64;
  LFQCounts: array[0..7999] of Int32;

{ Producer P enqueues OSPER distinct values P*OSPER+I.  The queue is
  unbounded, so Enqueue never blocks; the deadline only guards a livelock
  in the queue itself. }
procedure LFQProdEntry(Arg: Pointer);
var
  P, I: Int;
begin
  P := Int32(Arg);
  for I := 0 to OSPER - 1 do
    LFQQueue.Enqueue(P * OSPER + I);
  _AtomicAddInt32(@LFQProdDone, 1);
end;

{ Consumer: take until every produced value is admitted.  An empty queue is
  retried (producers may still be working); only the deadline ends the
  spin.  Admission is serialized per producer through LFQNext (see above),
  so the admitted sequence of each producer is exactly its enqueue order. }
procedure LFQConsEntry(Arg: Pointer);
var
  V, P, S: Int;
  E: Int64;
begin
  while _AtomicAddInt64(@LFQTaken, 0) < OSTOTAL do
  begin
    if LFQQueue.TryDequeue(V) then
    begin
      if (V < 0) or (V >= OSTOTAL) then
      begin
        _AtomicAddInt32(@LFQFails, 1);
        Exit;
      end;
      P := V div OSPER;
      S := V mod OSPER;
      while True do
      begin
        E := _AtomicAddInt64(@LFQNext[P], 0);
        if E = S then
        begin
          if _AtomicCASPtr(@LFQNext[P], Pointer(E), Pointer(E + 1)) then
          begin
            { Sole admitter of V: the only writer of this count. }
            LFQCounts[V] := 1;
            _AtomicAddInt64(@LFQTaken, 1);
            Break;
          end;
        end
        else if E > S then
        begin
          { Already admitted: the queue delivered V twice. }
          _AtomicAddInt32(@LFQFails, 1);
          Break;
        end
        else if (MonotonicNowNs() - LFQT0) div 1000000 > OSDEADLINE_MS then
        begin
          { A predecessor never arrived: the queue lost it. }
          _AtomicAddInt32(@LFQFails, 1);
          Exit;
        end;
      end;
    end
    else if (MonotonicNowNs() - LFQT0) div 1000000 > OSDEADLINE_MS then
    begin
      _AtomicAddInt32(@LFQFails, 1);
      Exit;
    end;
  end;
end;

procedure TLFQueueConcurrentTests.TestConcurrent_OsThreads_UniqueSetAndOrder;
var
  Threads: array[0..7] of Int64;
  I, P, Missed, Doubled: Int;
begin
  AssertEquals('drain leaves nothing', 0, LFQDrain());
  for I := 0 to OSTOTAL - 1 do
    LFQCounts[I] := 0;
  for P := 0 to OSPROD - 1 do
    LFQNext[P] := 0;
  LFQQueue := TLockFreeQueue<Int>.Create();
  LFQProdDone := 0;
  LFQTaken := 0;
  LFQFails := 0;
  LFQT0 := MonotonicNowNs();

  { Launch the consumers first so taking races production from the start. }
  for I := 4 to 7 do
  begin
    Threads[I] := 0;
    pthread_create(@Threads[I], nil, Pointer(@LFQConsEntry), nil);
  end;
  for I := 0 to 3 do
  begin
    Threads[I] := 0;
    pthread_create(@Threads[I], nil, Pointer(@LFQProdEntry), Pointer(I));
  end;
  for I := 0 to 7 do
    pthread_join(Threads[I], nil);

  AssertEquals('no worker hit its deadline', 0, LFQFails);
  AssertEquals('all producers finished', OSPROD, LFQProdDone);
  AssertEquals('every value taken', OSTOTAL, LFQTaken);

  { Per-producer order: admission is serialized per producer through
    LFQNext, so LFQNext[P] = OSPER means producer P's values were admitted
    exactly in the order it enqueued them. }
  for P := 0 to OSPROD - 1 do
    AssertEquals('producer admitted in order', OSPER, LFQNext[P]);

  { Unique set: every produced value admitted exactly once. }
  Missed := 0;
  Doubled := 0;
  for I := 0 to OSTOTAL - 1 do
  begin
    if LFQCounts[I] = 0 then
      Missed := Missed + 1
    else if LFQCounts[I] > 1 then
      Doubled := Doubled + 1;
  end;
  AssertEquals('no value lost', 0, Missed);
  AssertEquals('no value duplicated', 0, Doubled);

  LFQQueue.Free();
  LFQQueue := nil;
  AssertEquals('nothing pending', 0, LFQDrain());
end;

{ --- concurrent: the same shape as fibres on a TFiberPool ------------------ }

const
  FPROD = 4;
  FCONS = 4;
  FFPER = 500;
  FFTOTAL = 2000;
  FIBDEADLINE_MS = 60000;

var
  FLFQQueue: TLockFreeQueue<Int>;
  FLFQProdDone: Int32;
  FLFQTaken: Int64;
  FLFQFails: Int32;
  FLFQT0: Int64;
  FLFQNext: array[0..3] of Int64;
  FLFQCounts: array[0..1999] of Int32;

procedure FLFQProd(P: Int);
var
  I, V: Int;
begin
  for I := 0 to FFPER - 1 do
  begin
    V := P * FFPER + I;
    { Unbounded: Enqueue never blocks and the pin holds no park point, so
      no yield is needed on this path. }
    FLFQQueue.Enqueue(V);
  end;
  _AtomicAddInt32(@FLFQProdDone, 1);
end;

procedure FLFQCons;
var
  V, P, S: Int;
  E: Int64;
begin
  while _AtomicAddInt64(@FLFQTaken, 0) < FFTOTAL do
  begin
    if FLFQQueue.TryDequeue(V) then
    begin
      if (V < 0) or (V >= FFTOTAL) then
      begin
        _AtomicAddInt32(@FLFQFails, 1);
        Exit;
      end;
      P := V div FFPER;
      S := V mod FFPER;
      while True do
      begin
        E := _AtomicAddInt64(@FLFQNext[P], 0);
        if E = S then
        begin
          if _AtomicCASPtr(@FLFQNext[P], Pointer(E), Pointer(E + 1)) then
          begin
            FLFQCounts[V] := 1;
            _AtomicAddInt64(@FLFQTaken, 1);
            Break;
          end;
        end
        else if E > S then
        begin
          _AtomicAddInt32(@FLFQFails, 1);
          Break;
        end
        else if (MonotonicNowNs() - FLFQT0) div 1000000 > FIBDEADLINE_MS then
        begin
          _AtomicAddInt32(@FLFQFails, 1);
          Exit;
        end
        else
          FiberYield();
      end;
    end
    else
    begin
      if (MonotonicNowNs() - FLFQT0) div 1000000 > FIBDEADLINE_MS then
      begin
        _AtomicAddInt32(@FLFQFails, 1);
        Exit;
      end;
      { Fibres share workers: yield while spinning so a producer (or a
        consumer holding items) on the same worker can run.  TryDequeue
        itself never parks; the yield is the test's, not the queue's. }
      FiberYield();
    end;
  end;
end;

procedure TLFQueueConcurrentTests.TestConcurrent_Fibers_UniqueSetAndOrder;
var
  FP: TFiberPool;
  I, P, Missed, Doubled: Int;
begin
  AssertEquals('drain leaves nothing', 0, LFQDrain());
  for I := 0 to FFTOTAL - 1 do
    FLFQCounts[I] := 0;
  for P := 0 to FPROD - 1 do
    FLFQNext[P] := 0;
  FLFQQueue := TLockFreeQueue<Int>.Create();
  FLFQProdDone := 0;
  FLFQTaken := 0;
  FLFQFails := 0;
  FLFQT0 := MonotonicNowNs();

  FP := TFiberPool.Create(TThreadPool.Create(4, 0), 0);
  FP.Execute(procedure begin FLFQCons(); end);
  FP.Execute(procedure begin FLFQCons(); end);
  FP.Execute(procedure begin FLFQCons(); end);
  FP.Execute(procedure begin FLFQCons(); end);
  FP.Execute(procedure begin FLFQProd(0); end);
  FP.Execute(procedure begin FLFQProd(1); end);
  FP.Execute(procedure begin FLFQProd(2); end);
  FP.Execute(procedure begin FLFQProd(3); end);
  FP.Shutdown();
  AssertTrue('pool drained before the deadline', FP.AwaitTermination(60000));
  FP := nil;

  AssertEquals('no fibre hit its deadline', 0, FLFQFails);
  AssertEquals('all fibre producers finished', FPROD, FLFQProdDone);
  AssertEquals('every value taken', FFTOTAL, FLFQTaken);

  for P := 0 to FPROD - 1 do
    AssertEquals('producer admitted in order', FFPER, FLFQNext[P]);

  Missed := 0;
  Doubled := 0;
  for I := 0 to FFTOTAL - 1 do
  begin
    if FLFQCounts[I] = 0 then
      Missed := Missed + 1
    else if FLFQCounts[I] > 1 then
      Doubled := Doubled + 1;
  end;
  AssertEquals('no value lost', 0, Missed);
  AssertEquals('no value duplicated', 0, Doubled);

  FLFQQueue.Free();
  FLFQQueue := nil;
  AssertEquals('nothing pending', 0, LFQDrain());
end;

initialization
  RegisterTest(TLFQueueSingleTests);
  RegisterTest(TLFQueueConcurrentTests);

end.
