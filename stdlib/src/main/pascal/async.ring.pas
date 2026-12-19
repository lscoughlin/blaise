{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ TMpmcRing<T>: bounded multi-producer multi-consumer ring (Vyukov
  sequence-number design; see docs/lock-free-design.adoc, "Vyukov ring
  protocol").  Non-blocking and non-allocating after construction:
  TryEnqueue and TryDequeue never wait, park, allocate or take a lock, so
  they are safe to call from a fibre (no epoch pin is taken and no retired
  node exists anywhere on the path).

  Layout: capacity is a power of two (rounded up from the constructor
  argument, minimum RingMinCapacity, maximum RingMaxCapacity).  Slots are
  TRingSlot<T> (Seq, then Value) in one array; slot Index is selected by
  (Pos and FMask).  FEnqPos and FDeqPos are Int64 atomics on separate cache
  lines: FPad1/FPad2 hold 7 Int64 each, so each position word plus its pad
  is 8 + 7*8 = 64 bytes.  (Class-field order is declaration order, as in
  async.mutex and async.fibers; the pads only separate, they align nothing
  by themselves.  FEnqPos is the first field, 8-byte aligned like
  TWorkStealDeque.FTop in async.deque, which the pointer-width CAS needs.)

  Atomics: ONLY runtime.atomic routines are used (lane decision: no inline
  asm).  No acquire-load, release-store or standalone fence exists there, so
  every shared-word access uses a full-barrier atomic, which is strictly
  stronger than the acquire/release the protocol needs (x86-64 locked ops,
  arm64 LSE AL ops; see the G0 atomics table in docs/lock-free-design.adoc):
  loads read through _AtomicAddInt64(Addr, 0) (stands in for acquire),
  publishes go through _AtomicCASPtr / _AtomicXchgPtr (stand in for
  release).  The value write happens-before the sequence publish (the XCHG
  is a full barrier after the write), and the value read happens-after the
  sequence load (the add-zero is a full barrier before the read), so ARC
  retain/release on managed T is ordered by the sequence numbers.

  LINEARISATION POINTS.  A successful TryEnqueue linearises at the winning
  FEnqPos CAS (Pos -> Pos+1), which claims the slot; the value write and the
  Seq publish that follow touch only the claimed slot, so no observer can
  distinguish the claim from the publish.  A False TryEnqueue (full)
  linearises at the slot-sequence load that observed Seq - Pos < 0.  A
  successful TryDequeue linearises at the winning FDeqPos CAS; a False
  TryDequeue (empty) linearises at the slot-sequence load that observed
  Seq - (Pos+1) < 0.  Benign race, inherent to the design: a consumer whose
  sequence load lands between a producer's claim CAS and its Seq publish
  reports empty although an enqueue is in flight; it linearises before the
  claim, which is consistent because the value is not published yet.

  RECLAMATION RULE: there is none to run.  The buffer is fixed at
  construction; slots are reused by the sequence protocol, values are
  overwritten in place, and no node is ever retired, so no epoch pin, no
  retire list and no reclamation pass exist.  The destructor (single-threaded
  by contract: no concurrent TryEnqueue/TryDequeue while it runs) clears
  every remaining slot, which releases managed values, then frees the
  buffer.  Using the ring after Free is a caller bug and is not detected.

  Count is FEnqPos - FDeqPos clamped to [0, Capacity]: an approximation that
  may already be stale when it returns, for sizing and debug output only. }

unit async.ring;

interface

uses
  SysUtils, async.errors, runtime.atomic;

const
  { Smallest ring capacity; smaller constructor arguments round up to this. }
  RingMinCapacity = 2;
  { Largest ring capacity (2^20 slots); a larger rounded-up request raises
    EConcurrencyError instead of attempting the allocation. }
  RingMaxCapacity = 1048576;

type
  { One ring slot.  Seq carries the Vyukov cycle number (slot Index starts
    with Seq = Index); Value holds the payload once Seq publishes it. }
  TRingSlot<T> = record
    Seq: Int64;
    Value: T;
  end;

  { Bounded non-blocking MPMC ring.  See the unit header above for the
    protocol, the ordering argument and the reclamation rule. }
  TMpmcRing<T> = class
  private
    FEnqPos: Int64;                 { next enqueue position (CAS word) }
    FPad1: array[0..6] of Int64;    { keep FEnqPos on its own 64 B line }
    FDeqPos: Int64;                 { next dequeue position (CAS word) }
    FPad2: array[0..6] of Int64;    { keep FDeqPos on its own 64 B line }
    FSlots: ^TRingSlot<T>;          { FCap slots, Seq[i] starts as i }
    FMask: Int64;                   { FCap - 1 }
    FCap: Int64;                    { power of two, min 2, max RingMaxCapacity }
  public
    { Capacity rounds up to a power of two (minimum RingMinCapacity).  A
      request rounding above RingMaxCapacity raises EConcurrencyError. }
    constructor Create(ACapacity: Int64);
    { Single-threaded by contract.  Drops every remaining value (managed
      values are released) and frees the slot buffer. }
    destructor Destroy; override;
    { Add AValue; False when the ring is full.  Never waits. }
    function TryEnqueue(const AValue: T): Boolean;
    { Remove one value into AValue; False when the ring is empty.  On False
      AValue is left untouched.  Never waits. }
    function TryDequeue(out AValue: T): Boolean;
    { Advisory approximation of the queued count, clamped to
      [0, Capacity]; for sizing and debug output only. }
    function GetCount: Int64;
    property Capacity: Int64 read FCap;
    property Count: Int64 read GetCount;
  end;

implementation

constructor TMpmcRing<T>.Create(ACapacity: Int64);
var
  C: Int64;
  I: Int64;
  Slot: ^TRingSlot<T>;
  S: TRingSlot<T>;
begin
  if ACapacity > RingMaxCapacity then
    raise EConcurrencyError.Create(
      'TMpmcRing.Create: capacity exceeds RingMaxCapacity');
  C := RingMinCapacity;
  while C < ACapacity do
    C := C * 2;
  Self.FCap := C;
  Self.FMask := C - 1;
  Self.FSlots := GetMem(C * SizeOf(S));
  ZeroMem(Self.FSlots, C * SizeOf(S));
  I := 0;
  while I < C do
  begin
    Slot := Pointer(Self.FSlots) + I * SizeOf(S);
    Slot^.Seq := I;
    I := I + 1;
  end;
  Self.FEnqPos := 0;
  Self.FDeqPos := 0;
end;

destructor TMpmcRing<T>.Destroy;
var
  I: Int64;
  Slot: ^TRingSlot<T>;
  S: TRingSlot<T>;
  Empty: T;
begin
  I := 0;
  while I < Self.FCap do
  begin
    { Release whatever the slot still holds (assigning the zero value drops
      the managed reference, as in TQueue<T>.Dequeue). }
    Slot := Pointer(Self.FSlots) + I * SizeOf(S);
    Slot^.Value := Empty;
    I := I + 1;
  end;
  FreeMem(Self.FSlots);
  Self.FSlots := nil;
  inherited Destroy();
end;

function TMpmcRing<T>.TryEnqueue(const AValue: T): Boolean;
var
  Pos: Int64;
  Seq: Int64;
  Slot: ^TRingSlot<T>;
  S: TRingSlot<T>;
begin
  while True do
  begin
    Pos := _AtomicAddInt64(@Self.FEnqPos, 0);
    Slot := Pointer(Self.FSlots) + (Pos and Self.FMask) * SizeOf(S);
    Seq := _AtomicAddInt64(@Slot^.Seq, 0);
    if Seq - Pos = 0 then
    begin
      if _AtomicCASPtr(@Self.FEnqPos, Pointer(Pos), Pointer(Pos + 1)) then
      begin
        { Claimed Pos: no other producer touches this slot now.  The value
          write precedes the Seq publish, and the XCHG below is a full
          barrier, so a consumer that observes Seq = Pos + 1 also observes
          the value (release side of the handoff). }
        Slot^.Value := AValue;
        _AtomicXchgPtr(@Slot^.Seq, Pointer(Pos + 1));
        Exit(True);
      end;
      { Lost the claim race: another producer took Pos; reload and retry. }
    end
    else if Seq - Pos < 0 then
    begin
      { The slot still holds an unconsumed item from the previous cycle:
        the ring is full from this position. }
      Exit(False);
    end;
    { Else Seq - Pos > 0: a producer claimed Pos but has not published yet;
      re-read the position and retry. }
  end;
end;

function TMpmcRing<T>.TryDequeue(out AValue: T): Boolean;
var
  Pos: Int64;
  Seq: Int64;
  Slot: ^TRingSlot<T>;
  S: TRingSlot<T>;
  Empty: T;
begin
  while True do
  begin
    Pos := _AtomicAddInt64(@Self.FDeqPos, 0);
    Slot := Pointer(Self.FSlots) + (Pos and Self.FMask) * SizeOf(S);
    Seq := _AtomicAddInt64(@Slot^.Seq, 0);
    if Seq - (Pos + 1) = 0 then
    begin
      if _AtomicCASPtr(@Self.FDeqPos, Pointer(Pos), Pointer(Pos + 1)) then
      begin
        { Claimed Pos: no other consumer touches this slot now.  The Seq
          load above is a full barrier, so the value read is ordered after
          the producer's publish (acquire side of the handoff).  Ownership
          moves to the caller; clearing the slot releases our reference so
          a managed value is not retained twice. }
        AValue := Slot^.Value;
        Slot^.Value := Empty;
        _AtomicXchgPtr(@Slot^.Seq, Pointer(Pos + Self.FMask + 1));
        Exit(True);
      end;
      { Lost the claim race: another consumer took Pos; reload and retry. }
    end
    else if Seq - (Pos + 1) < 0 then
    begin
      { No published item at this position: the ring is empty from here. }
      Exit(False);
    end;
    { Else the producer claimed Pos but has not published yet; re-read the
      position and retry. }
  end;
end;

function TMpmcRing<T>.GetCount: Int64;
var
  E, D, N: Int64;
begin
  E := _AtomicAddInt64(@Self.FEnqPos, 0);
  D := _AtomicAddInt64(@Self.FDeqPos, 0);
  N := E - D;
  if N < 0 then
    N := 0;
  if N > Self.FCap then
    N := Self.FCap;
  Result := N;
end;

end.
