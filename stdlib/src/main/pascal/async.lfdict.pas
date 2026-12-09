{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ TLockFreeDictionary<K, V>: a lock-free concurrent dictionary implementing
  IConcurrentDictionary<K, V> (async.collections).  Harris-Michael sorted
  singly-linked list (sorted by the Int64 key hash; equal hashes in insertion
  order), reclaimed through async.reclaim epochs.  Card G5b; design record
  docs/lock-free-design.adoc ("Harris-Michael list", G5b revision).

  NODE LAYOUT.  A node is TLDictNode<K, V> (Free, Hash, Key, Cell, Next),
  allocated with GetMem.  Key is immutable once linked; Cell points at a
  separately allocated heap value-cell (TLDictCell<V>: Free, Value) holding
  the value.  Cells are IMMUTABLE once published: a replace allocates a new
  pre-filled cell and swings the Cell pointer; the old cell's contents are
  never written after the publishing CAS.  Next carries the Harris-Michael
  mark in its LOW bit for logical deletion.  The low bit is free because
  GetMem returns 16-byte aligned pointers
  (docs/concurrent-allocator-design.adoc, alignment guarantee).  Every node
  and every cell is ZeroMem'd right after GetMem (which does not zero
  memory): without it a node holding a managed K (or a cell holding a
  managed V, or the interface Free field) would start with a wild value
  whose first assignment releases a garbage reference (the same reason
  async.ring zeroes its slot buffer and async.lfqueue zeroes its nodes).

  KEY EQUALITY (verify-first resolution).  There is no key comparer anywhere
  in the IConcurrentDictionary contract: the constructor takes only the
  VALUE comparer, and TDictionary<K, V> (which the lock-based dictionary
  wraps) compares keys with '=' and hashes them with GCHashOf.  This class
  does the same: the node Hash is Int64(GCHashOf(AKey)) and a key matches
  when the hashes are equal and the keys are '='-equal.  The value comparer
  decides TryReplace/TryRemove equality only, exactly as on
  TConcurrentDictionary<K, V>; SetItem ignores it.

  ATOMICS.  Only runtime.atomic routines are used (lane decision: no inline
  asm).  No acquire-load, release-store or standalone fence exists there, so
  every shared-word access uses a full-barrier atomic, which is strictly
  stronger than the acquire/release the protocol needs: loads read through
  _AtomicAddInt64(Addr, 0) (stands in for acquire), publishes go through
  _AtomicCASPtr (stands in for release).  The cell write happens-before the
  linking/cell CAS (the CAS is a full barrier after the write), and the
  cell/Key read happens-after the Next/Cell load (the add-zero is a full
  barrier before the read), so ARC retain and release on a managed K or V
  are ordered by the link.  A managed value is copied out from under the
  epoch pin and handed to the caller only on success paths; a copy made for
  a failed CAS is discarded (its reference released when the local goes out
  of scope) -- never handed out.  Tag/untag of the mark bit is plain
  Pointer <-> Int64 arithmetic (or 1 / and not 1, masked before
  dereference); a marked word is never dereferenced, and a shared word is
  changed only through _AtomicCASPtr.

  LINEARISATION POINTS.
  - PutIfAbsent True (insert): the winning predecessor/FHead link CAS.
    PutIfAbsent False: the Find that observed the unmarked equal key.
  - TryReplace True: the winning Cell CAS, with the post-win check that the
    node is still unmarked (a marked node means a concurrent TryRemove won
    the race: the new cell is discarded and False is returned -- the key was
    logically absent at the mark).  TryReplace False on mismatch/absent: the
    cell copy (mismatch) or the Find (absent).
  - TryRemove True: the marking CAS on Next.  TryRemove False: the Find
    (absent) or the cell copy (mismatch).
  - SetItem replace case: the winning Cell CAS (same post-win validation as
    TryReplace); insert case: the winning link CAS.  Last-writer-wins.
  - TryGet True: the cell-contents copy point.  A reader that loaded the
    cell pointer before a concurrent replace/remove copies the old contents
    (still alive: the reader is pinned), which linearises before that
    operation; a reader that loads after copies the new contents, which
    linearises after.  TryGet False: the Find that missed.
  - Snapshot has no single linearisation point (see below).

  RECLAMATION RULE.  A node or cell is retired only after it is unreachable
  from shared structure, OR (for a replaced cell) after it has been
  detached from its node by the winning cell CAS while the reader protocol
  keeps it safe: readers pinned across the CAS still copy from it, and it
  is freed only after every such participant has unpinned (two epoch
  advances).  In detail:
  - Replaced old cells (C1) are retired only after the winning cell CAS,
    and only when the post-win check finds the node still unmarked.
  - A new cell that loses its race because the node is marked (concurrent
    TryRemove won) is retired immediately; it was never published.
  - A removed node is retired after its marking CAS (its unlink is
    best-effort); the free proc loads the node's CURRENT cell pointer and
    releases that cell's contents under the free (single-threaded at free
    time), then frees the cell and the node.
  - A cell or node that was allocated but never published (insert
    present-key loss, replace absent/mismatch loss, link-CAS loss) is freed
    directly, never retired: no other thread can know its address.
  Retired cells are never written, only released-and-freed at free time;
  retired nodes likewise (their Cell word is read, never stored to).
  The free proc runs on whichever thread collects, touches only the retired
  block, and never pins.

  RETIRE-PROC LIMIT (verify-first, stated choice).  A generic routine cannot
  be named as a procedural value (a specialization in expression position
  does not parse -- verified by probe against the snapshot-6 compiler; the
  same limit is recorded in async.lfqueue), so the typed releases cannot be
  free procs.  Instead each node and cell carries, at offset 0, the owning
  dictionary's releaser (IFreeLDict, implemented once per (K, V) by the
  generic TFreeLDict<K, V>, which does the typed releases).  The two
  module-level retire procs (FreeLDictNode, FreeLDictCell) are non-generic:
  they read only the offset-0 interface field and delegate.  The releaser
  object is stateless (it interprets only APtr) and lives as long as any
  node or cell references it, so epoch freeing after dictionary destruction
  stays safe.  The destructor path is single-threaded generic code and
  releases directly (no helper, no retire).

  FIBRES.  Each operation pins the epoch, performs a bounded number of
  atomic steps plus Harris search/unlink CASes, and unpins without parking
  -- never FiberYield, sleep, I/O or wait between EpochPin and EpochUnpin --
  so dictionary operations are safe to call from a fibre (a fibre can
  migrate between OS threads between two operations, but never inside one
  pinned region, which contains no park point; the [NativeTLS] participant
  record is therefore stable for the whole region).  The value comparer
  runs under the pin on the replace/remove paths: it must be bounded and
  must not park, by the same rule.  Allocation under the pin (node/cell
  GetMem, snapshot TDictionary growth, the retire-list node inside
  EpochRetire) is not parking and is used by async.lfqueue the same way.

  Count is an atomic increment on link and decrement on mark; advisory under
  concurrency, exact when quiescent.  Snapshot traverses under one pin and
  copies each unmarked node's key and cell contents into a TDictionary the
  caller owns: weakly consistent (entries may come from different instants),
  NOT the lock-based point-in-time copy -- stated in
  docs/concurrency-guide.adoc.  The destructor is single-threaded by
  contract: it frees the reachable chain directly (releasing each key and
  each current cell contents first) and leaves retired blocks to the epoch
  scheme; using the dictionary after Free is a caller bug. }

unit async.lfdict;

interface

uses
  SysUtils, async.errors, async.collections, generics.collections,
  generics.defaults, async.reclaim, runtime.atomic;

type
  { Non-generic retire helper.  Implemented once per (K, V) by
    TFreeLDict<K, V> below; stored at offset 0 of every node and cell so the
    two module-level retire procs (which must be non-generic -- see the unit
    header) can delegate the typed releases. }
  IFreeLDict = interface
    { Release the contents of a retired node block (its current cell's
      value, the cell, and the key) and free the block. }
    procedure FreeNode(APtr: Pointer);
    { Release the contents of a retired cell block and free the block. }
    procedure FreeCell(APtr: Pointer);
  end;

  { Fixed header shared by node and cell blocks: the releaser at offset 0.
    The module-level retire procs read only this prefix. }
  PLDictBlockHeader = ^TLDictBlockHeader;
  TLDictBlockHeader = record
    Free: IFreeLDict;
  end;

  { One heap value-cell.  Value is written once before the cell is published
    and never written again (cells are immutable once published). }
  TLDictCell<V> = record
    Free: IFreeLDict;   { offset 0: the owning dictionary's releaser }
    Value: V;
  end;

  { One chain node.  Key is immutable once linked; Cell is changed only by
    the cell CAS; Next is a shared word (add-zero reads, CAS writes only)
    with the Harris-Michael mark in its low bit. }
  TLDictNode<K, V> = record
    Free: IFreeLDict;   { offset 0: the owning dictionary's releaser }
    Hash: Int64;        { Int64(GCHashOf(Key)); immutable once linked }
    Key: K;             { immutable once linked }
    Cell: Pointer;      { ^TLDictCell<V>; the current value-cell }
    Next: Pointer;      { next node; low bit set when logically removed }
  end;

  { The per-(K, V) releaser: stateless, interprets only APtr. }
  TFreeLDict<K, V> = class(IFreeLDict)
  public
    procedure FreeNode(APtr: Pointer);
    procedure FreeCell(APtr: Pointer);
  end;

  { Lock-free concurrent dictionary.  See the unit header above for the
    protocol, the linearisation points, the ordering argument and the
    reclamation rule. }
  TLockFreeDictionary<K, V> = class(IConcurrentDictionary<K, V>)
  private
    FHead: Pointer;               { first node or nil; shared, atomic only }
    FCount: Int64;                { entries; atomic, advisory under races }
    FComparer: IEqualityComparer<V>;
    FFree: IFreeLDict;            { releaser stored into every node/cell }
    { Harris search under the caller's pin: unlinks marked nodes it passes
      and returns the predecessor (nil when the head) and the first node at
      or after (AHash, AKey) -- nil, a node with greater Hash, or the
      unmarked node with equal Hash and '='-equal Key. }
    procedure Find(const AHash: Int64; const AKey: K; out APred: Pointer;
      out ACurr: Pointer);
    { Allocate a pre-filled cell (never published yet; caller-owned). }
    function AllocCell(const AValue: V): Pointer;
    { Allocate a node shell: filled except Cell (nil); caller-owned. }
    function AllocNodeShell(const AKey: K; AHash: Int64): Pointer;
    { Free a never-published cell directly (typed release, no retire). }
    procedure DiscardCell(ACell: Pointer);
    { Free a never-published node shell directly: releases the key only;
      the Cell field is untouched (owned elsewhere on every path that calls
      this). }
    procedure DiscardNodeShell(ANode: Pointer);
    { Free a never-published node with its never-published cell. }
    procedure DiscardNode(ANode: Pointer);
  public
    { AValueComparer decides TryReplace/TryRemove equality; nil raises
      EConcurrencyError. }
    constructor Create(AValueComparer: IEqualityComparer<V>);
    { Single-threaded by contract.  Frees the reachable chain directly
      (releasing each key and each current cell contents); retired blocks
      are left to the epoch scheme. }
    destructor Destroy; override;
    { Insert when AKey is absent; True when inserted. }
    function PutIfAbsent(const AKey: K; const AValue: V): Boolean;
    { Replace the value of AKey with ANewValue when it equals AExpected;
      True when replaced. }
    function TryReplace(const AKey: K; const AExpected: V;
      const ANewValue: V): Boolean;
    { Remove AKey when its value equals AExpected; True when removed. }
    function TryRemove(const AKey: K; const AExpected: V): Boolean;
    { Read the value of AKey; False (and the zero value of V) when absent.
      Never raises. }
    function TryGet(const AKey: K; out AValue: V): Boolean;
    { The value of AKey, or the zero value of V when AKey is absent.  Never
      raises for a missing key. }
    function GetItem(const AKey: K): V;
    { Unconditional last-writer-wins upsert.  Ignores the value comparer. }
    procedure SetItem(const AKey: K; const AValue: V);
    { A weakly consistent copy of the contents; the caller owns it. }
    function Snapshot: TDictionary<K, V>;
    function GetCount: Int32;
    property Count: Int32 read GetCount;
    property Items[const AKey: K]: V read GetItem write SetItem; default;
  end;

implementation

{ True when the low (mark) bit of a Next word is set.  Marked words are
  never dereferenced; they are masked with LDictUnmarked first. }
function LDictIsMarked(ANext: Pointer): Boolean;
begin
  Result := (Int64(ANext) and Int64(1)) <> 0;
end;

{ Set the mark bit (logical deletion).  Only stored through _AtomicCASPtr. }
function LDictMark(ANext: Pointer): Pointer;
begin
  Result := Pointer(Int64(ANext) or Int64(1));
end;

{ Clear the mark bit.  Applied to every word before it is stored into a
  Next field or FHead, and before dereference. }
function LDictUnmarked(ANext: Pointer): Pointer;
begin
  Result := Pointer(Int64(ANext) and not Int64(1));
end;

{ Frees one retired node: releases its current cell's contents and the cell,
  releases the key, then frees the node.  Non-generic by necessity (a
  generic routine cannot be named as a procedural value for EpochRetire), so
  it reads only the offset-0 releaser field and delegates the typed work to
  the per-(K, V) helper.  Runs on the collecting thread; touches only the
  retired block. }
procedure FreeLDictNode(APtr: Pointer);
var
  B: PLDictBlockHeader;
  H: IFreeLDict;
begin
  B := APtr;
  H := B^.Free;
  H.FreeNode(APtr);
  H := nil;
end;

{ Frees one retired cell: releases its contents, then frees the cell.
  Non-generic; delegates as FreeLDictNode does. }
procedure FreeLDictCell(APtr: Pointer);
var
  B: PLDictBlockHeader;
  H: IFreeLDict;
begin
  B := APtr;
  H := B^.Free;
  H.FreeCell(APtr);
  H := nil;
end;

procedure TFreeLDict<K, V>.FreeNode(APtr: Pointer);
var
  N: ^TLDictNode<K, V>;
  C: ^TLDictCell<V>;
  EmptyK: K;
  EmptyV: V;
begin
  N := APtr;
  C := N^.Cell;
  if C <> nil then
  begin
    C^.Value := EmptyV;
    C^.Free := nil;
    FreeMem(C);
  end;
  N^.Key := EmptyK;
  N^.Free := nil;
  FreeMem(N);
end;

procedure TFreeLDict<K, V>.FreeCell(APtr: Pointer);
var
  C: ^TLDictCell<V>;
  EmptyV: V;
begin
  C := APtr;
  C^.Value := EmptyV;
  C^.Free := nil;
  FreeMem(C);
end;

constructor TLockFreeDictionary<K, V>.Create(
  AValueComparer: IEqualityComparer<V>);
begin
  inherited Create();
  if AValueComparer = nil then
    raise EConcurrencyError.Create(
      'TLockFreeDictionary.Create: the value comparer is nil');
  Self.FComparer := AValueComparer;
  Self.FFree := TFreeLDict<K, V>.Create();
  Self.FHead := nil;
  Self.FCount := 0;
end;

destructor TLockFreeDictionary<K, V>.Destroy;
var
  Curr, Next, CellP: Pointer;
  N: ^TLDictNode<K, V>;
  C: ^TLDictCell<V>;
  EmptyK: K;
  EmptyV: V;
begin
  Curr := Self.FHead;
  while Curr <> nil do
  begin
    N := Curr;
    Next := N^.Next;
    CellP := N^.Cell;
    C := CellP;
    C^.Value := EmptyV;
    C^.Free := nil;
    FreeMem(C);
    N^.Key := EmptyK;
    N^.Free := nil;
    FreeMem(N);
    Curr := LDictUnmarked(Next);
  end;
  Self.FHead := nil;
  { Retired blocks carry no owner; free what the epoch scheme already
    covers (as in TLockFreeQueue.Destroy). }
  EpochCollect();
  inherited Destroy();
end;

procedure TLockFreeDictionary<K, V>.Find(const AHash: Int64; const AKey: K;
  out APred: Pointer; out ACurr: Pointer);
var
  Pred, Curr, Succ: Pointer;
  P, N: ^TLDictNode<K, V>;
  Restart: Boolean;
begin
  Restart := True;
  while Restart do
  begin
    Restart := False;
    Pred := nil;
    Curr := Pointer(_AtomicAddInt64(@Self.FHead, 0));
    while (Curr <> nil) and (not Restart) do
    begin
      N := Curr;
      Succ := Pointer(_AtomicAddInt64(@N^.Next, 0));
      if LDictIsMarked(Succ) then
      begin
        { Physically unlink the marked node, then keep scanning from its
          successor without advancing the predecessor. }
        if Pred = nil then
          Restart := not _AtomicCASPtr(@Self.FHead, Curr,
            LDictUnmarked(Succ))
        else
        begin
          P := Pred;
          Restart := not _AtomicCASPtr(@P^.Next, Curr,
            LDictUnmarked(Succ));
        end;
        if not Restart then
          Curr := LDictUnmarked(Succ);
      end
      else if N^.Hash > AHash then
      begin
        { Past the insertion point (chains sort by hash). }
        Break;
      end
      else if N^.Hash = AHash then
      begin
        if N^.Key = AKey then
        begin
          { Unmarked equal-hash equal-key node: the match. }
          Break;
        end;
        Pred := Curr;
        Curr := Succ;
      end
      else
      begin
        Pred := Curr;
        Curr := Succ;
      end;
    end;
  end;
  APred := Pred;
  ACurr := Curr;
end;

function TLockFreeDictionary<K, V>.AllocCell(const AValue: V): Pointer;
var
  C: ^TLDictCell<V>;
  CS: TLDictCell<V>;
begin
  C := GetMem(SizeOf(CS));
  ZeroMem(C, SizeOf(CS));
  C^.Free := Self.FFree;
  C^.Value := AValue;
  Result := C;
end;

function TLockFreeDictionary<K, V>.AllocNodeShell(const AKey: K;
  AHash: Int64): Pointer;
var
  N: ^TLDictNode<K, V>;
  NS: TLDictNode<K, V>;
begin
  N := GetMem(SizeOf(NS));
  ZeroMem(N, SizeOf(NS));
  N^.Free := Self.FFree;
  N^.Hash := AHash;
  N^.Key := AKey;
  N^.Cell := nil;
  N^.Next := nil;
  Result := N;
end;

procedure TLockFreeDictionary<K, V>.DiscardCell(ACell: Pointer);
var
  C: ^TLDictCell<V>;
  EmptyV: V;
begin
  C := ACell;
  C^.Value := EmptyV;
  C^.Free := nil;
  FreeMem(C);
end;

procedure TLockFreeDictionary<K, V>.DiscardNodeShell(ANode: Pointer);
var
  N: ^TLDictNode<K, V>;
  EmptyK: K;
begin
  N := ANode;
  N^.Key := EmptyK;
  N^.Free := nil;
  FreeMem(N);
end;

procedure TLockFreeDictionary<K, V>.DiscardNode(ANode: Pointer);
var
  N: ^TLDictNode<K, V>;
  Cell: Pointer;
begin
  N := ANode;
  Cell := N^.Cell;
  N^.Cell := nil;
  DiscardNodeShell(ANode);
  if Cell <> nil then
    DiscardCell(Cell);
end;

function TLockFreeDictionary<K, V>.PutIfAbsent(const AKey: K;
  const AValue: V): Boolean;
var
  Node: Pointer;
  NN, N, P: ^TLDictNode<K, V>;
  H: Int64;
  Pred, Curr, Succ: Pointer;
begin
  { Allocate the node with its pre-filled cell BEFORE pinning. }
  H := Int64(GCHashOf(AKey));
  Node := AllocNodeShell(AKey, H);
  NN := Node;
  NN^.Cell := AllocCell(AValue);
  EpochPin();
  try
    while True do
    begin
      Find(H, AKey, Pred, Curr);
      if Curr <> nil then
      begin
        N := Curr;
        if N^.Hash = H then
        begin
          { Equal hash means the key matched (Find scans past equal-hash
            keys that differ).  A marked node is logically gone: retry so
            Find unlinks it; otherwise the key is present. }
          Succ := Pointer(_AtomicAddInt64(@N^.Next, 0));
          if not LDictIsMarked(Succ) then
          begin
            { Present and live: the node and cell were never published. }
            DiscardNode(Node);
            Result := False;
            Exit;
          end;
        end;
      end;
      { Absent (or only a marked shadow): link the node in. }
      NN^.Next := LDictUnmarked(Curr);
      if Pred = nil then
      begin
        if _AtomicCASPtr(@Self.FHead, Curr, Node) then
        begin
          _AtomicAddInt64(@Self.FCount, 1);
          Result := True;
          Exit;
        end;
      end
      else
      begin
        P := Pred;
        if _AtomicCASPtr(@P^.Next, Curr, Node) then
        begin
          _AtomicAddInt64(@Self.FCount, 1);
          Result := True;
          Exit;
        end;
      end;
      { Lost the link race (or spun past a fresh mark): retry. The node
        and its cell stay owned by this attempt. }
    end;
  finally
    EpochUnpin();
  end;
end;

function TLockFreeDictionary<K, V>.TryReplace(const AKey: K;
  const AExpected: V; const ANewValue: V): Boolean;
var
  C2: Pointer;
  H: Int64;
  Pred, Curr, Succ, C1P: Pointer;
  N: ^TLDictNode<K, V>;
  C1: ^TLDictCell<V>;
  Cur, Empty: V;
begin
  { Allocate the new pre-filled cell BEFORE pinning. }
  C2 := AllocCell(ANewValue);
  H := Int64(GCHashOf(AKey));
  EpochPin();
  try
    while True do
    begin
      Find(H, AKey, Pred, Curr);
      if Curr = nil then
      begin
        DiscardCell(C2);
        Result := False;
        Exit;
      end;
      N := Curr;
      if N^.Hash <> H then
      begin
        { First node past the key: absent.  The cell never published. }
        DiscardCell(C2);
        Result := False;
        Exit;
      end;
      Succ := Pointer(_AtomicAddInt64(@N^.Next, 0));
      if not LDictIsMarked(Succ) then
      begin
        C1P := Pointer(_AtomicAddInt64(@N^.Cell, 0));
        C1 := C1P;
        { Copy the current value under the pin, compare, and swing the cell
          pointer -- the whole read-compare-CAS under this one pin, so a
          preempted holder stays pinned and a retired cell cannot be freed
          and reused under it (no ABA). }
        Cur := C1^.Value;
        if not Self.FComparer.Equals(Cur, AExpected) then
        begin
          Cur := Empty;
          DiscardCell(C2);
          Result := False;
          Exit;
        end;
        Cur := Empty;
        if _AtomicCASPtr(@N^.Cell, C1P, C2) then
        begin
          { Won the cell CAS: validate the node is still unmarked.  A mark
            means a concurrent TryRemove linearized first -- the key is
            logically absent, so discard the new cell and report False. }
          Succ := Pointer(_AtomicAddInt64(@N^.Next, 0));
          if not LDictIsMarked(Succ) then
          begin
            EpochRetire(C1P, @FreeLDictCell);
            Result := True;
            Exit;
          end;
          EpochRetire(C2, @FreeLDictCell);
          Result := False;
          Exit;
        end;
        { Lost the cell race to a concurrent replacer: retry with the same
          cell. }
      end;
      { Marked node, or lost race: retry the search. }
    end;
  finally
    EpochUnpin();
  end;
end;

function TLockFreeDictionary<K, V>.TryRemove(const AKey: K;
  const AExpected: V): Boolean;
var
  H: Int64;
  Pred, Curr, Succ: Pointer;
  P, N: ^TLDictNode<K, V>;
  C1: ^TLDictCell<V>;
  Cur, Empty: V;
begin
  H := Int64(GCHashOf(AKey));
  EpochPin();
  try
    while True do
    begin
      Find(H, AKey, Pred, Curr);
      if Curr = nil then
      begin
        Result := False;
        Exit;
      end;
      N := Curr;
      if N^.Hash <> H then
      begin
        Result := False;
        Exit;
      end;
      Succ := Pointer(_AtomicAddInt64(@N^.Next, 0));
      if not LDictIsMarked(Succ) then
      begin
        C1 := Pointer(_AtomicAddInt64(@N^.Cell, 0));
        Cur := C1^.Value;
        if not Self.FComparer.Equals(Cur, AExpected) then
        begin
          Cur := Empty;
          Result := False;
          Exit;
        end;
        Cur := Empty;
        { The marking CAS is the linearisation point: from here the key is
          logically absent even before the unlink below. }
        if _AtomicCASPtr(@N^.Next, Succ, LDictMark(Succ)) then
        begin
          { Best-effort unlink; a later Find unlinks what this misses. }
          if Pred = nil then
            _AtomicCASPtr(@Self.FHead, Curr, LDictUnmarked(Succ))
          else
          begin
            P := Pred;
            _AtomicCASPtr(@P^.Next, Curr, LDictUnmarked(Succ));
          end;
          _AtomicAddInt64(@Self.FCount, -1);
          EpochRetire(Curr, @FreeLDictNode);
          Result := True;
          Exit;
        end;
      end;
      { Marked node, value mismatch handled above, or lost mark race:
        retry the search. }
    end;
  finally
    EpochUnpin();
  end;
end;

function TLockFreeDictionary<K, V>.TryGet(const AKey: K;
  out AValue: V): Boolean;
var
  H: Int64;
  Pred, Curr, CellP: Pointer;
  N: ^TLDictNode<K, V>;
  C: ^TLDictCell<V>;
  Empty: V;
begin
  H := Int64(GCHashOf(AKey));
  EpochPin();
  try
    Find(H, AKey, Pred, Curr);
    if Curr = nil then
    begin
      { A miss clears, as TDictionary.TryGetValue does. }
      AValue := Empty;
      Result := False;
      Exit;
    end;
    N := Curr;
    if N^.Hash <> H then
    begin
      AValue := Empty;
      Result := False;
      Exit;
    end;
    { The match was unmarked when Find checked it; a mark that lands after
      still leaves the old contents intact for this pinned copy, which then
      linearises before the remove.  Marked nodes are never reached here
      with their cell touched: Find skips them without dereferencing. }
    CellP := Pointer(_AtomicAddInt64(@N^.Cell, 0));
    C := CellP;
    AValue := C^.Value;
    Result := True;
  finally
    EpochUnpin();
  end;
end;

function TLockFreeDictionary<K, V>.GetItem(const AKey: K): V;
begin
  { TryGet zeroes the out value on a miss, so this never raises: an absent
    key reads as the zero value of V. }
  TryGet(AKey, Result);
end;

procedure TLockFreeDictionary<K, V>.SetItem(const AKey: K; const AValue: V);
var
  Node, C2: Pointer;
  NN, P, N: ^TLDictNode<K, V>;
  H: Int64;
  Pred, Curr, Succ, C1P: Pointer;
  NeedFresh: Boolean;
begin
  H := Int64(GCHashOf(AKey));
  { The node shell is allocated once and reused across outer attempts; the
    cell is fresh per attempt (a marked loss retires it). }
  Node := AllocNodeShell(AKey, H);
  while True do
  begin
    C2 := AllocCell(AValue);
    NN := Node;
    NN^.Cell := C2;
    NeedFresh := False;
    EpochPin();
    try
      while not NeedFresh do
      begin
        Find(H, AKey, Pred, Curr);
        N := nil;
        if Curr <> nil then
        begin
          P := Curr;
          if P^.Hash = H then
            N := Curr;
        end;
        if N = nil then
        begin
          { Absent: link the node with its cell. }
          NN^.Next := LDictUnmarked(Curr);
          if Pred = nil then
          begin
            if _AtomicCASPtr(@Self.FHead, Curr, Node) then
            begin
              _AtomicAddInt64(@Self.FCount, 1);
              Exit;
            end;
          end
          else
          begin
            P := Pred;
            if _AtomicCASPtr(@P^.Next, Curr, Node) then
            begin
              _AtomicAddInt64(@Self.FCount, 1);
              Exit;
            end;
          end;
          { Lost the link race: the node and its cell stay owned by this
            attempt; retry the search. }
        end
        else
        begin
          { Present: same cell CAS plus post-win mark validation as
            TryReplace, without the value comparison. }
          C1P := Pointer(_AtomicAddInt64(@N^.Cell, 0));
          if _AtomicCASPtr(@N^.Cell, C1P, C2) then
          begin
            Succ := Pointer(_AtomicAddInt64(@N^.Next, 0));
            if not LDictIsMarked(Succ) then
            begin
              EpochRetire(C1P, @FreeLDictCell);
              DiscardNodeShell(Node);
              Exit;
            end;
            { Marked: a concurrent TryRemove won.  Retire the new cell,
              unpin, and retry as an insert with a fresh cell -- the key
              may be gone. }
            EpochRetire(C2, @FreeLDictCell);
            NN^.Cell := nil;
            NeedFresh := True;
          end;
          { Lost the cell race: retry with the same cell. }
        end;
      end;
    finally
      EpochUnpin();
    end;
  end;
end;

function TLockFreeDictionary<K, V>.Snapshot: TDictionary<K, V>;
var
  S: TDictionary<K, V>;
  Curr, Succ, CellP: Pointer;
  N: ^TLDictNode<K, V>;
  C: ^TLDictCell<V>;
  Tmp, Empty: V;
begin
  S := TDictionary<K, V>.Create();
  EpochPin();
  try
    { One pinned traversal, copying each unmarked node's key and current
      cell contents.  No linearisation point: entries may come from
      different instants (weakly consistent), unlike the lock-based
      point-in-time copy. }
    Curr := Pointer(_AtomicAddInt64(@Self.FHead, 0));
    while Curr <> nil do
    begin
      N := Curr;
      Succ := Pointer(_AtomicAddInt64(@N^.Next, 0));
      if not LDictIsMarked(Succ) then
      begin
        CellP := Pointer(_AtomicAddInt64(@N^.Cell, 0));
        C := CellP;
        Tmp := C^.Value;
        S.SetItem(N^.Key, Tmp);
        Tmp := Empty;
      end;
      Curr := LDictUnmarked(Succ);
    end;
  finally
    EpochUnpin();
  end;
  Result := S;
end;

function TLockFreeDictionary<K, V>.GetCount: Int32;
begin
  Result := Int32(_AtomicAddInt64(@Self.FCount, 0));
end;

end.
