{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ TLockFreeQueue<T>: unbounded non-blocking multi-producer multi-consumer
  queue (Michael-Scott protocol; see docs/lock-free-design.adoc, "Michael-
  Scott queue protocol").  Nodes are reclaimed through async.reclaim epochs:
  TryDequeue retires the unlinked head, and the epoch scheme frees it once
  no pinned participant can still reach it.

  NODE LAYOUT.  A node is TQueueNode<T> (Next, then Value), allocated with
  GetMem — the record allocation routine the stdlib uses (async.ring and
  async.deque both use GetMem/FreeMem; the _BlaiseGetMem/_BlaiseFreeMem
  names from docs/concurrent-allocator-design.adoc are the RTL-internal
  entry points, not stdlib calls).  The constructor links a dummy node: it
  holds no item, so FHead always points at a dummy and FHead^.Next at the
  first live node (nil when the queue is empty).  Every node is ZeroMem'd
  right after GetMem (which does not zero memory): without it a node
  holding a managed T would start with a wild Value whose first assignment
  releases a garbage reference (async.ring zeroes its slot buffer for the
  same reason).  The dummy's Value is then explicitly assigned the default
  (managed types: nil).  Every Enqueue assigns the new node's Value before
  the linking CAS, so a node reachable through FHead/FTail always carries
  a fully written value.

  ATOMICS.  Only runtime.atomic routines are used (lane decision: no inline
  asm).  No acquire-load, release-store or standalone fence exists there, so
  every shared-word access uses a full-barrier atomic, which is strictly
  stronger than the acquire/release the protocol needs (x86-64 locked ops,
  arm64 LSE AL ops; see the G0 atomics table in docs/lock-free-design.adoc):
  loads read through _AtomicAddInt64(Addr, 0) (stands in for acquire),
  publishes go through _AtomicCASPtr (stands in for release).  The value
  write happens-before the Next/Head publish (the CAS is a full barrier
  after the write), and the value read happens-after the Next load (the
  add-zero is a full barrier before the read), so ARC retain and release on
  managed T are ordered by the link.  A managed value is copied out from
  under the epoch pin and handed to the caller only after the CAS that
  unlinks its node succeeds; a copy made for a CAS that fails is discarded
  (its reference released when the local goes out of scope) — never handed
  out, never cleared from the node.

  LINEARISATION POINTS.  A successful Enqueue linearises at the winning
  tail.Next CAS (nil -> node), which publishes the value; the best-effort
  FTail swing that follows touches only the lagging pointer, so no observer
  can distinguish the swing from the link.  A successful TryDequeue
  linearises at the winning FHead CAS (head -> next): at that instant the
  item leaves the queue and ownership of one reference moves to the caller.
  A False TryDequeue (empty) linearises at the head.Next load that observed
  nil while head = tail.  Helping swings (Enqueue linking onto a lagging
  tail, TryDequeue advancing a lagging tail) perform no linearising step:
  they only move FTail towards a link another thread already linearised.

  RECLAMATION RULE.  Only the old dummy head is ever retired, and only after
  the FHead CAS that unlinked it — so it is unreachable from shared state
  before EpochRetire runs.  The old head became a dummy through an earlier
  dequeue, which cleared its Value at that time (and the initial dummy
  starts cleared), so a retired node never holds a live managed reference:
  the free proc is plain FreeMem, and "releases the node's value" is
  satisfied by the clear at dequeue time, stated here so the non-generic
  free proc stays correct.  (A generic free proc cannot be passed to
  EpochRetire: a generic routine cannot be named as a procedural value, so
  the retire-time work must be type-independent.)  The free proc runs on
  whichever thread collects, touches only the retired node, and never pins.
  Retired nodes carry no owner: the destructor does not free them (the epoch
  scheme does, at the latest at process exit); it only calls EpochCollect
  to free what is already safe.  The destructor itself is single-threaded
  by contract: no concurrent Enqueue/TryDequeue while it runs; it frees the
  reachable chain directly, clearing each Value first so queued managed
  values are released.  Using the queue after Free is a caller bug and is
  not detected.

  FIBRES.  Each operation pins the epoch, performs a bounded number of
  atomic steps, and unpins without parking — never FiberYield, sleep, I/O
  or wait between EpochPin and EpochUnpin — so queue operations are safe to
  call from a fibre.  (A fibre can migrate between OS threads between two
  operations, but never inside one pinned region, which contains no park
  point; the [NativeTLS] participant record is therefore stable for the
  whole region.  See the fibre rule in docs/lock-free-design.adoc.)

  Count is not provided (it cannot be exact for a concurrent
  Michael-Scott queue).  IsEmpty reads head and head.Next under one pin: it
  is advisory — a concurrent Enqueue can link a node before IsEmpty
  returns — for sizing and debug output only. }

unit async.lfqueue;

interface

uses
  async.reclaim, runtime.atomic;

type
  { One queue node.  Next is a shared word: read with the add-zero idiom,
    changed only through _AtomicCASPtr.  Value is written once before the
    node is linked and read only through a node reached under the pin. }
  TQueueNode<T> = record
    Next: Pointer;
    Value: T;
  end;

  { Unbounded non-blocking MPMC queue.  See the unit header above for the
    protocol, the ordering argument and the reclamation rule. }
  TLockFreeQueue<T> = class
  private
    FHead: Pointer;               { dummy head; shared, atomic only }
    FTail: Pointer;               { lagging tail; shared, atomic only }
  public
    { Creates the queue with one dummy node. }
    constructor Create;
    { Single-threaded by contract.  Releases every queued value (managed
      values are released by clearing each node first) and frees the
      reachable chain; retired nodes are left to the epoch scheme. }
    destructor Destroy; override;
    { Append AValue.  Never waits. }
    procedure Enqueue(const AValue: T);
    { Remove one value into AValue; False when the queue is empty.  On False
      AValue is left untouched.  Never waits. }
    function TryDequeue(out AValue: T): Boolean;
    { Advisory: True when head.Next read nil under one pin.  A concurrent
      Enqueue may link a node before the result returns. }
    function IsEmpty: Boolean;
  end;

implementation

{ Frees one retired dummy node.  Non-generic by necessity (a generic routine
  cannot be named as a procedural value for EpochRetire); correct because a
  retired node is always a dummy whose Value was cleared when it became head
  (see the RECLAMATION RULE in the unit header), so no managed reference
  remains and FreeMem frees the record. }
procedure FreeLFQNode(APtr: Pointer);
begin
  FreeMem(APtr);
end;

constructor TLockFreeQueue<T>.Create;
var
  Dummy: ^TQueueNode<T>;
  Empty: T;
  S: TQueueNode<T>;
begin
  Dummy := GetMem(SizeOf(S));
  { GetMem does not zero memory: a node holding a managed T would start
    with a wild Value whose first assignment releases a garbage reference.
    Zero it first (as async.ring zeroes its slot buffer), so Value starts
    as a valid empty and the assignment below only retains Empty. }
  ZeroMem(Dummy, SizeOf(S));
  Dummy^.Next := nil;
  Dummy^.Value := Empty;
  Self.FHead := Dummy;
  Self.FTail := Dummy;
end;

destructor TLockFreeQueue<T>.Destroy;
var
  Cur, Next: Pointer;
  CurP: ^TQueueNode<T>;
  Empty: T;
begin
  Cur := Self.FHead;
  while Cur <> nil do
  begin
    CurP := Cur;
    Next := CurP^.Next;
    { Release whatever the node still holds (assigning the default value
      drops the managed reference, as in TQueue<T>.Dequeue).  The head dummy
      is already empty; clearing it again is harmless. }
    CurP^.Value := Empty;
    FreeMem(CurP);
    Cur := Next;
  end;
  Self.FHead := nil;
  Self.FTail := nil;
  { Retired nodes carry no owner, so the destructor does not touch them;
    this only frees what the epoch scheme already covers. }
  EpochCollect();
  inherited Destroy();
end;

procedure TLockFreeQueue<T>.Enqueue(const AValue: T);
var
  Node: ^TQueueNode<T>;
  Tail, Next, Seen: Pointer;
  TailP: ^TQueueNode<T>;
  S: TQueueNode<T>;
begin
  Node := GetMem(SizeOf(S));
  { See Create: ZeroMem first so a managed Value starts empty. }
  ZeroMem(Node, SizeOf(S));
  Node^.Next := nil;
  { Written before the node is published; the linking CAS below is a full
    barrier, so a thread that observes the link also observes the value. }
  Node^.Value := AValue;
  EpochPin();
  try
    while True do
    begin
      Tail := Pointer(_AtomicAddInt64(@Self.FTail, 0));
      TailP := Tail;
      Next := Pointer(_AtomicAddInt64(@TailP^.Next, 0));
      Seen := Pointer(_AtomicAddInt64(@Self.FTail, 0));
      if Tail = Seen then
      begin
        if Next = nil then
        begin
          { Linearisation point: the link that publishes the value. }
          if _AtomicCASPtr(@TailP^.Next, nil, Node) then
          begin
            { Best effort: swing the lagging tail; a lost race only leaves
              the swing to a helper. }
            _AtomicCASPtr(@Self.FTail, Tail, Node);
            Exit;
          end;
        end
        else
        begin
          { Tail lags: help it forward, then retry. }
          _AtomicCASPtr(@Self.FTail, Tail, Next);
        end;
      end;
    end;
  finally
    EpochUnpin();
  end;
end;

function TLockFreeQueue<T>.TryDequeue(out AValue: T): Boolean;
var
  Head, Tail, Next, Seen: Pointer;
  HeadP, NextP: ^TQueueNode<T>;
  Tmp, Empty: T;
begin
  EpochPin();
  try
    while True do
    begin
      Head := Pointer(_AtomicAddInt64(@Self.FHead, 0));
      Tail := Pointer(_AtomicAddInt64(@Self.FTail, 0));
      HeadP := Head;
      Next := Pointer(_AtomicAddInt64(@HeadP^.Next, 0));
      Seen := Pointer(_AtomicAddInt64(@Self.FHead, 0));
      if Head = Seen then
      begin
        if Head = Tail then
        begin
          if Next = nil then
            { Linearises at the Next load above: empty at that instant. }
            Exit(False);
          { Tail lags: help it forward, then retry. }
          _AtomicCASPtr(@Self.FTail, Tail, Next);
        end
        else
        begin
          { Copy the value under the pin, before the unlinking CAS.  Next is
            reached through the pinned head, so the epoch scheme keeps it
            alive for this read. }
          NextP := Next;
          Tmp := NextP^.Value;
          { Linearisation point: the head swing that unlinks the old dummy
            and promotes Next (with it, the item) to dummy. }
          if _AtomicCASPtr(@Self.FHead, Head, Next) then
          begin
            { Hand the copy out only now that the CAS succeeded; the node's
              own reference is cleared so the new dummy holds no value.  A
              failed CAS discards Tmp (released when it goes out of scope). }
            AValue := Tmp;
            NextP^.Value := Empty;
            { Old head is unreachable from here on: retire it. }
            EpochRetire(Head, @FreeLFQNode);
            Exit(True);
          end;
        end;
      end;
    end;
  finally
    EpochUnpin();
  end;
end;

function TLockFreeQueue<T>.IsEmpty: Boolean;
var
  Head: Pointer;
  HeadP: ^TQueueNode<T>;
begin
  EpochPin();
  try
    Head := Pointer(_AtomicAddInt64(@Self.FHead, 0));
    HeadP := Head;
    Result := Pointer(_AtomicAddInt64(@HeadP^.Next, 0)) = nil;
  finally
    EpochUnpin();
  end;
end;

end.
