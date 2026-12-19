{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Soak tests for the lock-free collections (lane G, card G6, soak agent).

  Each structure (TMpmcRing<T>, TLockFreeQueue<T>,
  TLockFreeBlockingQueue<T>, TLockFreeDictionary<K, V>) runs under 8 OS
  threads (pthreads) and on a TFiberPool of 8 fibres, for a fixed operation
  count, with an explicit deadline that fails the test instead of hanging
  the run or pthread_join.  Only ephemeral resources are used: in-memory
  structures, no files, no sockets, no fixed ports.

  The whole unit is gated on the BLAISE_SOAK environment variable: every
  test starts with SoakGate, which calls Ignore when BLAISE_SOAK is unset,
  so the normal suite stays fast and the soak runs only under
  tools/soak-lockfree.sh (which exports BLAISE_SOAK=1 and loops each suite
  under `timeout`, 20 iterations on the Linux host).

  KNOWN OPEN ITEM (G6b conservation-loss note): rzbox runs of
  TLFBlockingQueueTests.TestConservation_BothQueues intermittently take
  799/800 with no hang, and a 30x instrumented loop is running on rzbox.
  A soak conservation mismatch here (taken <> put, every value accounted
  for at most once, no hang) must be cross-checked against that item, not
  treated as a new failure: the failure messages below print the put and
  taken counts so the two signatures can be compared.

  NATIVE BACKEND ONLY (spawns pthreads).  Self-registers via the
  initialization section. }

unit LockFreeSoak.Tests;

interface

uses
  blaise.testing, SysUtils, async.errors, async.ring, async.lfqueue,
  async.collections, async.lfdict, async.fibers, async.executors,
  generics.collections;

type
  TSoakRingTests = class(TTestCase)
  published
    procedure TestSoak_OsThreads;
    procedure TestSoak_Fibers;
  end;

  TSoakQueueTests = class(TTestCase)
  published
    procedure TestSoak_OsThreads;
    procedure TestSoak_Fibers;
  end;

  TSoakBlockingQueueTests = class(TTestCase)
  published
    procedure TestSoak_OsThreads;
    procedure TestSoak_Fibers;
  end;

  TSoakDictTests = class(TTestCase)
  published
    procedure TestSoak_OsThreads;
    procedure TestSoak_Fibers;
  end;

implementation

uses
  async.reclaim, runtime.atomic, runtime.thread;

const
  SOAK_DEADLINE_MS = 60000;
  SOAK_WAIT_MS = 10000;

{ True when the soak should run: BLAISE_SOAK is set in the environment.
  Each test calls this first and Ignores when False, so the normal suite
  stays fast (the Ignore idiom is copied from filesystem.tests.pas). }
function SoakEnabled: Boolean;
begin
  Result := GetEnvironmentVariable('BLAISE_SOAK') <> '';
end;

function SoakExpired(AT0: Int64): Boolean;
begin
  Result := (MonotonicNowNs() - AT0) div 1000000 > SOAK_DEADLINE_MS;
end;

{ Drain retired-but-unfreed epoch nodes, bounded; returns what is left. }
function SoakDrain: Int64;
var
  I: Int;
begin
  I := 0;
  Result := EpochPendingCount();
  while (Result > 0) and (I < 100) do
  begin
    EpochCollect();
    Result := EpochPendingCount();
    I := I + 1;
  end;
end;

{ --- ring soak: 4 producers + 4 consumers, OS threads ---------------------- }

var
  SRing: TMpmcRing<Int>;
  SRProdDone: Int32;
  SRTaken: Int64;
  SRFails: Int32;
  SRT0: Int64;
  { Per-producer admission counter: SRNext[P] is the next sequence of
    producer P the consumers will accept.  A dequeued value (P, S) is
    admitted only when SRNext[P] = S, via CAS to S+1, so admission per
    producer is exactly 0, 1, 2, ... in order, however the dequeues
    interleave across consumers.  Copied from ring.tests.pas. }
  SRNext: array[0..3] of Int64;
  SRCounts: array[0..19999] of Int32;

procedure SRingProdEntry(Arg: Pointer);
var
  P, I, V: Int;
begin
  P := Int32(Arg);
  for I := 0 to 4999 do
  begin
    V := P * 5000 + I;
    while not SRing.TryEnqueue(V) do
    begin
      if SoakExpired(SRT0) then
      begin
        _AtomicAddInt32(@SRFails, 1);
        Exit;
      end;
    end;
  end;
  _AtomicAddInt32(@SRProdDone, 1);
end;

procedure SRingConsEntry(Arg: Pointer);
var
  V, P, S: Int;
  E: Int64;
begin
  while _AtomicAddInt64(@SRTaken, 0) < 20000 do
  begin
    if SRing.TryDequeue(V) then
    begin
      if (V < 0) or (V >= 20000) then
      begin
        _AtomicAddInt32(@SRFails, 1);
        Exit;
      end;
      P := V div 5000;
      S := V mod 5000;
      while True do
      begin
        E := _AtomicAddInt64(@SRNext[P], 0);
        if E = S then
        begin
          if _AtomicCASPtr(@SRNext[P], Pointer(E), Pointer(E + 1)) then
          begin
            SRCounts[V] := 1;
            _AtomicAddInt64(@SRTaken, 1);
            Break;
          end;
        end
        else if E > S then
        begin
          _AtomicAddInt32(@SRFails, 1);
          Break;
        end
        else if SoakExpired(SRT0) then
        begin
          _AtomicAddInt32(@SRFails, 1);
          Exit;
        end;
      end;
    end
    else if SoakExpired(SRT0) then
    begin
      _AtomicAddInt32(@SRFails, 1);
      Exit;
    end;
  end;
end;

procedure TSoakRingTests.TestSoak_OsThreads;
var
  Threads: array[0..7] of Int64;
  I, P, Missed, Doubled: Int;
begin
  if not SoakEnabled() then begin Ignore('soak: set BLAISE_SOAK=1 to run'); Exit; end;
  for I := 0 to 19999 do
    SRCounts[I] := 0;
  for P := 0 to 3 do
    SRNext[P] := 0;
  SRing := TMpmcRing<Int>.Create(1024);
  SRProdDone := 0;
  SRTaken := 0;
  SRFails := 0;
  SRT0 := MonotonicNowNs();

  for I := 4 to 7 do
  begin
    Threads[I] := 0;
    pthread_create(@Threads[I], nil, Pointer(@SRingConsEntry), nil);
  end;
  for I := 0 to 3 do
  begin
    Threads[I] := 0;
    pthread_create(@Threads[I], nil, Pointer(@SRingProdEntry), Pointer(I));
  end;
  for I := 0 to 7 do
    pthread_join(Threads[I], nil);

  AssertEquals('no worker hit its deadline', 0, SRFails);
  AssertEquals('all producers finished', 4, SRProdDone);
  AssertEquals('every value taken', 20000, SRTaken);
  for P := 0 to 3 do
    AssertEquals('producer admitted in order', 5000, SRNext[P]);
  Missed := 0;
  Doubled := 0;
  for I := 0 to 19999 do
  begin
    if SRCounts[I] = 0 then
      Missed := Missed + 1
    else if SRCounts[I] > 1 then
      Doubled := Doubled + 1;
  end;
  AssertEquals('no value lost', 0, Missed);
  AssertEquals('no value duplicated', 0, Doubled);
  SRing.Free();
  SRing := nil;
end;

{ --- ring soak: the same shape as fibres on a TFiberPool of 8 ------------- }

var
  FRing: TMpmcRing<Int>;
  FRProdDone: Int32;
  FRTaken: Int64;
  FRFails: Int32;
  FRT0: Int64;
  FRNext: array[0..3] of Int64;
  FRCounts: array[0..7999] of Int32;

procedure FRingProd(P: Int);
var
  I, V: Int;
begin
  for I := 0 to 1999 do
  begin
    V := P * 2000 + I;
    while not FRing.TryEnqueue(V) do
    begin
      if SoakExpired(FRT0) then
      begin
        _AtomicAddInt32(@FRFails, 1);
        Exit;
      end;
      { Fibres share workers: yield while spinning so a producer (or a
        consumer holding room) on the same worker can run.  TryEnqueue
        itself never parks; the yield is the test's, not the ring's. }
      FiberYield();
    end;
  end;
  _AtomicAddInt32(@FRProdDone, 1);
end;

procedure FRingCons;
var
  V, P, S: Int;
  E: Int64;
begin
  while _AtomicAddInt64(@FRTaken, 0) < 8000 do
  begin
    if FRing.TryDequeue(V) then
    begin
      if (V < 0) or (V >= 8000) then
      begin
        _AtomicAddInt32(@FRFails, 1);
        Exit;
      end;
      P := V div 2000;
      S := V mod 2000;
      while True do
      begin
        E := _AtomicAddInt64(@FRNext[P], 0);
        if E = S then
        begin
          if _AtomicCASPtr(@FRNext[P], Pointer(E), Pointer(E + 1)) then
          begin
            FRCounts[V] := 1;
            _AtomicAddInt64(@FRTaken, 1);
            Break;
          end;
        end
        else if E > S then
        begin
          _AtomicAddInt32(@FRFails, 1);
          Break;
        end
        else if SoakExpired(FRT0) then
        begin
          _AtomicAddInt32(@FRFails, 1);
          Exit;
        end
        else
          FiberYield();
      end;
    end
    else
    begin
      if SoakExpired(FRT0) then
      begin
        _AtomicAddInt32(@FRFails, 1);
        Exit;
      end;
      FiberYield();
    end;
  end;
end;

procedure TSoakRingTests.TestSoak_Fibers;
var
  FP: TFiberPool;
  I, P, Missed, Doubled: Int;
begin
  if not SoakEnabled() then begin Ignore('soak: set BLAISE_SOAK=1 to run'); Exit; end;
  for I := 0 to 7999 do
    FRCounts[I] := 0;
  for P := 0 to 3 do
    FRNext[P] := 0;
  FRing := TMpmcRing<Int>.Create(256);
  FRProdDone := 0;
  FRTaken := 0;
  FRFails := 0;
  FRT0 := MonotonicNowNs();

  FP := TFiberPool.Create(TThreadPool.Create(4, 0), 0);
  FP.Execute(procedure begin FRingCons(); end);
  FP.Execute(procedure begin FRingCons(); end);
  FP.Execute(procedure begin FRingCons(); end);
  FP.Execute(procedure begin FRingCons(); end);
  FP.Execute(procedure begin FRingProd(0); end);
  FP.Execute(procedure begin FRingProd(1); end);
  FP.Execute(procedure begin FRingProd(2); end);
  FP.Execute(procedure begin FRingProd(3); end);
  FP.Shutdown();
  AssertTrue('pool drained before the deadline', FP.AwaitTermination(60000));
  FP := nil;

  AssertEquals('no fibre hit its deadline', 0, FRFails);
  AssertEquals('all fibre producers finished', 4, FRProdDone);
  AssertEquals('every value taken', 8000, FRTaken);
  for P := 0 to 3 do
    AssertEquals('producer admitted in order', 2000, FRNext[P]);
  Missed := 0;
  Doubled := 0;
  for I := 0 to 7999 do
  begin
    if FRCounts[I] = 0 then
      Missed := Missed + 1
    else if FRCounts[I] > 1 then
      Doubled := Doubled + 1;
  end;
  AssertEquals('no value lost', 0, Missed);
  AssertEquals('no value duplicated', 0, Doubled);
  FRing.Free();
  FRing := nil;
end;

{ --- MS-queue soak: 4 producers + 4 consumers, OS threads ------------------ }

var
  SQue: TLockFreeQueue<Int>;
  SQProdDone: Int32;
  SQTaken: Int64;
  SQFails: Int32;
  SQT0: Int64;
  SQNext: array[0..3] of Int64;
  SQCounts: array[0..19999] of Int32;

procedure SQueProdEntry(Arg: Pointer);
var
  P, I: Int;
begin
  P := Int32(Arg);
  for I := 0 to 4999 do
    SQue.Enqueue(P * 5000 + I);
  _AtomicAddInt32(@SQProdDone, 1);
end;

procedure SQueConsEntry(Arg: Pointer);
var
  V, P, S: Int;
  E: Int64;
begin
  while _AtomicAddInt64(@SQTaken, 0) < 20000 do
  begin
    if SQue.TryDequeue(V) then
    begin
      if (V < 0) or (V >= 20000) then
      begin
        _AtomicAddInt32(@SQFails, 1);
        Exit;
      end;
      P := V div 5000;
      S := V mod 5000;
      while True do
      begin
        E := _AtomicAddInt64(@SQNext[P], 0);
        if E = S then
        begin
          if _AtomicCASPtr(@SQNext[P], Pointer(E), Pointer(E + 1)) then
          begin
            SQCounts[V] := 1;
            _AtomicAddInt64(@SQTaken, 1);
            Break;
          end;
        end
        else if E > S then
        begin
          _AtomicAddInt32(@SQFails, 1);
          Break;
        end
        else if SoakExpired(SQT0) then
        begin
          _AtomicAddInt32(@SQFails, 1);
          Exit;
        end;
      end;
    end
    else if SoakExpired(SQT0) then
    begin
      _AtomicAddInt32(@SQFails, 1);
      Exit;
    end;
  end;
end;

procedure TSoakQueueTests.TestSoak_OsThreads;
var
  Threads: array[0..7] of Int64;
  I, P, Missed, Doubled: Int;
begin
  if not SoakEnabled() then begin Ignore('soak: set BLAISE_SOAK=1 to run'); Exit; end;
  AssertEquals('drain leaves nothing', 0, SoakDrain());
  for I := 0 to 19999 do
    SQCounts[I] := 0;
  for P := 0 to 3 do
    SQNext[P] := 0;
  SQue := TLockFreeQueue<Int>.Create();
  SQProdDone := 0;
  SQTaken := 0;
  SQFails := 0;
  SQT0 := MonotonicNowNs();

  for I := 4 to 7 do
  begin
    Threads[I] := 0;
    pthread_create(@Threads[I], nil, Pointer(@SQueConsEntry), nil);
  end;
  for I := 0 to 3 do
  begin
    Threads[I] := 0;
    pthread_create(@Threads[I], nil, Pointer(@SQueProdEntry), Pointer(I));
  end;
  for I := 0 to 7 do
    pthread_join(Threads[I], nil);

  AssertEquals('no worker hit its deadline', 0, SQFails);
  AssertEquals('all producers finished', 4, SQProdDone);
  AssertEquals('every value taken', 20000, SQTaken);
  for P := 0 to 3 do
    AssertEquals('producer admitted in order', 5000, SQNext[P]);
  Missed := 0;
  Doubled := 0;
  for I := 0 to 19999 do
  begin
    if SQCounts[I] = 0 then
      Missed := Missed + 1
    else if SQCounts[I] > 1 then
      Doubled := Doubled + 1;
  end;
  AssertEquals('no value lost', 0, Missed);
  AssertEquals('no value duplicated', 0, Doubled);
  SQue.Free();
  SQue := nil;
  AssertEquals('nothing retired-but-unfreed', 0, SoakDrain());
end;

{ --- MS-queue soak: the same shape as fibres on a TFiberPool of 8 --------- }

var
  FQue: TLockFreeQueue<Int>;
  FQProdDone: Int32;
  FQTaken: Int64;
  FQFails: Int32;
  FQT0: Int64;
  FQNext: array[0..3] of Int64;
  FQCounts: array[0..7999] of Int32;

procedure FQueProd(P: Int);
var
  I: Int;
begin
  for I := 0 to 1999 do
    FQue.Enqueue(P * 2000 + I);
  _AtomicAddInt32(@FQProdDone, 1);
end;

procedure FQueCons;
var
  V, P, S: Int;
  E: Int64;
begin
  while _AtomicAddInt64(@FQTaken, 0) < 8000 do
  begin
    if FQue.TryDequeue(V) then
    begin
      if (V < 0) or (V >= 8000) then
      begin
        _AtomicAddInt32(@FQFails, 1);
        Exit;
      end;
      P := V div 2000;
      S := V mod 2000;
      while True do
      begin
        E := _AtomicAddInt64(@FQNext[P], 0);
        if E = S then
        begin
          if _AtomicCASPtr(@FQNext[P], Pointer(E), Pointer(E + 1)) then
          begin
            FQCounts[V] := 1;
            _AtomicAddInt64(@FQTaken, 1);
            Break;
          end;
        end
        else if E > S then
        begin
          _AtomicAddInt32(@FQFails, 1);
          Break;
        end
        else if SoakExpired(FQT0) then
        begin
          _AtomicAddInt32(@FQFails, 1);
          Exit;
        end
        else
          FiberYield();
      end;
    end
    else
    begin
      if SoakExpired(FQT0) then
      begin
        _AtomicAddInt32(@FQFails, 1);
        Exit;
      end;
      FiberYield();
    end;
  end;
end;

procedure TSoakQueueTests.TestSoak_Fibers;
var
  FP: TFiberPool;
  I, P, Missed, Doubled: Int;
begin
  if not SoakEnabled() then begin Ignore('soak: set BLAISE_SOAK=1 to run'); Exit; end;
  AssertEquals('drain leaves nothing', 0, SoakDrain());
  for I := 0 to 7999 do
    FQCounts[I] := 0;
  for P := 0 to 3 do
    FQNext[P] := 0;
  FQue := TLockFreeQueue<Int>.Create();
  FQProdDone := 0;
  FQTaken := 0;
  FQFails := 0;
  FQT0 := MonotonicNowNs();

  FP := TFiberPool.Create(TThreadPool.Create(4, 0), 0);
  FP.Execute(procedure begin FQueCons(); end);
  FP.Execute(procedure begin FQueCons(); end);
  FP.Execute(procedure begin FQueCons(); end);
  FP.Execute(procedure begin FQueCons(); end);
  FP.Execute(procedure begin FQueProd(0); end);
  FP.Execute(procedure begin FQueProd(1); end);
  FP.Execute(procedure begin FQueProd(2); end);
  FP.Execute(procedure begin FQueProd(3); end);
  FP.Shutdown();
  AssertTrue('pool drained before the deadline', FP.AwaitTermination(60000));
  FP := nil;

  AssertEquals('no fibre hit its deadline', 0, FQFails);
  AssertEquals('all fibre producers finished', 4, FQProdDone);
  AssertEquals('every value taken', 8000, FQTaken);
  for P := 0 to 3 do
    AssertEquals('producer admitted in order', 2000, FQNext[P]);
  Missed := 0;
  Doubled := 0;
  for I := 0 to 7999 do
  begin
    if FQCounts[I] = 0 then
      Missed := Missed + 1
    else if FQCounts[I] > 1 then
      Doubled := Doubled + 1;
  end;
  AssertEquals('no value lost', 0, Missed);
  AssertEquals('no value duplicated', 0, Doubled);
  FQue.Free();
  FQue := nil;
  AssertEquals('nothing retired-but-unfreed', 0, SoakDrain());
end;

{ --- blocking-queue soak: 4 producers + 4 consumers, OS threads ----------- }

var
  SBQ: TLockFreeBlockingQueue<Int>;
  SBFails: Int32;
  SBTaken: Int32;
  SBPut: Int32;
  SBProdDone: Int32;
  SBSeen: array[0..1999] of Int32;

procedure SBQProdEntry(Arg: Pointer);
var
  I, P, Old: Int;
begin
  P := Int32(Arg);
  for I := 0 to 499 do
  begin
    if SBQ.PutWithin(P * 500 + I, SOAK_WAIT_MS) then
      _AtomicAddInt32(@SBPut, 1)
    else
    begin
      _AtomicAddInt32(@SBFails, 1);
      Exit;
    end;
  end;
  Old := _AtomicAddInt32(@SBProdDone, 1);
  if Old = 3 then
    SBQ.Close();
end;

procedure SBQConsEntry(Arg: Pointer);
var
  V: Int;
begin
  while SBQ.TakeWithin(SOAK_WAIT_MS, V) do
  begin
    if (V < 0) or (V >= 2000) then
    begin
      _AtomicAddInt32(@SBFails, 1);
      Exit;
    end;
    _AtomicAddInt32(@SBSeen[V], 1);
    _AtomicAddInt32(@SBTaken, 1);
  end;
  if not SBQ.Closed then
    _AtomicAddInt32(@SBFails, 1);
end;

procedure TSoakBlockingQueueTests.TestSoak_OsThreads;
var
  Threads: array[0..7] of Int64;
  I, Bad: Int;
begin
  if not SoakEnabled() then begin Ignore('soak: set BLAISE_SOAK=1 to run'); Exit; end;
  SBQ := TLockFreeBlockingQueue<Int>.Create(64);
  SBFails := 0;
  SBTaken := 0;
  SBPut := 0;
  SBProdDone := 0;
  for I := 0 to 1999 do
    SBSeen[I] := 0;
  for I := 0 to 7 do
    Threads[I] := 0;

  for I := 4 to 7 do
    pthread_create(@Threads[I], nil, Pointer(@SBQConsEntry), nil);
  for I := 0 to 3 do
    pthread_create(@Threads[I], nil, Pointer(@SBQProdEntry), Pointer(I));
  for I := 0 to 7 do
    pthread_join(Threads[I], nil);

  AssertEquals('no worker expectation failed', 0, SBFails);
  AssertEquals('every value put was taken (put=2000 taken='
    + IntToStr(SBTaken) + '; cross-check G6b 799/800 note)', 2000, SBTaken);
  Bad := 0;
  for I := 0 to 1999 do
    if SBSeen[I] <> 1 then
      Bad := Bad + 1;
  AssertEquals('every value taken exactly once', 0, Bad);
  AssertEquals('queue empty at the end', 0, SBQ.Count);
  SBQ.Free();
  SBQ := nil;
end;

{ --- blocking-queue soak: 4 producers + 4 consumers as TFiberPool fibres --- }

var
  FBQ: TLockFreeBlockingQueue<Int>;
  FBFails: Int32;
  FBTaken: Int32;
  FBPut: Int32;
  FBProdDone: Int32;
  FBSeen: array[0..999] of Int32;

procedure FBQProd(P: Int);
var
  I, Old: Int;
begin
  for I := 0 to 249 do
  begin
    if FBQ.PutWithin(P * 250 + I, SOAK_WAIT_MS) then
      _AtomicAddInt32(@FBPut, 1)
    else
    begin
      _AtomicAddInt32(@FBFails, 1);
      Exit;
    end;
  end;
  Old := _AtomicAddInt32(@FBProdDone, 1);
  if Old = 3 then
    FBQ.Close();
end;

procedure FBQCons;
var
  V: Int;
begin
  while FBQ.TakeWithin(SOAK_WAIT_MS, V) do
  begin
    if (V < 0) or (V >= 1000) then
    begin
      _AtomicAddInt32(@FBFails, 1);
      Exit;
    end;
    _AtomicAddInt32(@FBSeen[V], 1);
    _AtomicAddInt32(@FBTaken, 1);
  end;
  if not FBQ.Closed then
    _AtomicAddInt32(@FBFails, 1);
end;

procedure TSoakBlockingQueueTests.TestSoak_Fibers;
var
  FP: TFiberPool;
  I, Bad: Int;
begin
  if not SoakEnabled() then begin Ignore('soak: set BLAISE_SOAK=1 to run'); Exit; end;
  FBQ := TLockFreeBlockingQueue<Int>.Create(64);
  FBFails := 0;
  FBTaken := 0;
  FBPut := 0;
  FBProdDone := 0;
  for I := 0 to 999 do
    FBSeen[I] := 0;

  FP := TFiberPool.Create(TThreadPool.Create(4, 0), 0);
  FP.Execute(procedure begin FBQCons(); end);
  FP.Execute(procedure begin FBQCons(); end);
  FP.Execute(procedure begin FBQCons(); end);
  FP.Execute(procedure begin FBQCons(); end);
  FP.Execute(procedure begin FBQProd(0); end);
  FP.Execute(procedure begin FBQProd(1); end);
  FP.Execute(procedure begin FBQProd(2); end);
  FP.Execute(procedure begin FBQProd(3); end);
  FP.Shutdown();
  AssertTrue('pool drained before the deadline', FP.AwaitTermination(60000));
  FP := nil;

  AssertEquals('no fibre expectation failed', 0, FBFails);
  AssertEquals('every value put was taken (put=1000 taken='
    + IntToStr(FBTaken) + '; cross-check G6b 799/800 note)', 1000, FBTaken);
  Bad := 0;
  for I := 0 to 999 do
    if FBSeen[I] <> 1 then
      Bad := Bad + 1;
  AssertEquals('every value taken exactly once', 0, Bad);
  AssertEquals('queue empty at the end', 0, FBQ.Count);
  FBQ.Free();
  FBQ := nil;
end;

{ --- dictionary soak: 8 workers, OS threads ------------------------------- }

type
  TSoakIntCmp = class(IEqualityComparer<Int>)
  public
    function Equals(A, B: Int): Boolean;
    function GetHashCode(Value: Int): Int32;
  end;

function TSoakIntCmp.Equals(A, B: Int): Boolean;
begin
  Result := A = B;
end;

function TSoakIntCmp.GetHashCode(Value: Int): Int32;
begin
  Result := Int32(Value);
end;

const
  SD_PER = 500;                 { disjoint keys per worker }
  SD_KEYS = 4000;               { 8 workers * SD_PER }
  SD_SHARED = 8;                { shared keys under a replace storm }
  SD_SHARED_BASE = 1000000;
  SD_ROUNDS = 500;              { replace rounds per worker per storm }

var
  SDict: TLockFreeDictionary<Int, Int>;
  SDFails: Int32;
  SDWins: Int32;
  SDT0: Int64;

{ Worker W inserts its disjoint range, then hammers the shared keys with
  read-then-TryReplace rounds.  Every spin is bounded by the soak
  deadline; a stuck CAS loop records a failure instead of hanging join. }
procedure SDictWorkerEntry(Arg: Pointer);
var
  W, I, R, K, Cur: Int;
begin
  W := Int32(Arg);
  for I := 0 to SD_PER - 1 do
  begin
    if SoakExpired(SDT0) then
    begin
      _AtomicAddInt32(@SDFails, 1);
      Exit;
    end;
    if not SDict.PutIfAbsent(W * SD_PER + I, W * SD_PER + I) then
    begin
      _AtomicAddInt32(@SDFails, 1);
      Exit;
    end;
  end;
  for R := 0 to SD_ROUNDS - 1 do
  begin
    K := SD_SHARED_BASE + ((W + R) mod SD_SHARED);
    while True do
    begin
      if SoakExpired(SDT0) then
      begin
        _AtomicAddInt32(@SDFails, 1);
        Exit;
      end;
      if not SDict.TryGet(K, Cur) then
      begin
        _AtomicAddInt32(@SDFails, 1);
        Exit;
      end;
      if SDict.TryReplace(K, Cur, W) then
        Break;
    end;
    _AtomicAddInt32(@SDWins, 1);
  end;
end;

procedure TSoakDictTests.TestSoak_OsThreads;
var
  Threads: array[0..7] of Int64;
  I, W, V: Int;
begin
  if not SoakEnabled() then begin Ignore('soak: set BLAISE_SOAK=1 to run'); Exit; end;
  AssertEquals('drain leaves nothing', 0, SoakDrain());
  SDict := TLockFreeDictionary<Int, Int>.Create(TSoakIntCmp.Create());
  for I := 0 to SD_SHARED - 1 do
    SDict.SetItem(SD_SHARED_BASE + I, 0);
  SDFails := 0;
  SDWins := 0;
  SDT0 := MonotonicNowNs();

  for I := 0 to 7 do
  begin
    Threads[I] := 0;
    pthread_create(@Threads[I], nil, Pointer(@SDictWorkerEntry), Pointer(I));
  end;
  for I := 0 to 7 do
    pthread_join(Threads[I], nil);

  AssertEquals('no worker hit its deadline', 0, SDFails);
  AssertEquals('every replace round landed', 8 * SD_ROUNDS, SDWins);
  for W := 0 to 7 do
    for I := 0 to SD_PER - 1 do
    begin
      AssertTrue('owned key present', SDict.TryGet(W * SD_PER + I, V));
      AssertEquals('owned key kept its value', W * SD_PER + I, V);
    end;
  for I := 0 to SD_SHARED - 1 do
  begin
    AssertTrue('shared key present', SDict.TryGet(SD_SHARED_BASE + I, V));
    AssertTrue('shared value is a worker id',
      (V >= 0) and (V <= 7));
  end;
  AssertEquals('count exact when quiescent', SD_KEYS + SD_SHARED,
    SDict.Count);
  SDict.Free();
  SDict := nil;
  AssertEquals('nothing retired-but-unfreed', 0, SoakDrain());
end;

{ --- dictionary soak: 8 workers as TFiberPool fibres ---------------------- }

var
  FDict: TLockFreeDictionary<Int, Int>;
  FDFails: Int32;
  FDWins: Int32;
  FDT0: Int64;

procedure FDictWorker(W: Int);
var
  I, R, K, Cur: Int;
begin
  for I := 0 to SD_PER - 1 do
  begin
    if SoakExpired(FDT0) then
    begin
      _AtomicAddInt32(@FDFails, 1);
      Exit;
    end;
    if not FDict.PutIfAbsent(W * SD_PER + I, W * SD_PER + I) then
    begin
      _AtomicAddInt32(@FDFails, 1);
      Exit;
    end;
    if (I mod 64) = 0 then
      FiberYield();
  end;
  for R := 0 to SD_ROUNDS - 1 do
  begin
    K := SD_SHARED_BASE + ((W + R) mod SD_SHARED);
    while True do
    begin
      if not FDict.TryGet(K, Cur) then
      begin
        _AtomicAddInt32(@FDFails, 1);
        Exit;
      end;
      if FDict.TryReplace(K, Cur, W) then
        Break;
      if SoakExpired(FDT0) then
      begin
        _AtomicAddInt32(@FDFails, 1);
        Exit;
      end;
      FiberYield();
    end;
    _AtomicAddInt32(@FDWins, 1);
  end;
end;

procedure TSoakDictTests.TestSoak_Fibers;
var
  FP: TFiberPool;
  I, W, V: Int;
begin
  if not SoakEnabled() then begin Ignore('soak: set BLAISE_SOAK=1 to run'); Exit; end;
  AssertEquals('drain leaves nothing', 0, SoakDrain());
  FDict := TLockFreeDictionary<Int, Int>.Create(TSoakIntCmp.Create());
  for I := 0 to SD_SHARED - 1 do
    FDict.SetItem(SD_SHARED_BASE + I, 0);
  FDFails := 0;
  FDWins := 0;
  FDT0 := MonotonicNowNs();

  FP := TFiberPool.Create(TThreadPool.Create(4, 0), 0);
  FP.Execute(procedure begin FDictWorker(0); end);
  FP.Execute(procedure begin FDictWorker(1); end);
  FP.Execute(procedure begin FDictWorker(2); end);
  FP.Execute(procedure begin FDictWorker(3); end);
  FP.Execute(procedure begin FDictWorker(4); end);
  FP.Execute(procedure begin FDictWorker(5); end);
  FP.Execute(procedure begin FDictWorker(6); end);
  FP.Execute(procedure begin FDictWorker(7); end);
  FP.Shutdown();
  AssertTrue('pool drained before the deadline', FP.AwaitTermination(60000));
  FP := nil;

  AssertEquals('no fibre hit its deadline', 0, FDFails);
  AssertEquals('every replace round landed', 8 * SD_ROUNDS, FDWins);
  for W := 0 to 7 do
    for I := 0 to SD_PER - 1 do
    begin
      AssertTrue('owned key present', FDict.TryGet(W * SD_PER + I, V));
      AssertEquals('owned key kept its value', W * SD_PER + I, V);
    end;
  for I := 0 to SD_SHARED - 1 do
  begin
    AssertTrue('shared key present', FDict.TryGet(SD_SHARED_BASE + I, V));
    AssertTrue('shared value is a worker id',
      (V >= 0) and (V <= 7));
  end;
  AssertEquals('count exact when quiescent', SD_KEYS + SD_SHARED,
    FDict.Count);
  FDict.Free();
  FDict := nil;
  AssertEquals('nothing retired-but-unfreed', 0, SoakDrain());
end;

initialization
  RegisterTest(TSoakRingTests);
  RegisterTest(TSoakQueueTests);
  RegisterTest(TSoakBlockingQueueTests);
  RegisterTest(TSoakDictTests);

end.
