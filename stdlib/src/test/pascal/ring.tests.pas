{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for TMpmcRing<T> (async.ring, docs/lock-free-design.adoc, [#ring]).

  Single-threaded tests pin FIFO order, full/empty reporting, wrap-around
  across many cycles, capacity rounding, the advisory Count and managed
  payloads (string round-trip; an interface live-count that proves drained
  and freed rings release every reference).

  The concurrent tests run 4 producers and 4 consumers, once on OS threads
  (pthreads) and once as fibres on a TFiberPool: every producer enqueues N
  distinct values, the consumers' union must equal the produced set (no
  loss, no duplication) and each producer's subsequence must stay ordered.
  The ring never blocks, so a broken ring would spin, not hang: every
  worker spin is bounded by a deadline (MonotonicNowNs) that records a
  failure and returns instead of hanging the run or pthread_join.

  NATIVE BACKEND ONLY (spawns pthreads; the ring atomics are lock-prefixed).

  Self-registers via the initialization section. }

unit Ring.Tests;

interface

uses
  blaise.testing, SysUtils, async.errors, async.ring, async.fibers,
  async.executors;

type
  TRingSingleTests = class(TTestCase)
  published
    procedure TestFifo_Order;
    procedure TestFullAndEmpty_Reporting;
    procedure TestWraparound_ManyCycles;
    procedure TestCapacity_RoundsUpToPowerOfTwo;
    procedure TestCapacity_OverMaxRaises;
    procedure TestCount_AdvisoryClamped;
    procedure TestString_RoundTripAcrossWraparound;
    procedure TestManaged_DrainAndFreeReleaseAll;
  end;

  TRingConcurrentTests = class(TTestCase)
  published
    procedure TestConcurrent_OsThreads_UniqueSetAndOrder;
    procedure TestConcurrent_Fibers_UniqueSetAndOrder;
  end;

implementation

uses
  runtime.atomic, runtime.thread;

{ --- single-threaded ------------------------------------------------------ }

procedure TRingSingleTests.TestFifo_Order;
var
  R: TMpmcRing<Int>;
  I: Int;
  V: Int;
begin
  R := TMpmcRing<Int>.Create(8);
  for I := 1 to 8 do
    AssertTrue('enqueue while filling', R.TryEnqueue(I));
  for I := 1 to 8 do
  begin
    AssertTrue('dequeue while draining', R.TryDequeue(V));
    AssertEquals('FIFO order', I, V);
  end;
  AssertFalse('empty after draining', R.TryDequeue(V));
  R.Free();
end;

procedure TRingSingleTests.TestFullAndEmpty_Reporting;
var
  R: TMpmcRing<Int>;
  I: Int;
  V: Int;
begin
  R := TMpmcRing<Int>.Create(4);
  AssertFalse('fresh ring reads empty', R.TryDequeue(V));
  AssertEquals('fresh ring counts zero', 0, R.Count);
  for I := 0 to 3 do
    AssertTrue('enqueue into room', R.TryEnqueue(I));
  AssertFalse('full ring refuses', R.TryEnqueue(99));
  AssertEquals('full ring counts capacity', 4, R.Count);
  for I := 0 to 3 do
  begin
    AssertTrue('dequeue an item', R.TryDequeue(V));
    AssertEquals('value kept', I, V);
  end;
  AssertFalse('drained ring reads empty', R.TryDequeue(V));
  AssertEquals('drained ring counts zero', 0, R.Count);
  R.Free();
end;

procedure TRingSingleTests.TestWraparound_ManyCycles;
var
  R: TMpmcRing<Int>;
  Round, I: Int;
  V: Int;
begin
  { Capacity 4 forces the sequence numbers through many cycles; every cycle
    must hand the slots from producers to consumers and back cleanly. }
  R := TMpmcRing<Int>.Create(4);
  for Round := 0 to 999 do
  begin
    for I := 0 to 3 do
      AssertTrue('enqueue in cycle', R.TryEnqueue(Round * 4 + I));
    for I := 0 to 3 do
    begin
      AssertTrue('dequeue in cycle', R.TryDequeue(V));
      AssertEquals('order kept across wrap', Round * 4 + I, V);
    end;
  end;
  AssertEquals('empty after all cycles', 0, R.Count);
  R.Free();
end;

procedure TRingSingleTests.TestCapacity_RoundsUpToPowerOfTwo;
var
  R: TMpmcRing<Int>;
begin
  R := TMpmcRing<Int>.Create(3);
  AssertEquals('3 rounds to 4', 4, R.Capacity);
  R.Free();
  R := TMpmcRing<Int>.Create(5);
  AssertEquals('5 rounds to 8', 8, R.Capacity);
  R.Free();
  R := TMpmcRing<Int>.Create(8);
  AssertEquals('exact power of two kept', 8, R.Capacity);
  R.Free();
  R := TMpmcRing<Int>.Create(1);
  AssertEquals('below minimum rounds to 2', 2, R.Capacity);
  R.Free();
  R := TMpmcRing<Int>.Create(0);
  AssertEquals('zero rounds to minimum 2', 2, R.Capacity);
  R.Free();
end;

procedure TRingSingleTests.TestCapacity_OverMaxRaises;
var
  R: TMpmcRing<Int>;
  Raised: Boolean;
begin
  Raised := False;
  try
    R := TMpmcRing<Int>.Create(RingMaxCapacity + 1);
    R.Free();
  except
    on E: EConcurrencyError do
      Raised := True;
  end;
  AssertTrue('over-max capacity raises EConcurrencyError', Raised);
end;

procedure TRingSingleTests.TestCount_AdvisoryClamped;
var
  R: TMpmcRing<Int>;
  V: Int;
begin
  R := TMpmcRing<Int>.Create(4);
  AssertEquals('empty', 0, R.Count);
  R.TryEnqueue(1);
  R.TryEnqueue(2);
  AssertEquals('partial', 2, R.Count);
  R.TryEnqueue(3);
  R.TryEnqueue(4);
  AssertEquals('full', 4, R.Count);
  AssertTrue('clamped above by capacity', R.Count <= R.Capacity);
  R.TryDequeue(V);
  AssertEquals('after one take', 3, R.Count);
  AssertTrue('clamped below by zero', R.Count >= 0);
  R.Free();
end;

procedure TRingSingleTests.TestString_RoundTripAcrossWraparound;
var
  R: TMpmcRing<string>;
  Round, I: Int;
  V: string;
begin
  { Managed payloads: every string is a genuine heap allocation (built with
    IntToStr, not a literal), and the ring crosses its wrap point 25 times,
    so a missing retain or an early release would surface as a wrong value
    or a crash here. }
  R := TMpmcRing<string>.Create(8);
  for Round := 0 to 24 do
  begin
    for I := 0 to 7 do
      AssertTrue('enqueue string',
        R.TryEnqueue('s-' + IntToStr(Round * 8 + I)));
    for I := 0 to 7 do
    begin
      AssertTrue('dequeue string', R.TryDequeue(V));
      AssertEquals('string intact across wrap',
        's-' + IntToStr(Round * 8 + I), V);
    end;
  end;
  R.Free();
end;

{ --- managed-value release: interface live count --------------------------- }

type
  { Empty payload interface: its only job is to be reference-counted, so a
    leaked slot shows up as a live instance at the end of the test. }
  IRingProbe = interface
  end;

  TRingProbe = class(IRingProbe)
  public
    constructor Create;
    destructor Destroy; override;
  end;

var
  GProbeLive: Int32;

constructor TRingProbe.Create;
begin
  inherited Create();
  GProbeLive := GProbeLive + 1;
end;

destructor TRingProbe.Destroy;
begin
  GProbeLive := GProbeLive - 1;
  inherited Destroy();
end;

procedure TRingSingleTests.TestManaged_DrainAndFreeReleaseAll;
var
  R: TMpmcRing<IRingProbe>;
  I: Int;
  V: IRingProbe;
begin
  { Drain path: every dequeued value is released by the slot clear plus the
    caller's handoff; nothing may stay retained by the ring. }
  GProbeLive := 0;
  R := TMpmcRing<IRingProbe>.Create(4);
  for I := 0 to 9 do
  begin
    while not R.TryEnqueue(TRingProbe.Create()) do
    begin
      AssertTrue('make room by draining', R.TryDequeue(V));
      V := nil;
    end;
  end;
  while R.TryDequeue(V) do
    V := nil;
  AssertEquals('drained ring retains nothing', 0, GProbeLive);
  R.Free();

  { Destructor path: freeing a non-empty ring must release what is left. }
  GProbeLive := 0;
  R := TMpmcRing<IRingProbe>.Create(4);
  for I := 0 to 3 do
    AssertTrue('fill', R.TryEnqueue(TRingProbe.Create()));
  R.Free();
  AssertEquals('freed ring retains nothing', 0, GProbeLive);
end;

{ --- concurrent: 4 producers + 4 consumers on OS threads ------------------- }

const
  OSPROD = 4;
  OSCONS = 4;
  OSPER = 2000;
  OSTOTAL = 8000;
  OSCAP = 1024;
  OSDEADLINE_MS = 30000;

var
  GRing: TMpmcRing<Int>;
  GProdDone: Int32;
  GTaken: Int64;
  GFails: Int32;
  GT0: Int64;
  { Per-producer admission counter: GNext[P] is the next sequence of
    producer P the consumers will accept.  A dequeued value (P, S) is
    admitted only when GNext[P] = S, via CAS to S+1, so admission per
    producer is exactly 0, 1, 2, ... in order, however the dequeues
    interleave across consumers.  A duplicate delivery sees GNext[P] > S;
    a lost value stalls its successors until the deadline fires. }
  GNext: array[0..3] of Int64;
  GCounts: array[0..7999] of Int32;

{ Producer P enqueues OSPER distinct values P*OSPER+I.  The ring never
  blocks, so a full ring is retried; the deadline turns a stuck ring into a
  recorded failure instead of a hung pthread_join. }
procedure RingProdEntry(Arg: Pointer);
var
  P, I, V: Int;
begin
  P := Int32(Arg);
  for I := 0 to OSPER - 1 do
  begin
    V := P * OSPER + I;
    while not GRing.TryEnqueue(V) do
    begin
      if (MonotonicNowNs() - GT0) div 1000000 > OSDEADLINE_MS then
      begin
        _AtomicAddInt32(@GFails, 1);
        Exit;
      end;
    end;
  end;
  _AtomicAddInt32(@GProdDone, 1);
end;

{ Consumer: take until every produced value is admitted.  An empty ring is
  retried (producers may still be working); only the deadline ends the
  spin.  Admission is serialized per producer through GNext (see above), so
  the admitted sequence of each producer is exactly its enqueue order. }
procedure RingConsEntry(Arg: Pointer);
var
  V, P, S: Int;
  E: Int64;
begin
  while _AtomicAddInt64(@GTaken, 0) < OSTOTAL do
  begin
    if GRing.TryDequeue(V) then
    begin
      if (V < 0) or (V >= OSTOTAL) then
      begin
        _AtomicAddInt32(@GFails, 1);
        Exit;
      end;
      P := V div OSPER;
      S := V mod OSPER;
      while True do
      begin
        E := _AtomicAddInt64(@GNext[P], 0);
        if E = S then
        begin
          if _AtomicCASPtr(@GNext[P], Pointer(E), Pointer(E + 1)) then
          begin
            { Sole admitter of V: the only writer of this count. }
            GCounts[V] := 1;
            _AtomicAddInt64(@GTaken, 1);
            Break;
          end;
        end
        else if E > S then
        begin
          { Already admitted: the ring delivered V twice. }
          _AtomicAddInt32(@GFails, 1);
          Break;
        end
        else if (MonotonicNowNs() - GT0) div 1000000 > OSDEADLINE_MS then
        begin
          { A predecessor never arrived: the ring lost it. }
          _AtomicAddInt32(@GFails, 1);
          Exit;
        end;
      end;
    end
    else if (MonotonicNowNs() - GT0) div 1000000 > OSDEADLINE_MS then
    begin
      _AtomicAddInt32(@GFails, 1);
      Exit;
    end;
  end;
end;

procedure TRingConcurrentTests.TestConcurrent_OsThreads_UniqueSetAndOrder;
var
  Threads: array[0..7] of Int64;
  I, P, Missed, Doubled: Int;
begin
  for I := 0 to OSTOTAL - 1 do
    GCounts[I] := 0;
  for P := 0 to OSPROD - 1 do
    GNext[P] := 0;
  GRing := TMpmcRing<Int>.Create(OSCAP);
  GProdDone := 0;
  GTaken := 0;
  GFails := 0;
  GT0 := MonotonicNowNs();

  { Launch the consumers first so taking races production from the start. }
  for I := 4 to 7 do
  begin
    Threads[I] := 0;
    pthread_create(@Threads[I], nil, Pointer(@RingConsEntry), nil);
  end;
  for I := 0 to 3 do
  begin
    Threads[I] := 0;
    pthread_create(@Threads[I], nil, Pointer(@RingProdEntry), Pointer(I));
  end;
  for I := 0 to 7 do
    pthread_join(Threads[I], nil);

  AssertEquals('no worker hit its deadline', 0, GFails);
  AssertEquals('all producers finished', OSPROD, GProdDone);
  AssertEquals('every value taken', OSTOTAL, GTaken);

  { Per-producer order: admission is serialized per producer through GNext,
    so GNext[P] = OSPER means producer P's values were admitted exactly in
    the order it enqueued them. }
  for P := 0 to OSPROD - 1 do
    AssertEquals('producer admitted in order', OSPER, GNext[P]);

  { Unique set: every produced value admitted exactly once. }
  Missed := 0;
  Doubled := 0;
  for I := 0 to OSTOTAL - 1 do
  begin
    if GCounts[I] = 0 then
      Missed := Missed + 1
    else if GCounts[I] > 1 then
      Doubled := Doubled + 1;
  end;
  AssertEquals('no value lost', 0, Missed);
  AssertEquals('no value duplicated', 0, Doubled);

  GRing.Free();
  GRing := nil;
end;

{ --- concurrent: the same shape as fibres on a TFiberPool ------------------ }

const
  FPROD = 4;
  FCONS = 4;
  FFPER = 500;
  FFTOTAL = 2000;
  FFCAP = 256;
  FIBDEADLINE_MS = 30000;

var
  FRing: TMpmcRing<Int>;
  FProdDone: Int32;
  FTaken: Int64;
  FFails: Int32;
  FT0: Int64;
  FNext: array[0..3] of Int64;
  FCounts: array[0..1999] of Int32;

procedure FibProd(P: Int);
var
  I, V: Int;
begin
  for I := 0 to FFPER - 1 do
  begin
    V := P * FFPER + I;
    while not FRing.TryEnqueue(V) do
    begin
      if (MonotonicNowNs() - FT0) div 1000000 > FIBDEADLINE_MS then
      begin
        _AtomicAddInt32(@FFails, 1);
        Exit;
      end;
      { Fibres share workers: yield while spinning so a producer (or a
        consumer holding room) on the same worker can run.  TryEnqueue
        itself never parks; the yield is the test's, not the ring's. }
      FiberYield();
    end;
  end;
  _AtomicAddInt32(@FProdDone, 1);
end;

procedure FibCons;
var
  V, P, S: Int;
  E: Int64;
begin
  while _AtomicAddInt64(@FTaken, 0) < FFTOTAL do
  begin
    if FRing.TryDequeue(V) then
    begin
      if (V < 0) or (V >= FFTOTAL) then
      begin
        _AtomicAddInt32(@FFails, 1);
        Exit;
      end;
      P := V div FFPER;
      S := V mod FFPER;
      while True do
      begin
        E := _AtomicAddInt64(@FNext[P], 0);
        if E = S then
        begin
          if _AtomicCASPtr(@FNext[P], Pointer(E), Pointer(E + 1)) then
          begin
            FCounts[V] := 1;
            _AtomicAddInt64(@FTaken, 1);
            Break;
          end;
        end
        else if E > S then
        begin
          _AtomicAddInt32(@FFails, 1);
          Break;
        end
        else if (MonotonicNowNs() - FT0) div 1000000 > FIBDEADLINE_MS then
        begin
          _AtomicAddInt32(@FFails, 1);
          Exit;
        end
        else
          FiberYield();
      end;
    end
    else
    begin
      if (MonotonicNowNs() - FT0) div 1000000 > FIBDEADLINE_MS then
      begin
        _AtomicAddInt32(@FFails, 1);
        Exit;
      end;
      FiberYield();
    end;
  end;
end;

procedure TRingConcurrentTests.TestConcurrent_Fibers_UniqueSetAndOrder;
var
  FP: TFiberPool;
  I, P, Missed, Doubled: Int;
begin
  for I := 0 to FFTOTAL - 1 do
    FCounts[I] := 0;
  for P := 0 to FPROD - 1 do
    FNext[P] := 0;
  FRing := TMpmcRing<Int>.Create(FFCAP);
  FProdDone := 0;
  FTaken := 0;
  FFails := 0;
  FT0 := MonotonicNowNs();

  FP := TFiberPool.Create(TThreadPool.Create(4, 0), 0);
  FP.Execute(procedure begin FibCons(); end);
  FP.Execute(procedure begin FibCons(); end);
  FP.Execute(procedure begin FibCons(); end);
  FP.Execute(procedure begin FibCons(); end);
  FP.Execute(procedure begin FibProd(0); end);
  FP.Execute(procedure begin FibProd(1); end);
  FP.Execute(procedure begin FibProd(2); end);
  FP.Execute(procedure begin FibProd(3); end);
  FP.Shutdown();
  AssertTrue('pool drained before the deadline', FP.AwaitTermination(30000));
  FP := nil;

  AssertEquals('no fibre hit its deadline', 0, FFails);
  AssertEquals('all fibre producers finished', FPROD, FProdDone);
  AssertEquals('every value taken', FFTOTAL, FTaken);

  for P := 0 to FPROD - 1 do
    AssertEquals('producer admitted in order', FFPER, FNext[P]);

  Missed := 0;
  Doubled := 0;
  for I := 0 to FFTOTAL - 1 do
  begin
    if FCounts[I] = 0 then
      Missed := Missed + 1
    else if FCounts[I] > 1 then
      Doubled := Doubled + 1;
  end;
  AssertEquals('no value lost', 0, Missed);
  AssertEquals('no value duplicated', 0, Doubled);

  FRing.Free();
  FRing := nil;
end;

initialization
  RegisterTest(TRingSingleTests);
  RegisterTest(TRingConcurrentTests);

end.
