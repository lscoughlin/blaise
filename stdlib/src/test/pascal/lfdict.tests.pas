{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for TLockFreeDictionary<K, V> (async.lfdict, card G5b).

  THE FACTORY.  Every test copied from the TConcurrentDictionary suite
  (STDT/concdict.tests.pas) runs the same assertions against both
  implementations through shared IConcurrentDictionary globals: LDSetup(False)
  builds TConcurrentDictionary sides, LDSetup(True) builds
  TLockFreeDictionary sides, and the worker procedures below talk only to
  the interfaces, so the assertion code is identical on both sides.  No
  copied assertion is weakened, with two documented exceptions:
  - Snapshot: the lock-free Snapshot is weakly consistent (no single
    linearisation point -- see the unit header and docs/concurrency-guide.adoc),
    so on the lock-free side the contiguous-interval assertion is replaced by
    the per-entry checks (every entry's value matches its key, every key in
    range) plus the internal-consistency check.  The lock-based side keeps
    the original contiguous-interval assertion.
  - Cancellation: the concdict cancellation test parks a fibre on the
    dictionary's lock.  The lock-free dictionary has no lock and never parks,
    so that test cannot arise there; it runs for the lock-based side only
    (and already runs in concdict.tests.pas -- it is not duplicated here).
  Where a copied test used the lock-based Count or GetItem behaviour, both
  sides share the same IConcurrentDictionary contract (Count advisory,
  GetItem never raises), so the assertions hold for both unchanged.

  NEW TESTS (lock-free side only, except where noted): same-key
  PutIfAbsent/TryReplace races with exactly one winner, a mixed fibre and
  pthread same-key SetItem race with last-writer-wins, remove-while-get
  (readers must see only the pre-remove value or absence, never a torn
  value), an all-same-hash chain (every key hashes to zero yet stays
  distinct), string keys and values round-trip, an interface live-count
  proving removed and freed dictionaries release every reference (no leak
  harness exists in stdlib/src/test/pascal, so the live count is the leak
  check, as in lfqueue.tests.pas), a mixed random workload from OS
  threads against a lock-protected TDictionary reference model per key
  (disjoint key ranges per worker, so every Try*/read outcome must match
  the model exactly), and two retire-safety regressions (G5b2): a
  remove/collect/traverse race hammering adjacent keys while EpochCollect
  advances under traversal (a freed-while-linked node would fault or
  corrupt the chain), and a replace/remove race on one boxed value (a
  double-freed cell would destroy its box twice, which the live count
  catches even when the heap survives).

  BOUNDED WAITS.  The dictionary never blocks, so a broken dictionary would
  spin, not hang: every worker spin is bounded by a deadline (MonotonicNowNs)
  that records a failure and returns instead of hanging the run or
  pthread_join.

  NATIVE BACKEND ONLY.  Self-registers via the initialization section. }

unit Lfdict.Tests;

interface

uses
  blaise.testing, SysUtils, async.collections, async.lfdict, async.fibers,
  generics.collections, generics.defaults;

type
  TLockFreeDictFactoryTests = class(TTestCase)
  published
    procedure TestPutIfAbsent_OneWinnerPerKey;
    procedure TestTryReplace_CompareAndSwap;
    procedure TestTryRemove_OneWinnerPerKey;
    procedure TestSnapshot_ConsistentWhileWriting;
    procedure TestComparer_CaseInsensitive;
    procedure TestGetItem_PresentAbsentAndEmpty;
    procedure TestGetItem_ClassAndStringDefaults;
    procedure TestSetItem_UpsertKeepsCount;
    procedure TestSetItem_StoredDefaultStaysPresent;
    procedure TestSetItem_ManagedReplaceReleases;
    procedure TestDefaultProperty_IndexedAccess;
    procedure TestSetItem_SameKeyEightThreads;
  end;

  TLockFreeDictNewTests = class(TTestCase)
  published
    procedure TestSameKey_PutIfAbsentExactlyOneWinner;
    procedure TestSameKey_TryReplaceExactlyOneWinner;
    procedure TestSameKey_SetItemMixedThreads;
    procedure TestRemoveWhileGet;
    procedure TestAllSameHashChain;
    procedure TestStringKeysAndValues;
    procedure TestManaged_DrainAndFreeReleaseAll;
    procedure TestMixedWorkloadVsReference;
    procedure TestRemoveThenTraverseAfterEpochAdvance;
    procedure TestReplaceRaceWithConcurrentRemove;
  end;

  { Value comparers (same roles as in concdict.tests.pas). }
  TLFIntCmp = class(IEqualityComparer<Int>)
  public
    function Equals(A, B: Int): Boolean;
    function GetHashCode(Value: Int): Int32;
  end;

  TLFInt64Cmp = class(IEqualityComparer<Int64>)
  public
    function Equals(A, B: Int64): Boolean;
    function GetHashCode(Value: Int64): Int32;
  end;

  TLFCaseCmp = class(IEqualityComparer<string>)
  public
    function Equals(A, B: string): Boolean;
    function GetHashCode(Value: string): Int32;
  end;

  { Counted box for the lifetime tests.  Destructions are counted through
    an atomic, so replacement releases and frees are observable. }
  TLFBox = class
  public
    FId: Int32;
    constructor Create(AId: Int32);
    destructor Destroy; override;
  end;

  TLFBoxCmp = class(IEqualityComparer<TLFBox>)
  public
    function Equals(A, B: TLFBox): Boolean;
    function GetHashCode(Value: TLFBox): Int32;
  end;

implementation

uses
  async.reclaim, async.mutex, runtime.atomic, runtime.thread;

const
  LD_BOUND = 10000;        { bound on every test-side wait (FiberSleep steps) }
  LD_NKEYS = 200;          { keys in the winner-count tests }
  LD_SNAPKEYS = 300;       { keys in the snapshot test }
  LD_SNAPS = 200;          { snapshots taken by each reader }
  LD_CAS_ITERS = 300;      { successful increments per CAS worker }
  LD_RETRY_MAX = 1000000;  { bound on CAS retries for one increment }
  LD_DRAIN_ITERS = 100;    { bound on every collect-drain loop }
  LD_DEADLINE_MS = 60000;  { bound on every worker spin (milliseconds) }

var
  { Factory state: the shared interface globals every worker talks to. }
  LDUseLockFree: Boolean;
  LDInt: IConcurrentDictionary<Int, Int>;
  LDStr: IConcurrentDictionary<Int, string>;
  LDBox: IConcurrentDictionary<Int, TLFBox>;
  LDStrKey: IConcurrentDictionary<string, Int>;
  LDStrStr: IConcurrentDictionary<string, string>;
  LD64: IConcurrentDictionary<Int64, Int64>;
  LDFails: Int32;

{ --- comparers ------------------------------------------------------------- }

function TLFIntCmp.Equals(A, B: Int): Boolean;
begin
  Result := A = B;
end;

function TLFIntCmp.GetHashCode(Value: Int): Int32;
begin
  Result := Int32(Value);
end;

function TLFInt64Cmp.Equals(A, B: Int64): Boolean;
begin
  Result := A = B;
end;

function TLFInt64Cmp.GetHashCode(Value: Int64): Int32;
begin
  Result := GCHashOf(Value);
end;

function TLFCaseCmp.Equals(A, B: string): Boolean;
begin
  Result := SameText(A, B);
end;

function TLFCaseCmp.GetHashCode(Value: string): Int32;
begin
  Result := Int32(Length(Value));
end;

var
  GLFProbeLive: Int32;

constructor TLFBox.Create(AId: Int32);
begin
  inherited Create();
  FId := AId;
  _AtomicAddInt32(@GLFProbeLive, 1);
end;

destructor TLFBox.Destroy;
begin
  _AtomicAddInt32(@GLFProbeLive, -1);
  inherited Destroy();
end;

function TLFBoxCmp.Equals(A, B: TLFBox): Boolean;
begin
  if (A = nil) or (B = nil) then
    Result := (A = nil) and (B = nil)
  else
    Result := A.FId = B.FId;
end;

function TLFBoxCmp.GetHashCode(Value: TLFBox): Int32;
begin
  if Value = nil then
    Result := 0
  else
    Result := Value.FId;
end;

{ --- factory --------------------------------------------------------------- }

{ Drain until nothing is retired-but-unfreed or the bound hits. }
function LFDrain: Int64;
var
  I: Int;
begin
  I := 0;
  Result := EpochPendingCount();
  while (Result > 0) and (I < LD_DRAIN_ITERS) do
  begin
    EpochCollect();
    Result := EpochPendingCount();
    I := I + 1;
  end;
end;

{ Build fresh dictionaries of the selected implementation. }
procedure LDSetup(AUseLockFree: Boolean);
begin
  LDUseLockFree := AUseLockFree;
  LDInt := nil;
  LDStr := nil;
  LDBox := nil;
  LDStrKey := nil;
  LDStrStr := nil;
  LD64 := nil;
  if AUseLockFree then
  begin
    LDInt := TLockFreeDictionary<Int, Int>.Create(TLFIntCmp.Create());
    LDStr := TLockFreeDictionary<Int, string>.Create(TLFCaseCmp.Create());
    LDBox := TLockFreeDictionary<Int, TLFBox>.Create(TLFBoxCmp.Create());
    LDStrKey := TLockFreeDictionary<string, Int>.Create(TLFIntCmp.Create());
    LDStrStr := TLockFreeDictionary<string, string>.Create(TLFCaseCmp.Create());
    LD64 := TLockFreeDictionary<Int64, Int64>.Create(TLFInt64Cmp.Create());
  end
  else
  begin
    LDInt := TConcurrentDictionary<Int, Int>.Create(TLFIntCmp.Create());
    LDStr := TConcurrentDictionary<Int, string>.Create(TLFCaseCmp.Create());
    LDBox := TConcurrentDictionary<Int, TLFBox>.Create(TLFBoxCmp.Create());
    LDStrKey := TConcurrentDictionary<string, Int>.Create(TLFIntCmp.Create());
    LDStrStr := TConcurrentDictionary<string, string>.Create(TLFCaseCmp.Create());
    LD64 := TConcurrentDictionary<Int64, Int64>.Create(TLFInt64Cmp.Create());
  end;
  LDFails := 0;
end;

procedure LDTakedown;
begin
  LDInt := nil;
  LDStr := nil;
  LDBox := nil;
  LDStrKey := nil;
  LDStrStr := nil;
  LD64 := nil;
end;

{ Fibre wait, bounded: return once the counter at AFlag is nonzero. }
procedure LDAwait(AFlag: Pointer);
var
  N: Int;
begin
  N := 0;
  while (_AtomicAddInt32(AFlag, 0) = 0) and (N < LD_BOUND) do
  begin
    FiberSleep(1);
    N := N + 1;
  end;
  if _AtomicAddInt32(AFlag, 0) = 0 then
    _AtomicAddInt32(@LDFails, 1);
end;

{ --- PutIfAbsent: one winner per key, fibres and pthreads ----------------- }

var
  LDPiWins: array[0..199] of Int32;

procedure LDPiWorker(AArg: Pointer);
var
  W: Int32;
  K: Int;
begin
  W := Int32(AArg);
  for K := 0 to LD_NKEYS - 1 do
    if LDInt.PutIfAbsent(K, Int(W)) then
      _AtomicAddInt32(@LDPiWins[K], 1);
end;

procedure RunPiWinners;
var
  I, Bad: Int;
  TP: array[0..1] of Int64;
  V: Int;
begin
  for I := 0 to LD_NKEYS - 1 do
    LDPiWins[I] := 0;
  TP[0] := 0;
  TP[1] := 0;
  pthread_create(@TP[0], nil, Pointer(@LDPiWorker), Pointer(4));
  pthread_create(@TP[1], nil, Pointer(@LDPiWorker), Pointer(5));
  SpawnFiber(@LDPiWorker, Pointer(0));
  SpawnFiber(@LDPiWorker, Pointer(1));
  SpawnFiber(@LDPiWorker, Pointer(2));
  SpawnFiber(@LDPiWorker, Pointer(3));
  RunSchedulerMC(4);
  pthread_join(TP[0], nil);
  pthread_join(TP[1], nil);
  Bad := 0;
  for I := 0 to LD_NKEYS - 1 do
    if LDPiWins[I] <> 1 then
      Bad := Bad + 1;
  if Bad <> 0 then
    _AtomicAddInt32(@LDFails, 1);
  if LDInt.Count <> LD_NKEYS then
    _AtomicAddInt32(@LDFails, 1);
  Bad := 0;
  for I := 0 to LD_NKEYS - 1 do
    if (not LDInt.TryGet(I, V)) or (V < 0) or (V > 5) then
      Bad := Bad + 1;
  if Bad <> 0 then
    _AtomicAddInt32(@LDFails, 1);
end;

procedure TLockFreeDictFactoryTests.TestPutIfAbsent_OneWinnerPerKey;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(False);
  RunPiWinners();
  AssertEquals('lock-based: no expectation failed', 0, LDFails);
  LDTakedown();
  LDSetup(True);
  RunPiWinners();
  AssertEquals('lock-free: no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- TryReplace: failed on a changed value, succeeded on a match ----------- }

procedure LDCasWorker(AArg: Pointer);
var
  I, Retries: Int;
  Cur: Int;
begin
  I := 0;
  Retries := 0;
  while I < LD_CAS_ITERS do
  begin
    if not LDInt.TryGet(1, Cur) then
      _AtomicAddInt32(@LDFails, 1)
    else if LDInt.TryReplace(1, Cur, Cur + 1) then
      I := I + 1
    else
    begin
      Retries := Retries + 1;
      if Retries > LD_RETRY_MAX then
      begin
        _AtomicAddInt32(@LDFails, 1);
        Exit;
      end;
    end;
  end;
end;

procedure RunCas;
var
  V: Int;
  TP: array[0..1] of Int64;
begin
  if not LDInt.PutIfAbsent(1, 10) then
    _AtomicAddInt32(@LDFails, 1);
  if LDInt.TryReplace(1, 99, 20) then
    _AtomicAddInt32(@LDFails, 1);
  if not LDInt.TryGet(1, V) then
    _AtomicAddInt32(@LDFails, 1)
  else if V <> 10 then
    _AtomicAddInt32(@LDFails, 1);
  if not LDInt.TryReplace(1, 10, 20) then
    _AtomicAddInt32(@LDFails, 1);
  if not LDInt.TryGet(1, V) then
    _AtomicAddInt32(@LDFails, 1)
  else if V <> 20 then
    _AtomicAddInt32(@LDFails, 1);
  if LDInt.TryReplace(2, 0, 5) then
    _AtomicAddInt32(@LDFails, 1);
  if LDInt.TryGet(2, V) then
    _AtomicAddInt32(@LDFails, 1);

  { Compare-and-swap increments from fibres and pthreads: no update is lost. }
  LDInt.SetItem(1, 0);
  TP[0] := 0;
  TP[1] := 0;
  pthread_create(@TP[0], nil, Pointer(@LDCasWorker), nil);
  pthread_create(@TP[1], nil, Pointer(@LDCasWorker), nil);
  SpawnFiber(@LDCasWorker, nil);
  SpawnFiber(@LDCasWorker, nil);
  SpawnFiber(@LDCasWorker, nil);
  SpawnFiber(@LDCasWorker, nil);
  RunSchedulerMC(4);
  pthread_join(TP[0], nil);
  pthread_join(TP[1], nil);
  if not LDInt.TryGet(1, V) then
    _AtomicAddInt32(@LDFails, 1)
  else if V <> 6 * LD_CAS_ITERS then
    _AtomicAddInt32(@LDFails, 1);
end;

procedure TLockFreeDictFactoryTests.TestTryReplace_CompareAndSwap;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(False);
  RunCas();
  AssertEquals('lock-based: no expectation failed', 0, LDFails);
  LDTakedown();
  LDSetup(True);
  RunCas();
  AssertEquals('lock-free: no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- TryRemove: one winner per key, fibres and pthreads -------------------- }

var
  LDRemWins: array[0..199] of Int32;

procedure LDRemWorker(AArg: Pointer);
var
  K: Int;
begin
  for K := 0 to LD_NKEYS - 1 do
    if LDInt.TryRemove(K, K * 7) then
      _AtomicAddInt32(@LDRemWins[K], 1);
end;

procedure RunRemWinners;
var
  I, Bad: Int;
  TP: array[0..1] of Int64;
begin
  if not LDInt.PutIfAbsent(1, 10) then
    _AtomicAddInt32(@LDFails, 1);
  if LDInt.TryRemove(1, 99) then
    _AtomicAddInt32(@LDFails, 1);
  if LDInt.Count <> 1 then
    _AtomicAddInt32(@LDFails, 1);
  if not LDInt.TryRemove(1, 10) then
    _AtomicAddInt32(@LDFails, 1);
  if LDInt.TryRemove(1, 10) then
    _AtomicAddInt32(@LDFails, 1);
  if LDInt.Count <> 0 then
    _AtomicAddInt32(@LDFails, 1);

  for I := 0 to LD_NKEYS - 1 do
  begin
    LDRemWins[I] := 0;
    LDInt.PutIfAbsent(I, I * 7);
  end;
  TP[0] := 0;
  TP[1] := 0;
  pthread_create(@TP[0], nil, Pointer(@LDRemWorker), nil);
  pthread_create(@TP[1], nil, Pointer(@LDRemWorker), nil);
  SpawnFiber(@LDRemWorker, nil);
  SpawnFiber(@LDRemWorker, nil);
  SpawnFiber(@LDRemWorker, nil);
  SpawnFiber(@LDRemWorker, nil);
  RunSchedulerMC(4);
  pthread_join(TP[0], nil);
  pthread_join(TP[1], nil);
  Bad := 0;
  for I := 0 to LD_NKEYS - 1 do
    if LDRemWins[I] <> 1 then
      Bad := Bad + 1;
  if Bad <> 0 then
    _AtomicAddInt32(@LDFails, 1);
  if LDInt.Count <> 0 then
    _AtomicAddInt32(@LDFails, 1);
end;

procedure TLockFreeDictFactoryTests.TestTryRemove_OneWinnerPerKey;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(False);
  RunRemWinners();
  AssertEquals('lock-based: no expectation failed', 0, LDFails);
  LDTakedown();
  LDSetup(True);
  RunRemWinners();
  AssertEquals('lock-free: no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- Snapshot: consistent while a writer runs ------------------------------ }

{ One writer: ascending inserts, then ascending removes.  Every instant holds
  a contiguous key interval (on the lock-based side every snapshot must show
  that interval; on the lock-free side snapshots are weakly consistent, so
  each entry is checked for value correctness and range instead). }
procedure LDSnapWriter(AArg: Pointer);
var
  I: Int;
begin
  for I := 0 to LD_SNAPKEYS - 1 do
    if not LDInt.PutIfAbsent(I, I * 7) then
      _AtomicAddInt32(@LDFails, 1);
  for I := 0 to LD_SNAPKEYS - 1 do
    if not LDInt.TryRemove(I, I * 7) then
      _AtomicAddInt32(@LDFails, 1);
end;

{ Check one snapshot against the side's contract. }
procedure LDSnapCheck;
var
  J, N, Mn, Mx, K, Val: Int;
  S: TDictionary<Int, Int>;
  L: TList<Int>;
begin
  S := LDInt.Snapshot();
  L := S.Keys();
  N := L.Count;
  if S.Count <> N then
    _AtomicAddInt32(@LDFails, 1)
  else if N > 0 then
  begin
    if LDUseLockFree then
    begin
      { Weakly consistent: every entry must still be a correct key/value
        pair in range -- values per key never change in this workload, so
        any entry a snapshot shows must be exact. }
      for J := 0 to N - 1 do
      begin
        K := L[J];
        if (K < 0) or (K >= LD_SNAPKEYS) then
          _AtomicAddInt32(@LDFails, 1);
        if (not S.TryGetValue(K, Val)) or (Val <> K * 7) then
          _AtomicAddInt32(@LDFails, 1);
      end;
    end
    else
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
        _AtomicAddInt32(@LDFails, 1);
      for J := 0 to N - 1 do
      begin
        K := L[J];
        if (not S.TryGetValue(K, Val)) or (Val <> K * 7) then
          _AtomicAddInt32(@LDFails, 1);
      end;
    end;
  end;
  L.Free();
  S.Free();
end;

procedure LDSnapReader(AArg: Pointer);
var
  I: Int;
begin
  for I := 1 to LD_SNAPS do
    LDSnapCheck();
end;

procedure RunSnap;
var
  TP: Int64;
begin
  TP := 0;
  pthread_create(@TP, nil, Pointer(@LDSnapReader), nil);
  SpawnFiber(@LDSnapWriter, nil);
  SpawnFiber(@LDSnapReader, nil);
  SpawnFiber(@LDSnapReader, nil);
  RunSchedulerMC(3);
  pthread_join(TP, nil);
  if LDInt.Count <> 0 then
    _AtomicAddInt32(@LDFails, 1);
end;

procedure TLockFreeDictFactoryTests.TestSnapshot_ConsistentWhileWriting;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(False);
  RunSnap();
  AssertEquals('lock-based: no expectation failed', 0, LDFails);
  LDTakedown();
  LDSetup(True);
  RunSnap();
  AssertEquals('lock-free: no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- the comparer is honoured ---------------------------------------------- }

procedure RunCaseCmp;
begin
  if not LDStr.PutIfAbsent(1, 'Hello') then
    _AtomicAddInt32(@LDFails, 1);
  if LDStr.PutIfAbsent(1, 'x') then
    _AtomicAddInt32(@LDFails, 1);
  if not LDStr.TryReplace(1, 'HELLO', 'world') then
    _AtomicAddInt32(@LDFails, 1);
  if LDStr.TryReplace(1, 'hello there', 'z') then
    _AtomicAddInt32(@LDFails, 1);
  if not LDStr.TryRemove(1, 'WORLD') then
    _AtomicAddInt32(@LDFails, 1);
  if LDStr.Count <> 0 then
    _AtomicAddInt32(@LDFails, 1);
end;

procedure TLockFreeDictFactoryTests.TestComparer_CaseInsensitive;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(False);
  RunCaseCmp();
  AssertEquals('lock-based: no expectation failed', 0, LDFails);
  LDTakedown();
  LDSetup(True);
  RunCaseCmp();
  AssertEquals('lock-free: no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- GetItem: present, absent and empty ----------------------------------- }

procedure RunGetItemBasic;
var
  D: IConcurrentDictionary<Int, Int>;
begin
  D := LDInt;
  if D.GetItem(9) <> 0 then
    _AtomicAddInt32(@LDFails, 1);
  if D.Count <> 0 then
    _AtomicAddInt32(@LDFails, 1);
  D.SetItem(1, 42);
  if D.GetItem(1) <> 42 then
    _AtomicAddInt32(@LDFails, 1);
  if D.GetItem(2) <> 0 then
    _AtomicAddInt32(@LDFails, 1);
  if D.Count <> 1 then
    _AtomicAddInt32(@LDFails, 1);
end;

procedure TLockFreeDictFactoryTests.TestGetItem_PresentAbsentAndEmpty;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(False);
  RunGetItemBasic();
  AssertEquals('lock-based: no expectation failed', 0, LDFails);
  LDTakedown();
  LDSetup(True);
  RunGetItemBasic();
  AssertEquals('lock-free: no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- GetItem defaults for class and string values -------------------------- }

procedure RunGetItemDefaults;
var
  B: TLFBox;
begin
  B := LDBox.GetItem(5);
  if B <> nil then
    _AtomicAddInt32(@LDFails, 1);
  LDStr.SetItem(1, 'a' + 'b');
  if LDStr.GetItem(1) <> 'ab' then
    _AtomicAddInt32(@LDFails, 1);
  if LDStr.GetItem(2) <> '' then
    _AtomicAddInt32(@LDFails, 1);
end;

procedure TLockFreeDictFactoryTests.TestGetItem_ClassAndStringDefaults;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(False);
  RunGetItemDefaults();
  AssertEquals('lock-based: no expectation failed', 0, LDFails);
  LDTakedown();
  LDSetup(True);
  RunGetItemDefaults();
  AssertEquals('lock-free: no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- SetItem: insert and replace ------------------------------------------- }

procedure RunSetItemBasic;
var
  V: Int;
begin
  LDInt.SetItem(1, 10);
  if LDInt.Count <> 1 then
    _AtomicAddInt32(@LDFails, 1);
  if not LDInt.TryGet(1, V) then
    _AtomicAddInt32(@LDFails, 1)
  else if V <> 10 then
    _AtomicAddInt32(@LDFails, 1);
  LDInt.SetItem(1, 20);
  if LDInt.Count <> 1 then
    _AtomicAddInt32(@LDFails, 1);
  if LDInt.GetItem(1) <> 20 then
    _AtomicAddInt32(@LDFails, 1);
end;

procedure TLockFreeDictFactoryTests.TestSetItem_UpsertKeepsCount;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(False);
  RunSetItemBasic();
  AssertEquals('lock-based: no expectation failed', 0, LDFails);
  LDTakedown();
  LDSetup(True);
  RunSetItemBasic();
  AssertEquals('lock-free: no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- SetItem: a stored default value stays present -------------------------- }

procedure RunSetItemDefault;
var
  V: Int;
  B: TLFBox;
  LB: Int32;
begin
  LB := _AtomicAddInt32(@GLFProbeLive, 0);
  LDInt.SetItem(3, 0);
  if not LDInt.TryGet(3, V) then
    _AtomicAddInt32(@LDFails, 1)
  else if V <> 0 then
    _AtomicAddInt32(@LDFails, 1);
  if LDInt.Count <> 1 then
    _AtomicAddInt32(@LDFails, 1);
  LDBox.SetItem(4, nil);
  B := nil;
  if not LDBox.TryGet(4, B) then
    _AtomicAddInt32(@LDFails, 1)
  else if B <> nil then
    _AtomicAddInt32(@LDFails, 1);
  if LDBox.Count <> 1 then
    _AtomicAddInt32(@LDFails, 1);
  if _AtomicAddInt32(@GLFProbeLive, 0) <> LB then
    _AtomicAddInt32(@LDFails, 1);
  B := nil;
  LDBox := nil;
  if _AtomicAddInt32(@GLFProbeLive, 0) <> LB then
    _AtomicAddInt32(@LDFails, 1);
end;

procedure TLockFreeDictFactoryTests.TestSetItem_StoredDefaultStaysPresent;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(False);
  RunSetItemDefault();
  AssertEquals('lock-based: no expectation failed', 0, LDFails);
  LDTakedown();
  LDSetup(True);
  RunSetItemDefault();
  AssertEquals('lock-free: no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- SetItem: the replaced managed value is released ------------------------ }

procedure RunSetItemManaged;
var
  G: TLFBox;
  LB: Int32;
begin
  LB := _AtomicAddInt32(@GLFProbeLive, 0);
  LDBox.SetItem(1, TLFBox.Create(10));
  if _AtomicAddInt32(@GLFProbeLive, 0) <> LB + 1 then
    _AtomicAddInt32(@LDFails, 1);
  LDBox.SetItem(1, TLFBox.Create(20));
  { The replaced box is retired, not freed: drain the epoch first (a no-op
    on the lock-based side, which releases synchronously). }
  if LFDrain() <> 0 then
    _AtomicAddInt32(@LDFails, 1);
  if _AtomicAddInt32(@GLFProbeLive, 0) <> LB + 1 then
    _AtomicAddInt32(@LDFails, 1);
  if LDBox.Count <> 1 then
    _AtomicAddInt32(@LDFails, 1);
  { GetItem returns the live stored object without freeing it. }
  G := LDBox.GetItem(1);
  if G = nil then
    _AtomicAddInt32(@LDFails, 1)
  else if G.FId <> 20 then
    _AtomicAddInt32(@LDFails, 1);
  if _AtomicAddInt32(@GLFProbeLive, 0) <> LB + 1 then
    _AtomicAddInt32(@LDFails, 1);
  G := nil;
  if _AtomicAddInt32(@GLFProbeLive, 0) <> LB + 1 then
    _AtomicAddInt32(@LDFails, 1);
  LDBox := nil;
  if LFDrain() <> 0 then
    _AtomicAddInt32(@LDFails, 1);
  if _AtomicAddInt32(@GLFProbeLive, 0) <> LB then
    _AtomicAddInt32(@LDFails, 1);
end;

procedure TLockFreeDictFactoryTests.TestSetItem_ManagedReplaceReleases;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(False);
  RunSetItemManaged();
  AssertEquals('lock-based: no expectation failed', 0, LDFails);
  LDTakedown();
  LDSetup(True);
  RunSetItemManaged();
  AssertEquals('lock-free: no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- Default property, through the class and the interface ------------------ }

procedure RunDefaultProperty;
var
  D: IConcurrentDictionary<string, Int>;
begin
  D := LDStrKey;
  D['k'] := 42;
  if D['k'] <> 42 then
    _AtomicAddInt32(@LDFails, 1);
  if D['missing'] <> 0 then
    _AtomicAddInt32(@LDFails, 1);
  if D.Count <> 1 then
    _AtomicAddInt32(@LDFails, 1);
  D['ik'] := 7;
  if D['ik'] <> 7 then
    _AtomicAddInt32(@LDFails, 1);
  if D['nope'] <> 0 then
    _AtomicAddInt32(@LDFails, 1);
  if LDStrKey.Count <> 2 then
    _AtomicAddInt32(@LDFails, 1);
  if LDStrKey['ik'] <> 7 then
    _AtomicAddInt32(@LDFails, 1);
end;

procedure TLockFreeDictFactoryTests.TestDefaultProperty_IndexedAccess;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(False);
  RunDefaultProperty();
  AssertEquals('lock-based: no expectation failed', 0, LDFails);
  LDTakedown();
  LDSetup(True);
  RunDefaultProperty();
  AssertEquals('lock-free: no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- SetItem: eight threads, one key --------------------------------------- }

procedure LDSetWorker(AArg: Pointer);
var
  W: Int32;
begin
  W := Int32(AArg);
  LDInt.SetItem(1, W);
end;

procedure RunSetItemSameKey;
var
  TP: array[0..7] of Int64;
  I: Int;
  V: Int;
  Found: Boolean;
begin
  for I := 0 to 7 do
  begin
    TP[I] := 0;
    pthread_create(@TP[I], nil, Pointer(@LDSetWorker), Pointer(10 + I));
  end;
  for I := 0 to 7 do
    pthread_join(TP[I], nil);
  if LDInt.Count <> 1 then
    _AtomicAddInt32(@LDFails, 1);
  if not LDInt.TryGet(1, V) then
    _AtomicAddInt32(@LDFails, 1)
  else
  begin
    Found := (V >= 10) and (V <= 17);
    if not Found then
      _AtomicAddInt32(@LDFails, 1);
  end;
end;

procedure TLockFreeDictFactoryTests.TestSetItem_SameKeyEightThreads;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(False);
  RunSetItemSameKey();
  AssertEquals('lock-based: no expectation failed', 0, LDFails);
  LDTakedown();
  LDSetup(True);
  RunSetItemSameKey();
  AssertEquals('lock-free: no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- NEW: same-key PutIfAbsent race: exactly one winner --------------------- }

var
  LDSKWins: Int32;

procedure LDSKPiWorker(AArg: Pointer);
var
  W: Int32;
begin
  W := Int32(AArg);
  if LDInt.PutIfAbsent(1, Int(W)) then
    _AtomicAddInt32(@LDSKWins, 1);
end;

procedure TLockFreeDictNewTests.TestSameKey_PutIfAbsentExactlyOneWinner;
var
  TP: array[0..1] of Int64;
  V: Int;
  Found: Boolean;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(True);
  LDSKWins := 0;
  TP[0] := 0;
  TP[1] := 0;
  pthread_create(@TP[0], nil, Pointer(@LDSKPiWorker), Pointer(10));
  pthread_create(@TP[1], nil, Pointer(@LDSKPiWorker), Pointer(11));
  SpawnFiber(@LDSKPiWorker, Pointer(0));
  SpawnFiber(@LDSKPiWorker, Pointer(1));
  SpawnFiber(@LDSKPiWorker, Pointer(2));
  SpawnFiber(@LDSKPiWorker, Pointer(3));
  RunSchedulerMC(4);
  pthread_join(TP[0], nil);
  pthread_join(TP[1], nil);
  AssertEquals('exactly one PutIfAbsent winner on one key', 1, LDSKWins);
  AssertEquals('one entry for the one key', 1, LDInt.Count);
  AssertTrue('the key is present', LDInt.TryGet(1, V));
  Found := (V >= 0) and (V <= 11) and not ((V >= 4) and (V <= 9));
  AssertTrue('the winner is one of the stored values', Found);
  AssertEquals('no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- NEW: same-key TryReplace race: exactly one winner ---------------------- }

var
  LDSKRWins: Int32;

procedure LDSKRWorker(AArg: Pointer);
var
  W: Int32;
begin
  W := Int32(AArg);
  if LDInt.TryReplace(1, 0, 100 + Int(W)) then
    _AtomicAddInt32(@LDSKRWins, 1);
end;

procedure TLockFreeDictNewTests.TestSameKey_TryReplaceExactlyOneWinner;
var
  TP: array[0..1] of Int64;
  V: Int;
  Found: Boolean;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(True);
  AssertTrue('insert the key', LDInt.PutIfAbsent(1, 0));
  LDSKRWins := 0;
  TP[0] := 0;
  TP[1] := 0;
  pthread_create(@TP[0], nil, Pointer(@LDSKRWorker), Pointer(10));
  pthread_create(@TP[1], nil, Pointer(@LDSKRWorker), Pointer(11));
  SpawnFiber(@LDSKRWorker, Pointer(0));
  SpawnFiber(@LDSKRWorker, Pointer(1));
  SpawnFiber(@LDSKRWorker, Pointer(2));
  SpawnFiber(@LDSKRWorker, Pointer(3));
  RunSchedulerMC(4);
  pthread_join(TP[0], nil);
  pthread_join(TP[1], nil);
  AssertEquals('exactly one TryReplace winner on one key', 1, LDSKRWins);
  AssertEquals('one entry for the one key', 1, LDInt.Count);
  AssertTrue('the key is present', LDInt.TryGet(1, V));
  Found := ((V >= 100) and (V <= 103)) or (V = 110) or (V = 111);
  AssertTrue('the survivor is one of the replacements', Found);
  AssertEquals('no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- NEW: same-key SetItem race from fibres and pthreads -------------------- }

procedure LDSKSetWorker(AArg: Pointer);
var
  W: Int32;
begin
  W := Int32(AArg);
  LDInt.SetItem(1, 50 + Int(W));
end;

procedure TLockFreeDictNewTests.TestSameKey_SetItemMixedThreads;
var
  TP: array[0..1] of Int64;
  V: Int;
  Found: Boolean;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(True);
  TP[0] := 0;
  TP[1] := 0;
  pthread_create(@TP[0], nil, Pointer(@LDSKSetWorker), Pointer(10));
  pthread_create(@TP[1], nil, Pointer(@LDSKSetWorker), Pointer(11));
  SpawnFiber(@LDSKSetWorker, Pointer(0));
  SpawnFiber(@LDSKSetWorker, Pointer(1));
  SpawnFiber(@LDSKSetWorker, Pointer(2));
  SpawnFiber(@LDSKSetWorker, Pointer(3));
  RunSchedulerMC(4);
  pthread_join(TP[0], nil);
  pthread_join(TP[1], nil);
  AssertEquals('one entry for the one key', 1, LDInt.Count);
  AssertTrue('the key is present', LDInt.TryGet(1, V));
  Found := ((V >= 50) and (V <= 53)) or (V = 60) or (V = 61);
  AssertTrue('last writer visible is one of the stored values', Found);
  AssertEquals('no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- NEW: remove while readers get ------------------------------------------ }

var
  LDRemDone: Int32;
  LDRemT0: Int64;

procedure LDRWReader(AArg: Pointer);
var
  V, G: Int;
begin
  while _AtomicAddInt32(@LDRemDone, 0) = 0 do
  begin
    if LDInt.TryGet(1, V) then
    begin
      { The value for key 1 never changes (only removed): any successful
        read must see the pre-remove value. }
      if V <> 777 then
      begin
        _AtomicAddInt32(@LDFails, 1);
        Exit;
      end;
    end;
    { GetItem must never raise, and reads either the value or the default. }
    G := LDInt.GetItem(1);
    if (G <> 777) and (G <> 0) then
    begin
      _AtomicAddInt32(@LDFails, 1);
      Exit;
    end;
    if (MonotonicNowNs() - LDRemT0) div 1000000 > LD_DEADLINE_MS then
    begin
      _AtomicAddInt32(@LDFails, 1);
      Exit;
    end;
  end;
end;

procedure LDRWRemover(AArg: Pointer);
var
  T0: Int64;
begin
  { Let the readers start, then remove once. }
  T0 := MonotonicNowNs();
  while (MonotonicNowNs() - T0) div 1000000 < 50 do
  begin
  end;
  if not LDInt.TryRemove(1, 777) then
    _AtomicAddInt32(@LDFails, 1);
  _AtomicAddInt32(@LDRemDone, 1);
end;

procedure TLockFreeDictNewTests.TestRemoveWhileGet;
var
  TP: array[0..2] of Int64;
  V: Int;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(True);
  AssertTrue('insert the key', LDInt.PutIfAbsent(1, 777));
  LDRemDone := 0;
  LDRemT0 := MonotonicNowNs();
  TP[0] := 0;
  TP[1] := 0;
  TP[2] := 0;
  pthread_create(@TP[0], nil, Pointer(@LDRWReader), nil);
  pthread_create(@TP[1], nil, Pointer(@LDRWReader), nil);
  pthread_create(@TP[2], nil, Pointer(@LDRWRemover), nil);
  SpawnFiber(@LDRWReader, nil);
  SpawnFiber(@LDRWReader, nil);
  SpawnFiber(@LDRWReader, nil);
  SpawnFiber(@LDRWReader, nil);
  RunSchedulerMC(4);
  pthread_join(TP[0], nil);
  pthread_join(TP[1], nil);
  pthread_join(TP[2], nil);
  AssertFalse('the key is gone', LDInt.TryGet(1, V));
  AssertEquals('empty again', 0, LDInt.Count);
  AssertEquals('no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- NEW: all-same-hash chain ----------------------------------------------- }

{ Keys (I shl 32) or I hash to zero through GCHashOf(Int64) (low 32 bits of
  (A xor (A shr 32)) are zero), so all 200 keys share one chain.  The premise
  is asserted key by key: if the hash ever differs, the test fails loudly
  instead of silently testing distinct hashes. }

procedure LDHChainWorker(AArg: Pointer);
var
  W, I: Int;
  K, Old, New: Int64;
begin
  W := Int32(AArg);
  for I := 0 to 49 do
  begin
    K := (Int64(W * 50 + I) shl 32) or Int64(W * 50 + I);
    Old := Int64(W * 50 + I) * Int64(3);
    New := Old + Int64(1);
    if not LD64.TryReplace(K, Old, New) then
      _AtomicAddInt32(@LDFails, 1);
  end;
end;

procedure TLockFreeDictNewTests.TestAllSameHashChain;
var
  I: Int;
  K, V: Int64;
  TP: array[0..3] of Int64;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(True);
  for I := 0 to 199 do
  begin
    K := (Int64(I) shl 32) or Int64(I);
    if GCHashOf(K) <> 0 then
    begin
      _AtomicAddInt32(@LDFails, 1);
      Break;
    end;
    if not LD64.PutIfAbsent(K, Int64(I) * Int64(3)) then
      _AtomicAddInt32(@LDFails, 1);
  end;
  AssertEquals('no expectation failed', 0, LDFails);
  AssertEquals('all colliding keys present', 200, LD64.Count);
  for I := 0 to 199 do
  begin
    K := (Int64(I) shl 32) or Int64(I);
    if not LD64.TryGet(K, V) then
      _AtomicAddInt32(@LDFails, 1)
    else if V <> Int64(I) * Int64(3) then
      _AtomicAddInt32(@LDFails, 1);
  end;
  AssertEquals('every colliding key reads back', 0, LDFails);
  { Concurrent replaces on distinct keys of the same chain. }
  for I := 0 to 3 do
  begin
    TP[I] := 0;
    pthread_create(@TP[I], nil, Pointer(@LDHChainWorker), Pointer(I));
  end;
  for I := 0 to 3 do
    pthread_join(TP[I], nil);
  AssertEquals('no expectation failed', 0, LDFails);
  for I := 0 to 199 do
  begin
    K := (Int64(I) shl 32) or Int64(I);
    if not LD64.TryGet(K, V) then
      _AtomicAddInt32(@LDFails, 1)
    else if V <> Int64(I) * Int64(3) + Int64(1) then
      _AtomicAddInt32(@LDFails, 1);
  end;
  for I := 0 to 199 do
  begin
    K := (Int64(I) shl 32) or Int64(I);
    if not LD64.TryRemove(K, Int64(I) * Int64(3) + Int64(1)) then
      _AtomicAddInt32(@LDFails, 1);
  end;
  AssertEquals('chain drained', 0, LD64.Count);
  AssertEquals('no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- NEW: string keys and string values ------------------------------------- }

procedure TLockFreeDictNewTests.TestStringKeysAndValues;
var
  I: Int;
  K, S, G: string;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(True);
  for I := 0 to 999 do
  begin
    K := 'k-' + IntToStr(I);
    S := 'v-' + IntToStr(I);
    if not LDStrStr.PutIfAbsent(K, S) then
      _AtomicAddInt32(@LDFails, 1);
  end;
  AssertEquals('all string keys present', 1000, LDStrStr.Count);
  for I := 0 to 999 do
  begin
    K := 'k-' + IntToStr(I);
    S := 'v-' + IntToStr(I);
    if not LDStrStr.TryGet(K, G) then
      _AtomicAddInt32(@LDFails, 1)
    else if G <> S then
      _AtomicAddInt32(@LDFails, 1);
    if LDStrStr.GetItem(K) <> S then
      _AtomicAddInt32(@LDFails, 1);
  end;
  for I := 0 to 999 do
  begin
    K := 'k-' + IntToStr(I);
    S := 'v-' + IntToStr(I);
    if not LDStrStr.TryRemove(K, S) then
      _AtomicAddInt32(@LDFails, 1);
  end;
  AssertEquals('all string keys removed', 0, LDStrStr.Count);
  AssertEquals('no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- NEW: managed values drain and free release everything ------------------- }

procedure TLockFreeDictNewTests.TestManaged_DrainAndFreeReleaseAll;
var
  I: Int;
  V, Tmp: TLFBox;
  LB: Int32;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(True);
  LB := _AtomicAddInt32(@GLFProbeLive, 0);
  for I := 0 to 199 do
    if not LDBox.PutIfAbsent(I, TLFBox.Create(I)) then
      _AtomicAddInt32(@LDFails, 1);
  if _AtomicAddInt32(@GLFProbeLive, 0) <> LB + 200 then
    _AtomicAddInt32(@LDFails, 1);
  { Drain path: remove every box through a matching expected value. }
  for I := 0 to 199 do
  begin
    V := LDBox.GetItem(I);
    if V = nil then
      _AtomicAddInt32(@LDFails, 1)
    else if V.FId <> I then
      _AtomicAddInt32(@LDFails, 1);
    V := nil;
    Tmp := TLFBox.Create(I);
    if not LDBox.TryRemove(I, Tmp) then
      _AtomicAddInt32(@LDFails, 1);
    Tmp := nil;
  end;
  AssertEquals('empty after the drain', 0, LDBox.Count);
  if LFDrain() <> 0 then
    _AtomicAddInt32(@LDFails, 1);
  if _AtomicAddInt32(@GLFProbeLive, 0) <> LB then
    _AtomicAddInt32(@LDFails, 1);
  { Destructor path: freeing a non-empty dictionary releases what is left. }
  for I := 0 to 199 do
    if not LDBox.PutIfAbsent(I, TLFBox.Create(I)) then
      _AtomicAddInt32(@LDFails, 1);
  LDBox := nil;
  if LFDrain() <> 0 then
    _AtomicAddInt32(@LDFails, 1);
  if _AtomicAddInt32(@GLFProbeLive, 0) <> LB then
    _AtomicAddInt32(@LDFails, 1);
  AssertEquals('no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- NEW: mixed random workload against a lock-protected model --------------- }

const
  LD_MIXW = 6;      { OS-thread workers, disjoint key ranges }
  LD_MIXK = 100;    { keys per worker }
  LD_MIXOPS = 2000; { operations per worker }

var
  LDMixLock: TMutex;
  LDMixMirror: TDictionary<Int, Int>;

procedure LDMixWorker(AArg: Pointer);
var
  W, I: Int;
  Base: Int;
  Seed, R1, R2, R3: Int64;
  T0: Int64;
  K, V1, Exp: Int;
  B, E: Boolean;
  MV, RV: Int;
  FB, FE: Boolean;
begin
  W := Int32(AArg);
  Base := W * LD_MIXK;
  Seed := Int64(W + 1) * Int64(1103515245) + Int64(12345);
  T0 := MonotonicNowNs();
  for I := 0 to LD_MIXOPS - 1 do
  begin
    Seed := Seed * Int64(1103515245) + Int64(12345);
    R1 := (Seed shr 16) and Int64(127);
    if R1 >= 100 then
      R1 := R1 - 100;
    Seed := Seed * Int64(1103515245) + Int64(12345);
    R2 := (Seed shr 16) and Int64(127);
    if R2 >= LD_MIXK then
      R2 := R2 - LD_MIXK;
    Seed := Seed * Int64(1103515245) + Int64(12345);
    R3 := (Seed shr 16) and Int64(1000);
    K := Base + Int(R2);
    V1 := Int(R3);
    if R1 < 40 then
    begin
      B := LDInt.PutIfAbsent(K, V1);
      LDMixLock.Lock();
      try
        E := not LDMixMirror.ContainsKey(K);
        if E then
          LDMixMirror.Add(K, V1);
      finally
        LDMixLock.Unlock();
      end;
      if B <> E then
        _AtomicAddInt32(@LDFails, 1);
    end
    else if R1 < 60 then
    begin
      LDMixLock.Lock();
      try
        if LDMixMirror.TryGetValue(K, MV) then
          Exp := MV
        else
          Exp := V1;
      finally
        LDMixLock.Unlock();
      end;
      if (I mod 3) = 0 then
        Exp := V1 + 100000;
      B := LDInt.TryReplace(K, Exp, V1);
      LDMixLock.Lock();
      try
        E := LDMixMirror.TryGetValue(K, MV) and (MV = Exp);
        if E then
          LDMixMirror.SetItem(K, V1);
      finally
        LDMixLock.Unlock();
      end;
      if B <> E then
        _AtomicAddInt32(@LDFails, 1);
    end
    else if R1 < 70 then
    begin
      LDMixLock.Lock();
      try
        if LDMixMirror.TryGetValue(K, MV) then
          Exp := MV
        else
          Exp := V1;
      finally
        LDMixLock.Unlock();
      end;
      if (I mod 3) = 0 then
        Exp := V1 + 100000;
      B := LDInt.TryRemove(K, Exp);
      LDMixLock.Lock();
      try
        E := LDMixMirror.TryGetValue(K, MV) and (MV = Exp);
        if E then
          LDMixMirror.Remove(K);
      finally
        LDMixLock.Unlock();
      end;
      if B <> E then
        _AtomicAddInt32(@LDFails, 1);
    end
    else if R1 < 85 then
    begin
      FB := LDInt.TryGet(K, RV);
      LDMixLock.Lock();
      try
        FE := LDMixMirror.TryGetValue(K, MV);
      finally
        LDMixLock.Unlock();
      end;
      if FB <> FE then
        _AtomicAddInt32(@LDFails, 1)
      else if FB and (RV <> MV) then
        _AtomicAddInt32(@LDFails, 1);
    end
    else
    begin
      LDInt.SetItem(K, V1);
      LDMixLock.Lock();
      try
        LDMixMirror.SetItem(K, V1);
      finally
        LDMixLock.Unlock();
      end;
    end;
    if (I mod 256) = 0 then
    begin
      if (MonotonicNowNs() - T0) div 1000000 > LD_DEADLINE_MS then
      begin
        _AtomicAddInt32(@LDFails, 1);
        Exit;
      end;
    end;
  end;
end;

{ Compare the dictionary against the mirror: same keys, same values. }
procedure LDMixVerify;
var
  S: TDictionary<Int, Int>;
  L: TList<Int>;
  I, K, V, MV: Int;
begin
  LDMixLock.Lock();
  try
    S := LDInt.Snapshot();
    try
      if S.Count <> LDMixMirror.Count then
      begin
        _AtomicAddInt32(@LDFails, 1);
        Exit;
      end;
      L := LDMixMirror.Keys();
      try
        for I := 0 to L.Count - 1 do
        begin
          K := L[I];
          if not LDMixMirror.TryGetValue(K, MV) then
          begin
            _AtomicAddInt32(@LDFails, 1);
            Exit;
          end;
          if not S.TryGetValue(K, V) then
          begin
            _AtomicAddInt32(@LDFails, 1);
            Exit;
          end;
          if V <> MV then
          begin
            _AtomicAddInt32(@LDFails, 1);
            Exit;
          end;
        end;
      finally
        L.Free();
      end;
    finally
      S.Free();
    end;
  finally
    LDMixLock.Unlock();
  end;
end;

procedure RunMixed;
var
  TP: array[0..5] of Int64;
  I: Int;
begin
  LDMixLock := TMutex.Create();
  LDMixMirror := TDictionary<Int, Int>.Create();
  for I := 0 to LD_MIXW - 1 do
  begin
    TP[I] := 0;
    pthread_create(@TP[I], nil, Pointer(@LDMixWorker), Pointer(I));
  end;
  for I := 0 to LD_MIXW - 1 do
    pthread_join(TP[I], nil);
  LDMixVerify();
  LDMixMirror.Free();
  LDMixMirror := nil;
  LDMixLock.Free();
  LDMixLock := nil;
end;

procedure TLockFreeDictNewTests.TestMixedWorkloadVsReference;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(False);
  RunMixed();
  AssertEquals('lock-based matches the model', 0, LDFails);
  LDTakedown();
  LDSetup(True);
  RunMixed();
  AssertEquals('lock-free matches the model', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- NEW (G5b2): remove, epoch advance, then traverse ------------------------ }

{ Gap-1 regression.  Two threads hammer PutIfAbsent/TryRemove on adjacent
  keys (adjacent hashes share one chain, so concurrent unlinks contend and
  inline unlink CASes fail) while a third advances the epoch under them
  and a fourth traverses.  Under retire-on-mark a failed inline unlink
  would leave a retired-but-linked node that EpochCollect then frees while
  linked, and the traversing thread would fault or corrupt the chain.
  Under unlink-before-retire a marked-but-unlinked node is never freed, so
  the run is safe by construction; the quiescent checks below confirm the
  chain settles (keys removable, count exact, nothing pending). }

const
  LD_RT_ITERS = 300;  { insert/remove pairs per worker }
  LD_RT_KEYS = 8;     { adjacent keys sharing one chain }

var
  LDRTStop: Int32;
  LDRTT0: Int64;

procedure LDRTRWWorker(AArg: Pointer);
var
  J, I: Int;
begin
  for J := 0 to LD_RT_ITERS - 1 do
    for I := 0 to LD_RT_KEYS - 1 do
    begin
      LDInt.PutIfAbsent(I, 7000 + I);
      LDInt.TryRemove(I, 7000 + I);
    end;
end;

procedure LDRTCollector(AArg: Pointer);
begin
  while _AtomicAddInt32(@LDRTStop, 0) = 0 do
    EpochCollect();
end;

procedure LDRTReader(AArg: Pointer);
var
  V, G, I: Int;
begin
  while _AtomicAddInt32(@LDRTStop, 0) = 0 do
  begin
    for I := 0 to LD_RT_KEYS - 1 do
    begin
      { Values never change (only removed): a visible value is the
        pre-remove one, and GetItem sees it or the default. }
      if LDInt.TryGet(I, V) then
      begin
        if V <> 7000 + I then
        begin
          _AtomicAddInt32(@LDFails, 1);
          Exit;
        end;
      end;
      G := LDInt.GetItem(I);
      if (G <> 7000 + I) and (G <> 0) then
      begin
        _AtomicAddInt32(@LDFails, 1);
        Exit;
      end;
    end;
    if (MonotonicNowNs() - LDRTT0) div 1000000 > LD_DEADLINE_MS then
    begin
      _AtomicAddInt32(@LDFails, 1);
      Exit;
    end;
  end;
end;

procedure TLockFreeDictNewTests.TestRemoveThenTraverseAfterEpochAdvance;
var
  I, V: Int;
  TP: array[0..3] of Int64;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(True);
  LDRTStop := 0;
  LDRTT0 := MonotonicNowNs();
  TP[0] := 0;
  TP[1] := 0;
  TP[2] := 0;
  TP[3] := 0;
  pthread_create(@TP[0], nil, Pointer(@LDRTRWWorker), nil);
  pthread_create(@TP[1], nil, Pointer(@LDRTRWWorker), nil);
  pthread_create(@TP[2], nil, Pointer(@LDRTCollector), nil);
  pthread_create(@TP[3], nil, Pointer(@LDRTReader), nil);
  pthread_join(TP[0], nil);
  pthread_join(TP[1], nil);
  _AtomicAddInt32(@LDRTStop, 1);
  pthread_join(TP[2], nil);
  pthread_join(TP[3], nil);
  { Quiescent: a traversal (which unlinks and retires any marked-but-still-
    linked leftover) then removal of what is present. }
  for I := 0 to LD_RT_KEYS - 1 do
    if LDInt.TryGet(I, V) then
      if not LDInt.TryRemove(I, V) then
        _AtomicAddInt32(@LDFails, 1);
  AssertEquals('empty again', 0, LDInt.Count);
  AssertEquals('no expectation failed', 0, LDFails);
  { The chain settles: reinsert and read back every key. }
  for I := 0 to LD_RT_KEYS - 1 do
    if not LDInt.PutIfAbsent(I, 8000 + I) then
      _AtomicAddInt32(@LDFails, 1);
  for I := 0 to LD_RT_KEYS - 1 do
  begin
    if not LDInt.TryGet(I, V) then
      _AtomicAddInt32(@LDFails, 1)
    else if V <> 8000 + I then
      _AtomicAddInt32(@LDFails, 1);
  end;
  for I := 0 to LD_RT_KEYS - 1 do
    if not LDInt.TryRemove(I, 8000 + I) then
      _AtomicAddInt32(@LDFails, 1);
  AssertEquals('no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
end;

{ --- NEW (G5b2): replace racing with concurrent remove ----------------------- }

{ Gap-2 regression.  A replacer and a remover race on one boxed value:
  when the cell CAS wins on an already-marked node, the new cell is
  node-owned (freed by FreeNode) while the detached old cell is retired
  exactly once.  Retiring the new cell as well would free it twice, which
  destroys its box twice: the live count catches that even when the heap
  survives, and a torn chain would fail the quiescent checks. }

const
  LD_RR_ITERS = 300;  { race rounds per worker }

procedure LDRRReplacer(AArg: Pointer);
var
  J: Int;
  Cur, NewB: TLFBox;
begin
  for J := 0 to LD_RR_ITERS - 1 do
  begin
    if LDBox.TryGet(1, Cur) then
    begin
      NewB := TLFBox.Create(100000 + J);
      LDBox.TryReplace(1, Cur, NewB);
      NewB := nil;
      Cur := nil;
    end;
  end;
end;

procedure LDRRRemover(AArg: Pointer);
var
  J: Int;
  Cur, Fresh: TLFBox;
begin
  for J := 0 to LD_RR_ITERS - 1 do
  begin
    if LDBox.TryGet(1, Cur) then
    begin
      LDBox.TryRemove(1, Cur);
      Cur := nil;
    end;
    Fresh := TLFBox.Create(J);
    LDBox.PutIfAbsent(1, Fresh);
    Fresh := nil;
  end;
end;

procedure TLockFreeDictNewTests.TestReplaceRaceWithConcurrentRemove;
var
  TP: array[0..1] of Int64;
  V: TLFBox;
  LB: Int32;
begin
  AssertEquals('drain leaves nothing', 0, LFDrain());
  LDSetup(True);
  LB := _AtomicAddInt32(@GLFProbeLive, 0);
  if not LDBox.PutIfAbsent(1, TLFBox.Create(-1)) then
    _AtomicAddInt32(@LDFails, 1);
  TP[0] := 0;
  TP[1] := 0;
  pthread_create(@TP[0], nil, Pointer(@LDRRReplacer), nil);
  pthread_create(@TP[1], nil, Pointer(@LDRRRemover), nil);
  pthread_join(TP[0], nil);
  pthread_join(TP[1], nil);
  { Quiescent: whatever box survives is live, the key removes cleanly,
    and every destroyed box was destroyed exactly once. }
  V := LDBox.GetItem(1);
  if V <> nil then
  begin
    if not LDBox.TryRemove(1, V) then
      _AtomicAddInt32(@LDFails, 1);
    V := nil;
  end;
  AssertEquals('empty again', 0, LDBox.Count);
  AssertEquals('no expectation failed', 0, LDFails);
  LDTakedown();
  AssertEquals('nothing pending', 0, LFDrain());
  if _AtomicAddInt32(@GLFProbeLive, 0) <> LB then
    AssertEquals('every box destroyed exactly once', LB,
      _AtomicAddInt32(@GLFProbeLive, 0));
end;

initialization
  RegisterTest(TLockFreeDictFactoryTests);
  RegisterTest(TLockFreeDictNewTests);

end.
