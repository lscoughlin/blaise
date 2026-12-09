{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for IConcurrentDictionary<K,V> / TConcurrentDictionary<K,V>
  (async.collections, card C9).

  Contention runs from fibres under RunSchedulerMC and from plain pthreads
  (OS-thread callers) in the same run.  Per-key outcomes are counted with
  atomic counters: PutIfAbsent and TryRemove must have exactly one winner per
  key; TryReplace must lose no update under a compare-and-swap loop.

  Snapshot iteration runs while one writer inserts keys in ascending order and
  then removes them in ascending order.  The dictionary therefore holds, at
  every instant, a contiguous interval of keys; every snapshot must show that
  interval with the right values.

  The comparer test uses a case-insensitive value comparer.  The cancellation
  test parks a fibre on the dictionary's lock: the holder runs TryReplace
  whose value comparer waits (a test-only gate; the dictionary never waits
  under its lock itself), so a victim blocks in the lock and is cancelled.

  BOUNDED WAITS.  Every wait the tests make on their own (AwaitFlag, the gate
  in the comparer) is bounded by CD_BOUND iterations of FiberSleep(1), and a
  bound reached is a recorded failure, not a hang.  The dictionary's own lock
  is a plain Lock (as the API requires); a broken dictionary that never
  released it would still stall the run.

  NATIVE BACKEND ONLY.  Self-registers via the initialization section. }

unit ConcDict.Tests;

interface

uses
  blaise.testing, SysUtils, async.errors, async.fibers, async.collections,
  generics.collections, generics.defaults;

type
  TConcDictTests = class(TTestCase)
  published
    procedure TestPutIfAbsent_OneWinnerPerKey;
    procedure TestTryReplace_CompareAndSwap;
    procedure TestTryRemove_OneWinnerPerKey;
    procedure TestSnapshot_ConsistentWhileWriting;
    procedure TestCancel_LockWaiterLeavesDictionaryUsable;
    procedure TestComparer_CaseInsensitive;
    procedure TestGetItem_PresentAbsentAndEmpty;
    procedure TestGetItem_ClassAndStringDefaults;
    procedure TestSetItem_UpsertKeepsCount;
    procedure TestSetItem_StoredDefaultStaysPresent;
    procedure TestSetItem_ManagedReplaceReleases;
    procedure TestDefaultProperty_ClassAndInterface;
    procedure TestSetItem_SameKeyEightThreads;
  end;

  { Value comparers.  Equals is what TryReplace and TryRemove call. }
  TConcIntCmp = class(IEqualityComparer<Int>)
  public
    function Equals(A, B: Int): Boolean;
    function GetHashCode(Value: Int): Int32;
  end;

  TConcCaseCmp = class(IEqualityComparer<string>)
  public
    function Equals(A, B: string): Boolean;
    function GetHashCode(Value: string): Int32;
  end;

  { Test-only: waits (bounded) inside Equals, so a TryReplace holds the
    dictionary lock while it waits.  Gate state is in the globals below. }
  TConcGateCmp = class(IEqualityComparer<Int>)
  public
    function Equals(A, B: Int): Boolean;
    function GetHashCode(Value: Int): Int32;
  end;

  { Counted box for the GetItem/SetItem lifetime tests.  Destructions are
    counted through an atomic, so SetItem's release of a replaced value and
    the dictionary's release on Free are observable. }
  TConcBox = class
  public
    FId: Int32;
    constructor Create(AId: Int32);
    destructor Destroy; override;
  end;

  TConcBoxCmp = class(IEqualityComparer<TConcBox>)
  public
    function Equals(A, B: TConcBox): Boolean;
    function GetHashCode(Value: TConcBox): Int32;
  end;

implementation

uses
  runtime.atomic, runtime.thread;

const
  CD_BOUND = 10000;        { bound on every test-side wait (FiberSleep(1) steps) }
  CD_NKEYS = 200;          { keys in the winner-count tests }
  CD_SNAPKEYS = 300;       { keys in the snapshot test }
  CD_SNAPS = 200;          { snapshots taken by each reader }
  CD_CAS_ITERS = 300;      { successful increments per CAS worker }
  CD_RETRY_MAX = 1000000;  { bound on CAS retries for one increment }

var
  CdDict: TConcurrentDictionary<Int, Int>;
  CdStrDict: TConcurrentDictionary<Int, string>;
  CdBoxDict: TConcurrentDictionary<Int, TConcBox>;
  CdBoxDestroyed: Int32;
  CdFails: Int32;
  CdPiWins: array[0..CD_NKEYS - 1] of Int32;
  CdRemWins: array[0..CD_NKEYS - 1] of Int32;
  CdGateDict: TConcurrentDictionary<Int, Int>;
  CdGateHolding: Int32;
  CdGateRelease: Int32;
  CdGateHolderOk: Int32;
  CdGateHolderDone: Int32;
  CdGateReady: Int32;
  CdGateVictimDone: Int32;
  CdGateCancelled: Int32;
  CdGateVictim: TFiberTask;

{ --- comparers ------------------------------------------------------------- }

function TConcIntCmp.Equals(A, B: Int): Boolean;
begin
  Result := A = B;
end;

function TConcIntCmp.GetHashCode(Value: Int): Int32;
begin
  Result := Int32(Value);
end;

function TConcCaseCmp.Equals(A, B: string): Boolean;
begin
  Result := SameText(A, B);
end;

function TConcCaseCmp.GetHashCode(Value: string): Int32;
begin
  Result := Int32(Length(Value));
end;

function TConcGateCmp.Equals(A, B: Int): Boolean;
var
  N: Int;
begin
  _AtomicAddInt32(@CdGateHolding, 1);
  N := 0;
  while (_AtomicAddInt32(@CdGateRelease, 0) = 0) and (N < CD_BOUND) do
  begin
    FiberSleep(1);
    N := N + 1;
  end;
  if _AtomicAddInt32(@CdGateRelease, 0) = 0 then
    _AtomicAddInt32(@CdFails, 1);
  Result := A = B;
end;

function TConcGateCmp.GetHashCode(Value: Int): Int32;
begin
  Result := Int32(Value);
end;

constructor TConcBox.Create(AId: Int32);
begin
  inherited Create();
  FId := AId;
end;

destructor TConcBox.Destroy;
begin
  _AtomicAddInt32(@CdBoxDestroyed, 1);
  inherited Destroy();
end;

function TConcBoxCmp.Equals(A, B: TConcBox): Boolean;
begin
  if (A = nil) or (B = nil) then
    Result := (A = nil) and (B = nil)
  else
    Result := A.FId = B.FId;
end;

function TConcBoxCmp.GetHashCode(Value: TConcBox): Int32;
begin
  if Value = nil then
    Result := 0
  else
    Result := Value.FId;
end;

{ Fibre wait, bounded: return once the counter at AFlag is nonzero. }
procedure CdAwait(AFlag: Pointer);
var
  N: Int;
begin
  N := 0;
  while (_AtomicAddInt32(AFlag, 0) = 0) and (N < CD_BOUND) do
  begin
    FiberSleep(1);
    N := N + 1;
  end;
  if _AtomicAddInt32(AFlag, 0) = 0 then
    _AtomicAddInt32(@CdFails, 1);
end;

{ --- PutIfAbsent: one winner per key, fibres and pthreads ----------------- }

{ Every worker tries every key in the same order, so each key is contended.
  The value written is the worker's id; a winner records its win. }
procedure CdPiWorker(AArg: Pointer);
var
  W: Int32;
  K: Int;
begin
  W := Int32(AArg);
  for K := 0 to CD_NKEYS - 1 do
    if CdDict.PutIfAbsent(K, Int(W)) then
      _AtomicAddInt32(@CdPiWins[K], 1);
end;

procedure TConcDictTests.TestPutIfAbsent_OneWinnerPerKey;
var
  I, Bad: Int;
  TP: array[0..1] of Int64;
  V: Int;
begin
  CdDict := TConcurrentDictionary<Int, Int>.Create(TConcIntCmp.Create());
  CdFails := 0;
  for I := 0 to CD_NKEYS - 1 do
    CdPiWins[I] := 0;
  TP[0] := 0;
  TP[1] := 0;
  pthread_create(@TP[0], nil, Pointer(@CdPiWorker), Pointer(4));
  pthread_create(@TP[1], nil, Pointer(@CdPiWorker), Pointer(5));
  SpawnFiber(@CdPiWorker, Pointer(0));
  SpawnFiber(@CdPiWorker, Pointer(1));
  SpawnFiber(@CdPiWorker, Pointer(2));
  SpawnFiber(@CdPiWorker, Pointer(3));
  RunSchedulerMC(4);
  pthread_join(TP[0], nil);
  pthread_join(TP[1], nil);
  Bad := 0;
  for I := 0 to CD_NKEYS - 1 do
    if CdPiWins[I] <> 1 then
      Bad := Bad + 1;
  AssertEquals('every key had exactly one PutIfAbsent winner', 0, Bad);
  AssertEquals('every key is present', CD_NKEYS, CdDict.Count);
  Bad := 0;
  for I := 0 to CD_NKEYS - 1 do
    if (not CdDict.TryGet(I, V)) or (V < 0) or (V > 5) then
      Bad := Bad + 1;
  AssertEquals('every key holds a worker id', 0, Bad);
  AssertEquals('no expectation failed', 0, CdFails);
  CdDict.Free();
end;

{ --- TryReplace: failed on a changed value, succeeded on a match ----------- }

procedure CdCasWorker(AArg: Pointer);
var
  I, Retries: Int;
  Cur: Int;
begin
  I := 0;
  Retries := 0;
  while I < CD_CAS_ITERS do
  begin
    if not CdDict.TryGet(1, Cur) then
      _AtomicAddInt32(@CdFails, 1)
    else if CdDict.TryReplace(1, Cur, Cur + 1) then
      I := I + 1
    else
    begin
      Retries := Retries + 1;
      if Retries > CD_RETRY_MAX then
      begin
        _AtomicAddInt32(@CdFails, 1);
        Exit;
      end;
    end;
  end;
end;

procedure TConcDictTests.TestTryReplace_CompareAndSwap;
var
  V: Int;
  TP: array[0..1] of Int64;
begin
  CdDict := TConcurrentDictionary<Int, Int>.Create(TConcIntCmp.Create());
  CdFails := 0;
  AssertTrue('insert the key', CdDict.PutIfAbsent(1, 10));
  AssertFalse('TryReplace fails when the value differs',
    CdDict.TryReplace(1, 99, 20));
  AssertTrue('the value is unchanged after the failed replace',
    CdDict.TryGet(1, V) and (V = 10));
  AssertTrue('TryReplace succeeds when the value matches',
    CdDict.TryReplace(1, 10, 20));
  AssertTrue('the value is the replacement', CdDict.TryGet(1, V) and (V = 20));
  AssertFalse('TryReplace on an absent key is False',
    CdDict.TryReplace(2, 0, 5));
  AssertFalse('TryReplace did not insert', CdDict.TryGet(2, V));

  { Compare-and-swap increments from fibres and pthreads: no update is lost. }
  CdDict.Free();
  CdDict := TConcurrentDictionary<Int, Int>.Create(TConcIntCmp.Create());
  CdDict.PutIfAbsent(1, 0);
  TP[0] := 0;
  TP[1] := 0;
  pthread_create(@TP[0], nil, Pointer(@CdCasWorker), nil);
  pthread_create(@TP[1], nil, Pointer(@CdCasWorker), nil);
  SpawnFiber(@CdCasWorker, nil);
  SpawnFiber(@CdCasWorker, nil);
  SpawnFiber(@CdCasWorker, nil);
  SpawnFiber(@CdCasWorker, nil);
  RunSchedulerMC(4);
  pthread_join(TP[0], nil);
  pthread_join(TP[1], nil);
  AssertTrue('the key is still there', CdDict.TryGet(1, V));
  AssertEquals('every successful CAS increment landed',
    6 * CD_CAS_ITERS, V);
  AssertEquals('no expectation failed', 0, CdFails);
  CdDict.Free();
end;

{ --- TryRemove: one winner per key, fibres and pthreads -------------------- }

procedure CdRemWorker(AArg: Pointer);
var
  K: Int;
begin
  for K := 0 to CD_NKEYS - 1 do
    if CdDict.TryRemove(K, K * 7) then
      _AtomicAddInt32(@CdRemWins[K], 1);
end;

procedure TConcDictTests.TestTryRemove_OneWinnerPerKey;
var
  I, Bad: Int;
  V: Int;
  TP: array[0..1] of Int64;
begin
  CdDict := TConcurrentDictionary<Int, Int>.Create(TConcIntCmp.Create());
  CdFails := 0;
  AssertTrue('insert', CdDict.PutIfAbsent(1, 10));
  AssertFalse('TryRemove fails when the value differs', CdDict.TryRemove(1, 99));
  AssertEquals('the key is still present', 1, CdDict.Count);
  AssertTrue('TryRemove succeeds when the value matches', CdDict.TryRemove(1, 10));
  AssertFalse('TryRemove on an absent key is False', CdDict.TryRemove(1, 10));
  AssertEquals('empty again', 0, CdDict.Count);

  for I := 0 to CD_NKEYS - 1 do
  begin
    CdRemWins[I] := 0;
    CdDict.PutIfAbsent(I, I * 7);
  end;
  TP[0] := 0;
  TP[1] := 0;
  pthread_create(@TP[0], nil, Pointer(@CdRemWorker), nil);
  pthread_create(@TP[1], nil, Pointer(@CdRemWorker), nil);
  SpawnFiber(@CdRemWorker, nil);
  SpawnFiber(@CdRemWorker, nil);
  SpawnFiber(@CdRemWorker, nil);
  SpawnFiber(@CdRemWorker, nil);
  RunSchedulerMC(4);
  pthread_join(TP[0], nil);
  pthread_join(TP[1], nil);
  Bad := 0;
  for I := 0 to CD_NKEYS - 1 do
    if CdRemWins[I] <> 1 then
      Bad := Bad + 1;
  AssertEquals('every key had exactly one TryRemove winner', 0, Bad);
  AssertEquals('every key is gone', 0, CdDict.Count);
  AssertEquals('no expectation failed', 0, CdFails);
  CdDict.Free();
end;

{ --- Snapshot: a consistent interval while a writer runs ------------------- }

{ One writer: ascending inserts, then ascending removes.  Every instant holds
  a contiguous key interval, so every snapshot must too. }
procedure CdSnapWriter(AArg: Pointer);
var
  I: Int;
begin
  for I := 0 to CD_SNAPKEYS - 1 do
    if not CdDict.PutIfAbsent(I, I * 7) then
      _AtomicAddInt32(@CdFails, 1);
  for I := 0 to CD_SNAPKEYS - 1 do
    if not CdDict.TryRemove(I, I * 7) then
      _AtomicAddInt32(@CdFails, 1);
end;

{ Check one snapshot: its keys form a contiguous interval, the count matches
  the key list, and every value is the key's value. }
procedure CdSnapReader(AArg: Pointer);
var
  I, J, N, Mn, Mx, K, Val: Int;
  S: TDictionary<Int, Int>;
  L: TList<Int>;
begin
  for I := 1 to CD_SNAPS do
  begin
    S := CdDict.Snapshot();
    L := S.Keys();
    N := L.Count;
    if S.Count <> N then
      _AtomicAddInt32(@CdFails, 1)
    else if N > 0 then
    begin
      Mn := L[0];
      Mx := L[0];
      for J := 1 to N - 1 do
      begin
        K := L[J];
        if K < Mn then
          Mn := K;
        if K > Mx then
          Mx := K;
      end;
      if Mx - Mn + 1 <> N then
        _AtomicAddInt32(@CdFails, 1);
      for J := 0 to N - 1 do
      begin
        K := L[J];
        if (not S.TryGetValue(K, Val)) or (Val <> K * 7) then
          _AtomicAddInt32(@CdFails, 1);
      end;
    end;
    L.Free();
    S.Free();
  end;
end;

procedure TConcDictTests.TestSnapshot_ConsistentWhileWriting;
var
  TP: Int64;
begin
  CdDict := TConcurrentDictionary<Int, Int>.Create(TConcIntCmp.Create());
  CdFails := 0;
  TP := 0;
  pthread_create(@TP, nil, Pointer(@CdSnapReader), nil);
  SpawnFiber(@CdSnapWriter, nil);
  SpawnFiber(@CdSnapReader, nil);
  SpawnFiber(@CdSnapReader, nil);
  RunSchedulerMC(3);
  pthread_join(TP, nil);
  AssertEquals('every snapshot was a consistent interval', 0, CdFails);
  AssertEquals('the dictionary is empty at the end', 0, CdDict.Count);
  CdDict.Free();
end;

{ --- a cancelled lock waiter leaves the dictionary usable ------------------ }

{ The holder's TryReplace compares under the lock; its comparer waits until
  the driver releases it, so the lock is held while the victim queues. }
procedure CdGateHolder(AArg: Pointer);
begin
  if CdGateDict.TryReplace(1, 10, 20) then
    _AtomicAddInt32(@CdGateHolderOk, 1)
  else
    _AtomicAddInt32(@CdFails, 1);
  _AtomicAddInt32(@CdGateHolderDone, 1);
end;

{ The victim starts only once the holder owns the lock, so its PutIfAbsent
  must wait on the lock.  Returning at all is a failure: the lock cannot be
  had before the release, and the driver releases only after this victim
  reports done. }
procedure CdGateVictimProc(AArg: Pointer);
begin
  CdAwait(@CdGateHolding);
  _AtomicAddInt32(@CdGateReady, 1);
  try
    CdGateDict.PutIfAbsent(2, 5);
    _AtomicAddInt32(@CdFails, 1);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@CdGateCancelled, 1);
  end;
  _AtomicAddInt32(@CdGateVictimDone, 1);
end;

procedure CdGateDriver(AArg: Pointer);
var
  V: Int;
begin
  CdAwait(@CdGateReady);
  FiberSleep(20);
  FiberCancel(CdGateVictim);
  CdAwait(@CdGateVictimDone);
  _AtomicAddInt32(@CdGateRelease, 1);
  CdAwait(@CdGateHolderDone);
  { The dictionary is usable after the cancelled waiter left. }
  if not CdGateDict.PutIfAbsent(3, 30) then
    _AtomicAddInt32(@CdFails, 1);
  if CdGateDict.TryGet(2, V) then
    _AtomicAddInt32(@CdFails, 1);
  if not CdGateDict.TryReplace(1, 20, 21) then
    _AtomicAddInt32(@CdFails, 1);
  if CdGateDict.Count <> 2 then
    _AtomicAddInt32(@CdFails, 1);
end;

procedure TConcDictTests.TestCancel_LockWaiterLeavesDictionaryUsable;
var
  V: Int;
begin
  CdGateDict := TConcurrentDictionary<Int, Int>.Create(TConcGateCmp.Create());
  CdFails := 0;
  CdGateHolding := 0;
  CdGateRelease := 0;
  CdGateHolderOk := 0;
  CdGateHolderDone := 0;
  CdGateReady := 0;
  CdGateVictimDone := 0;
  CdGateCancelled := 0;
  AssertTrue('insert the key', CdGateDict.PutIfAbsent(1, 10));
  SpawnFiber(@CdGateHolder, nil);
  CdGateVictim := SpawnFiber(@CdGateVictimProc, nil);
  SpawnFiber(@CdGateDriver, nil);
  RunSchedulerMC(3);
  AssertEquals('the holder replaced its value', 1, CdGateHolderOk);
  AssertEquals('the victim was cancelled once', 1, CdGateCancelled);
  AssertEquals('no expectation failed', 0, CdFails);
  AssertTrue('the replaced value is there', CdGateDict.TryGet(1, V) and (V = 21));
  CdGateDict.Free();
end;

{ --- the comparer is honoured ---------------------------------------------- }

procedure TConcDictTests.TestComparer_CaseInsensitive;
begin
  CdStrDict := TConcurrentDictionary<Int, string>.Create(TConcCaseCmp.Create());
  AssertTrue('insert', CdStrDict.PutIfAbsent(1, 'Hello'));
  AssertFalse('PutIfAbsent does not overwrite', CdStrDict.PutIfAbsent(1, 'x'));
  AssertTrue('TryReplace matches case-insensitively',
    CdStrDict.TryReplace(1, 'HELLO', 'world'));
  AssertFalse('TryReplace with a different text fails',
    CdStrDict.TryReplace(1, 'hello there', 'z'));
  AssertTrue('TryRemove matches case-insensitively',
    CdStrDict.TryRemove(1, 'WORLD'));
  AssertEquals('empty after the remove', 0, CdStrDict.Count);
  CdStrDict.Free();
end;

{ --- GetItem: present, absent and empty ----------------------------------- }

procedure TConcDictTests.TestGetItem_PresentAbsentAndEmpty;
var
  D: TConcurrentDictionary<Int, Int>;
begin
  { GetItem on an empty dictionary never raises: it reads as zero. }
  D := TConcurrentDictionary<Int, Int>.Create(TConcIntCmp.Create());
  AssertEquals('empty dictionary reads as zero', 0, D.GetItem(9));
  AssertEquals('a miss inserts nothing', 0, D.Count);
  D.SetItem(1, 42);
  AssertEquals('present key returns its value', 42, D.GetItem(1));
  AssertEquals('absent key returns zero', 0, D.GetItem(2));
  AssertEquals('the miss inserted nothing', 1, D.Count);
  D.Free();
end;

{ --- GetItem defaults for class and string values -------------------------- }

procedure TConcDictTests.TestGetItem_ClassAndStringDefaults;
var
  O: TConcurrentDictionary<Int, TConcBox>;
  S: TConcurrentDictionary<Int, string>;
begin
  O := TConcurrentDictionary<Int, TConcBox>.Create(TConcBoxCmp.Create());
  AssertNull('absent class value is nil', O.GetItem(5));
  O.Free();
  { Built at run time so it is a genuine heap string, not a constant. }
  S := TConcurrentDictionary<Int, string>.Create(TConcCaseCmp.Create());
  S.SetItem(1, 'a' + 'b');
  AssertEquals('present string returns its value', 'ab', S.GetItem(1));
  AssertEquals('absent string is empty', '', S.GetItem(2));
  S.Free();
end;

{ --- SetItem: insert and replace ------------------------------------------- }

procedure TConcDictTests.TestSetItem_UpsertKeepsCount;
var
  D: TConcurrentDictionary<Int, Int>;
  V: Int;
begin
  D := TConcurrentDictionary<Int, Int>.Create(TConcIntCmp.Create());
  D.SetItem(1, 10);
  AssertEquals('insert adds one entry', 1, D.Count);
  AssertTrue('inserted value is readable', D.TryGet(1, V) and (V = 10));
  { The second store wins and a replace adds no entry. }
  D.SetItem(1, 20);
  AssertEquals('replace keeps the count', 1, D.Count);
  AssertEquals('second store wins', 20, D.GetItem(1));
  D.Free();
end;

{ --- SetItem: a stored default value stays present -------------------------- }

procedure TConcDictTests.TestSetItem_StoredDefaultStaysPresent;
var
  D: TConcurrentDictionary<Int, Int>;
  O: TConcurrentDictionary<Int, TConcBox>;
  V: Int;
  B: TConcBox;
begin
  D := TConcurrentDictionary<Int, Int>.Create(TConcIntCmp.Create());
  D.SetItem(3, 0);
  AssertTrue('stored zero is present', D.TryGet(3, V) and (V = 0));
  AssertEquals('stored zero counts', 1, D.Count);
  D.Free();
  O := TConcurrentDictionary<Int, TConcBox>.Create(TConcBoxCmp.Create());
  CdBoxDestroyed := 0;
  O.SetItem(4, nil);
  AssertTrue('stored nil is present', O.TryGet(4, B) and (B = nil));
  AssertEquals('stored nil counts', 1, O.Count);
  AssertEquals('stored nil destroyed nothing', 0, CdBoxDestroyed);
  O.Free();
  AssertEquals('freeing releases the stored nil cleanly', 0, CdBoxDestroyed);
end;

{ --- SetItem: the replaced managed value is released ------------------------ }

procedure TConcDictTests.TestSetItem_ManagedReplaceReleases;
var
  G: TConcBox;
begin
  CdBoxDict := TConcurrentDictionary<Int, TConcBox>.Create(
    TConcBoxCmp.Create());
  CdBoxDestroyed := 0;
  CdBoxDict.SetItem(1, TConcBox.Create(10));
  AssertEquals('first store destroys nothing', 0, CdBoxDestroyed);
  CdBoxDict.SetItem(1, TConcBox.Create(20));
  AssertEquals('the replaced box is released once', 1, CdBoxDestroyed);
  AssertEquals('one entry after the replace', 1, CdBoxDict.Count);
  { GetItem returns the live stored object without freeing it. }
  G := CdBoxDict.GetItem(1);
  AssertNotNull('GetItem returns the stored object', G);
  AssertEquals('GetItem returns the current value', 20, G.FId);
  AssertEquals('reading frees nothing', 1, CdBoxDestroyed);
  G := nil;
  AssertEquals('releasing the read frees nothing stored', 1, CdBoxDestroyed);
  CdBoxDict.Free();
  AssertEquals('freeing the dictionary frees the stored box', 2,
    CdBoxDestroyed);
end;

{ --- Default property, through the class and the interface ------------------ }

procedure TConcDictTests.TestDefaultProperty_ClassAndInterface;
var
  D: TConcurrentDictionary<string, Int>;
  I: IConcurrentDictionary<string, Int>;
begin
  D := TConcurrentDictionary<string, Int>.Create(TConcIntCmp.Create());
  D['k'] := 42;
  AssertEquals('class form reads back', 42, D['k']);
  AssertEquals('class form absent reads as zero', 0, D['missing']);
  AssertEquals('reads insert nothing', 1, D.Count);
  { The interface form resolves through IConcurrentDictionary (card F3). }
  I := D;
  I['ik'] := 7;
  AssertEquals('interface form reads back', 7, I['ik']);
  AssertEquals('interface form absent reads as zero', 0, I['nope']);
  AssertEquals('both views share one map', 2, D.Count);
  AssertEquals('class sees the interface write', 7, D['ik']);
  I := nil;
  D.Free();
end;

{ --- SetItem: eight threads, one key --------------------------------------- }

procedure CdSetWorker(AArg: Pointer);
var
  W: Int32;
begin
  W := Int32(AArg);
  CdDict.SetItem(1, W);
end;

procedure TConcDictTests.TestSetItem_SameKeyEightThreads;
var
  TP: array[0..7] of Int64;
  I: Int;
  V: Int;
  Found: Boolean;
begin
  CdDict := TConcurrentDictionary<Int, Int>.Create(TConcIntCmp.Create());
  for I := 0 to 7 do
    TP[I] := 0;
  for I := 0 to 7 do
    pthread_create(@TP[I], nil, Pointer(@CdSetWorker), Pointer(10 + I));
  for I := 0 to 7 do
    pthread_join(TP[I], nil);
  AssertEquals('one entry for the one key', 1, CdDict.Count);
  AssertTrue('the key is present', CdDict.TryGet(1, V));
  Found := (V >= 10) and (V <= 17);
  AssertTrue('the survivor is one of the stored values', Found);
  CdDict.Free();
end;

initialization
  RegisterTest(TConcDictTests);

end.
