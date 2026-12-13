{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ IBlockingQueue<T> (with TBlockingQueue<T>) and IConcurrentDictionary<K,V>
  (with TConcurrentDictionary<K,V>).

  The declarations are the contract in docs/concurrency-api.adoc.

  TConcurrentDictionary<K,V> is lock-based on one TMutex (FLock), held only
  for O(1) sections that never wait; Snapshot copies the contents under the
  lock (O(n), no wait) and the caller iterates the copy outside it, so the
  caller never sees a torn state.  The map is a TDictionary<K,V> (keys are
  compared with '=' and hashed by GCHashOf); the value comparer given to the
  constructor decides equality for TryReplace and TryRemove.  Locks are taken
  with a plain Lock, so a fibre waiting on FLock is a cancellation point; a
  cancelled waiter has changed nothing.

  GetItem returns a copy taken under the lock and never raises: a missing
  key reads as the zero value of V, so an absent key is indistinguishable
  from a stored default value (callers that care use TryGet).  SetItem is an
  unconditional last-writer-wins upsert that ignores the value comparer.
  Count is advisory under concurrency: entries may be added or removed
  while it is read, so it can be stale the moment it is returned.

  TBlockingQueue<T> is lock-based on one TMutex (the state lock, held only for
  O(1) sections that never wait) and waits through two TWaitQueues, one of
  takers and one of putters (async.wait).  A waiter registers under the state
  lock, releases it, and then waits, so a state change that happens after the
  check cannot be lost.  Each state change wakes one waiter of the side it
  helps (Put wakes a taker, Take wakes a putter) and Close wakes both sides;
  every woken waiter re-checks the state under the lock, so a wakeup that a
  barging caller has already used is harmless.  A cancelled waiter leaves its
  queue; a wakeup it had consumed is passed on.

  TLockFreeBlockingQueue<T> implements the same IBlockingQueue<T> contract
  with a lock-free data path: the items live in a TMpmcRing<T> (async.ring),
  so no mutex is ever taken on the fast path.  Parking still goes through
  two TWaitQueues (not-empty, not-full) with an eventcount protocol: a
  waiter takes a ticket (reads the counterpart's sequence counter), re-checks
  TryEnqueue/TryDequeue, and registers-and-parks only while the ticket is
  still current; the counterpart bumps its counter after every successful
  ring operation and wakes one waiter of the helped side (a waiter-count
  check first skips the wake call when nobody is registered, so the common
  case does no wake call at all).  A waiter whose ticket is already stale
  never parks, and a waiter that registers re-checks once more and aborts
  the wait (W.Wait(0) unregisters without parking) when the state moved, so
  no wakeup is lost without a mutex on the fast path.  The TWaitQueue itself
  takes a pthread mutex around its waiter list; that mutex is held only for
  O(1) list operations, never across a park.  Close sets an atomic closed
  flag, bumps both counters, then wakes every waiter on both queues; as in
  TBlockingQueue, a closed queue drains its remaining items before Take
  reports EQueueClosed, and a cancelled waiter passes a consumed wakeup on.
  The effective bound is the ring capacity: the constructor argument rounds
  up to a power of two (minimum RingMinCapacity), exactly as TMpmcRing
  documents.

  LINEARISATION POINTS (TLockFreeBlockingQueue<T>).  A successful Put
  (TryEnqueue winning inside Offer) linearises at the ring's winning
  FEnqPos CAS; a successful Take linearises at the ring's winning FDeqPos
  CAS — the wait-queue traffic around them performs no linearising step.
  A False TryPut/TryTake linearises at the ring sequence load that observed
  full/empty.  Close linearises at the atomic closed-flag store; items
  enqueued before it stay visible and drain first, exactly as in
  TBlockingQueue.

  ORDERING.  Only runtime.atomic routines are used (lane decision: no inline
  asm); every shared word (FClosed, FPutSeq, FTakeSeq, the waiter counts)
  is read with the add-zero idiom and changed only through full-barrier
  atomics, strictly stronger than the acquire/release the protocol needs.
  The value handoff itself is ordered by the ring's sequence protocol, so an
  ARC retain/release on a managed T is ordered by the sequence numbers, as
  TMpmcRing documents.

  RECLAMATION RULE.  There is none to run beyond the ring's own: no node is
  ever allocated or retired on this class's path (the buffer is fixed, slots
  are reused in place), so no epoch pin exists here and parking while
  registered is safe.  The destructor is single-threaded by contract: no
  concurrent Put/Take while it runs; it frees the wait queues and the ring,
  which releases the remaining managed values.  Using the queue after Free
  is a caller bug and is not detected.

  Visibility: a taker sees a producer's writes made before Put, because the
  producer releases the TMutex after enqueueing and the taker acquires it
  before dequeueing.

  Timed forms: PutWithin and TakeWithin take a millisecond budget; a negative
  budget is treated as zero (poll once).  TryPut and TryTake never wait for
  room or an item; they take the state lock, which is only ever held briefly.

  The timed forms have their own names (PutWithin, TakeWithin): the compiler
  picked the wrong overload for same-named methods of a generic interface
  that differ in return type (the compiler once picked the wrong overload for
  that case).

  See the API document for the full contract of each operation. }

unit async.collections;

interface

uses
  SysUtils, async.errors, generics.collections, generics.defaults,
  async.mutex, async.wait, async.ring;

type
  IBlockingQueue<T> = interface
    { Wait for room, then add AItem.  Raises EQueueClosed when closed. }
    procedure Put(const AItem: T);
    { As Put, giving up after ATimeoutMs; False on timeout. }
    function PutWithin(const AItem: T; ATimeoutMs: Int32): Boolean;
    { Add AItem if there is room now; False when full or closed. }
    function TryPut(const AItem: T): Boolean;
    { Wait for an item.  Raises EQueueClosed when closed and drained. }
    function Take: T;
    { As Take, giving up after ATimeoutMs; False on timeout or when closed
      and drained. }
    function TakeWithin(ATimeoutMs: Int32; out AItem: T): Boolean;
    { Remove an item if one is there now; False when empty. }
    function TryTake(out AItem: T): Boolean;
    { End admission and wake every waiter.  Consumers drain what remains. }
    procedure Close;
    function GetClosed: Boolean;
    function GetCount: Int32;
    property Closed: Boolean read GetClosed;
    property Count: Int32 read GetCount;
  end;

  TBlockingQueue<T> = class(IBlockingQueue<T>)
  private
    FLock: TMutex;          { guards FItems and FClosed; never held across a wait }
    FItems: TQueue<T>;
    FCap: Int;
    FClosed: Boolean;
    FNotEmpty: TWaitQueue;  { takers parked for an item }
    FNotFull: TWaitQueue;   { putters parked for room }
  protected
    { Add AItem, waiting up to ATimeoutMs (-1: no limit, 0: poll).  Returns
      1 added, 0 no room in time, 2 closed. }
    function Offer(const AItem: T; ATimeoutMs: Int64): Int;
    { Remove an item into AItem, waiting up to ATimeoutMs (as Offer).
      Returns 1 taken, 0 nothing in time, 2 closed and drained. }
    function Poll(out AItem: T; ATimeoutMs: Int64): Int;
  public
    { ACapacity > 0 is the bound; zero or less raises EConcurrencyError. }
    constructor Create(ACapacity: Int32);
    destructor Destroy; override;
    procedure Put(const AItem: T);
    function PutWithin(const AItem: T; ATimeoutMs: Int32): Boolean;
    function TryPut(const AItem: T): Boolean;
    function Take: T;
    function TakeWithin(ATimeoutMs: Int32; out AItem: T): Boolean;
    function TryTake(out AItem: T): Boolean;
    procedure Close;
    function GetClosed: Boolean;
    function GetCount: Int32;
    property Closed: Boolean read GetClosed;
    property Count: Int32 read GetCount;
  end;

  { The IBlockingQueue<T> contract with a lock-free data path.  See the unit
    header above for the eventcount protocol, the linearisation points, the
    ordering argument and the reclamation rule.  The constructor argument is
    the bound as in TBlockingQueue<T>, except that the effective bound is
    rounded up to a power of two (minimum RingMinCapacity): a capacity of 1
    behaves as 2.  Count is advisory (the ring's clamped EnqPos - DeqPos):
    exact when quiescent, stale the moment it returns under concurrency. }
  TLockFreeBlockingQueue<T> = class(IBlockingQueue<T>)
  private
    FRing: TMpmcRing<T>;   { the items; shared words touched only by atomics }
    FClosed: Int64;        { atomic flag: 0 open, 1 closed }
    FNotEmpty: TWaitQueue;  { takers parked for an item }
    FNotFull: TWaitQueue;   { putters parked for room }
    FPutSeq: Int64;        { eventcount: bumped after every successful enqueue }
    FTakeSeq: Int64;       { eventcount: bumped after every successful dequeue }
    FEmptyWaiters: Int64;  { registered takers (atomic; skips the wake call) }
    FFullWaiters: Int64;   { registered putters (atomic; skips the wake call) }
  protected
    { Add AItem, waiting up to ATimeoutMs (-1: no limit, 0: poll).  Returns
      1 added, 0 no room in time, 2 closed. }
    function Offer(const AItem: T; ATimeoutMs: Int64): Int;
    { Remove an item into AItem, waiting up to ATimeoutMs (as Offer).
      Returns 1 taken, 0 nothing in time, 2 closed and drained. }
    function Poll(out AItem: T; ATimeoutMs: Int64): Int;
  public
    { ACapacity > 0 is the bound (rounded up to a power of two, minimum 2);
      zero or less raises EConcurrencyError. }
    constructor Create(ACapacity: Int32);
    destructor Destroy; override;
    procedure Put(const AItem: T);
    function PutWithin(const AItem: T; ATimeoutMs: Int32): Boolean;
    function TryPut(const AItem: T): Boolean;
    function Take: T;
    function TakeWithin(ATimeoutMs: Int32; out AItem: T): Boolean;
    function TryTake(out AItem: T): Boolean;
    procedure Close;
    function GetClosed: Boolean;
    function GetCount: Int32;
    property Closed: Boolean read GetClosed;
    property Count: Int32 read GetCount;
  end;

  IConcurrentDictionary<K, V> = interface
    { Insert when AKey is absent; True when inserted. }
    function PutIfAbsent(const AKey: K; const AValue: V): Boolean;
    { Replace the value of AKey with ANewValue when it equals AExpected;
      True when replaced. }
    function TryReplace(const AKey: K; const AExpected: V;
      const ANewValue: V): Boolean;
    { Remove AKey when its value equals AExpected; True when removed. }
    function TryRemove(const AKey: K; const AExpected: V): Boolean;
    { Read the value of AKey; False when absent. }
    function TryGet(const AKey: K; out AValue: V): Boolean;
    { The value of AKey, or the zero value of V when AKey is absent
      (nil for a reference type, zero or False for a value type).  Never
      raises for a missing key: an absent key and a key whose value is the
      default are indistinguishable here, so callers that care use TryGet.
      The result is a copy taken under the dictionary's lock. }
    function GetItem(const AKey: K): V;
    { Unconditional last-writer-wins upsert: inserts AValue when AKey is
      absent, replaces the stored value when present.  Ignores the value
      comparer (that comparer is only for TryReplace and TryRemove) and
      releases the replaced managed value.  Removal stays TryRemove. }
    procedure SetItem(const AKey: K; const AValue: V);
    { A copy of the contents at one instant; the caller owns it. }
    function Snapshot: TDictionary<K, V>;
    function GetCount: Int32;
    property Count: Int32 read GetCount;
    { Default indexed access: D['k'] reads (GetItem) and writes (SetItem). }
    property Items[const AKey: K]: V read GetItem write SetItem; default;
  end;

  { AValueComparer decides "equals" for TryReplace and TryRemove; SetItem
    never consults it. }
  TConcurrentDictionary<K, V> = class(IConcurrentDictionary<K, V>)
  private
    FLock: TMutex;               { guards FMap; never held across a wait }
    FMap: TDictionary<K, V>;
    FComparer: IEqualityComparer<V>;
  public
    constructor Create(AValueComparer: IEqualityComparer<V>);
    destructor Destroy; override;
    function PutIfAbsent(const AKey: K; const AValue: V): Boolean;
    function TryReplace(const AKey: K; const AExpected: V;
      const ANewValue: V): Boolean;
    function TryRemove(const AKey: K; const AExpected: V): Boolean;
    function TryGet(const AKey: K; out AValue: V): Boolean;
    function GetItem(const AKey: K): V;
    procedure SetItem(const AKey: K; const AValue: V);
    function Snapshot: TDictionary<K, V>;
    function GetCount: Int32;
    property Count: Int32 read GetCount;
    property Items[const AKey: K]: V read GetItem write SetItem; default;
  end;

implementation

uses
  async.fibers, runtime.atomic;

constructor TBlockingQueue<T>.Create(ACapacity: Int32);
begin
  if ACapacity <= 0 then
    raise EConcurrencyError.Create(
      'TBlockingQueue.Create: the capacity must be greater than zero');
  inherited Create();
  Self.FLock := TMutex.Create();
  Self.FItems := TQueue<T>.Create();
  Self.FCap := ACapacity;
  Self.FClosed := False;
  Self.FNotEmpty := TWaitQueue.Create();
  Self.FNotFull := TWaitQueue.Create();
end;

destructor TBlockingQueue<T>.Destroy;
begin
  Self.FNotFull.Free();
  Self.FNotEmpty.Free();
  Self.FItems.Free();
  Self.FLock.Free();
  inherited Destroy();
end;

{ The loop: check the state under the lock; when there is no room, register
  as a putter while still holding the lock, release it, then wait.  Registering
  before releasing is what makes a take that follows the check unable to pass
  unseen. }
function TBlockingQueue<T>.Offer(const AItem: T; ATimeoutMs: Int64): Int;
var
  W: TWaiter;
  Deadline, Rem: Int64;
  Outcome: Int;
begin
  Result := 0;
  Deadline := 0;
  if ATimeoutMs > 0 then
    Deadline := MonotonicNowNs() + ATimeoutMs * Int64(1000000);
  while True do
  begin
    W := nil;
    Outcome := 0;
    Rem := 0;
    try
      Self.FLock.Lock();
    except
      on E: EFiberCancelled do
      begin
        { A wakeup this waiter may have consumed goes on to the next putter. }
        Self.FNotFull.WakeOne();
        raise;
      end;
    end;
    try
      if Self.FClosed then
        Outcome := 2
      else if Self.FItems.Count < Self.FCap then
      begin
        Self.FItems.Enqueue(AItem);
        Self.FNotEmpty.WakeOne();
        Outcome := 1;
      end
      else if ATimeoutMs = 0 then
        Outcome := 0
      else if ATimeoutMs < 0 then
        W := Self.FNotFull.Enqueue()
      else
      begin
        Rem := Deadline - MonotonicNowNs();
        if Rem <= 0 then
          Outcome := 0
        else
          W := Self.FNotFull.Enqueue();
      end;
    finally
      Self.FLock.Unlock();
    end;
    if W = nil then
      Exit(Outcome);
    if ATimeoutMs < 0 then
      W.Wait(-1)
    else
      W.Wait((Rem + Int64(999999)) div Int64(1000000));
  end;
end;

{ As Offer, for takers.  Closed and drained is reported only when nothing is
  left, so consumers drain the items accepted before Close. }
function TBlockingQueue<T>.Poll(out AItem: T; ATimeoutMs: Int64): Int;
var
  W: TWaiter;
  Deadline, Rem: Int64;
  Outcome: Int;
begin
  Result := 0;
  Deadline := 0;
  if ATimeoutMs > 0 then
    Deadline := MonotonicNowNs() + ATimeoutMs * Int64(1000000);
  while True do
  begin
    W := nil;
    Outcome := 0;
    Rem := 0;
    try
      Self.FLock.Lock();
    except
      on E: EFiberCancelled do
      begin
        { A wakeup this waiter may have consumed goes on to the next taker. }
        Self.FNotEmpty.WakeOne();
        raise;
      end;
    end;
    try
      if Self.FItems.Count > 0 then
      begin
        AItem := Self.FItems.Dequeue();
        Self.FNotFull.WakeOne();
        Outcome := 1;
      end
      else if Self.FClosed then
        Outcome := 2
      else if ATimeoutMs = 0 then
        Outcome := 0
      else if ATimeoutMs < 0 then
        W := Self.FNotEmpty.Enqueue()
      else
      begin
        Rem := Deadline - MonotonicNowNs();
        if Rem <= 0 then
          Outcome := 0
        else
          W := Self.FNotEmpty.Enqueue();
      end;
    finally
      Self.FLock.Unlock();
    end;
    if W = nil then
      Exit(Outcome);
    if ATimeoutMs < 0 then
      W.Wait(-1)
    else
      W.Wait((Rem + Int64(999999)) div Int64(1000000));
  end;
end;

procedure TBlockingQueue<T>.Put(const AItem: T);
begin
  if Self.Offer(AItem, -1) = 2 then
    raise EQueueClosed.Create('TBlockingQueue.Put: the queue is closed');
end;

function TBlockingQueue<T>.PutWithin(const AItem: T; ATimeoutMs: Int32): Boolean;
var
  Budget: Int64;
  R: Int;
begin
  Budget := ATimeoutMs;
  if Budget < 0 then
    Budget := 0;
  R := Self.Offer(AItem, Budget);
  if R = 2 then
    raise EQueueClosed.Create('TBlockingQueue.PutWithin: the queue is closed');
  Result := (R = 1);
end;

function TBlockingQueue<T>.TryPut(const AItem: T): Boolean;
begin
  Result := (Self.Offer(AItem, 0) = 1);
end;

function TBlockingQueue<T>.Take: T;
var
  V: T;
  R: Int;
begin
  R := Self.Poll(V, -1);
  if R = 2 then
    raise EQueueClosed.Create('TBlockingQueue.Take: the queue is closed and drained');
  Result := V;
end;

function TBlockingQueue<T>.TakeWithin(ATimeoutMs: Int32; out AItem: T): Boolean;
var
  Budget: Int64;
begin
  Budget := ATimeoutMs;
  if Budget < 0 then
    Budget := 0;
  Result := (Self.Poll(AItem, Budget) = 1);
end;

function TBlockingQueue<T>.TryTake(out AItem: T): Boolean;
begin
  Result := (Self.Poll(AItem, 0) = 1);
end;

procedure TBlockingQueue<T>.Close;
var
  M: TMutex;
begin
  { Close is not a cancellation point: a pending cancellation must not stop
    the state change, so the lock is taken inside NonCancellable. }
  M := Self.FLock;
  NonCancellable(
    procedure
    begin
      M.Lock();
    end);
  try
    Self.FClosed := True;
    Self.FNotEmpty.WakeAll();
    Self.FNotFull.WakeAll();
  finally
    Self.FLock.Unlock();
  end;
end;

function TBlockingQueue<T>.GetClosed: Boolean;
begin
  Self.FLock.Lock();
  try
    Result := Self.FClosed;
  finally
    Self.FLock.Unlock();
  end;
end;

function TBlockingQueue<T>.GetCount: Int32;
begin
  Self.FLock.Lock();
  try
    Result := Int32(Self.FItems.Count);
  finally
    Self.FLock.Unlock();
  end;
end;

{ TLockFreeBlockingQueue<T>: the data path is the ring (never a lock); the
  two wait queues only park.  Offer parks on FNotFull with tickets from
  FTakeSeq; Poll parks on FNotEmpty with tickets from FPutSeq. }

constructor TLockFreeBlockingQueue<T>.Create(ACapacity: Int32);
begin
  if ACapacity <= 0 then
    raise EConcurrencyError.Create(
      'TLockFreeBlockingQueue.Create: the capacity must be greater than zero');
  inherited Create();
  Self.FRing := TMpmcRing<T>.Create(Int64(ACapacity));
  Self.FClosed := 0;
  Self.FPutSeq := 0;
  Self.FTakeSeq := 0;
  Self.FEmptyWaiters := 0;
  Self.FFullWaiters := 0;
  Self.FNotEmpty := TWaitQueue.Create();
  Self.FNotFull := TWaitQueue.Create();
end;

destructor TLockFreeBlockingQueue<T>.Destroy;
begin
  Self.FNotFull.Free();
  Self.FNotEmpty.Free();
  Self.FRing.Free();
  inherited Destroy();
end;

{ The loop: try the ring; when it is full, take a ticket and re-check, and
  register-and-park only while the ticket is still current.  A dequeue that
  lands at any point before the park bumps FTakeSeq, so the re-checks after
  registration catch it and abort the wait instead of losing the wakeup. }
function TLockFreeBlockingQueue<T>.Offer(const AItem: T;
  ATimeoutMs: Int64): Int;
var
  W: TWaiter;
  Deadline, Rem: Int64;
  Ticket: Int64;
begin
  Result := 0;
  Deadline := 0;
  if ATimeoutMs > 0 then
    Deadline := MonotonicNowNs() + ATimeoutMs * Int64(1000000);
  while True do
  begin
    { Closed wins over room, as in TBlockingQueue.Offer. }
    if _AtomicAddInt64(@Self.FClosed, 0) <> 0 then
      Exit(2);
    if Self.FRing.TryEnqueue(AItem) then
    begin
      _AtomicAddInt64(@Self.FPutSeq, 1);
      if _AtomicAddInt64(@Self.FEmptyWaiters, 0) > 0 then
        Self.FNotEmpty.WakeOne();
      Exit(1);
    end;
    if _AtomicAddInt64(@Self.FClosed, 0) <> 0 then
      Exit(2);
    if ATimeoutMs = 0 then
      Exit(0);
    Rem := 0;
    if ATimeoutMs > 0 then
    begin
      Rem := Deadline - MonotonicNowNs();
      if Rem <= 0 then
        Exit(0);
    end;
    Ticket := _AtomicAddInt64(@Self.FTakeSeq, 0);
    { Re-check before registering: a dequeue that landed after the fast
      path must not be missed. }
    if _AtomicAddInt64(@Self.FClosed, 0) <> 0 then
      Exit(2);
    if Self.FRing.TryEnqueue(AItem) then
    begin
      _AtomicAddInt64(@Self.FPutSeq, 1);
      if _AtomicAddInt64(@Self.FEmptyWaiters, 0) > 0 then
        Self.FNotEmpty.WakeOne();
      Exit(1);
    end;
    if _AtomicAddInt64(@Self.FTakeSeq, 0) <> Ticket then
      Continue;
    if _AtomicAddInt64(@Self.FClosed, 0) <> 0 then
      Exit(2);
    W := Self.FNotFull.Enqueue();
    _AtomicAddInt64(@Self.FFullWaiters, 1);
    try
      { Re-check under registration: W.Wait(0) unregisters without parking
        when the state moved, so the counterpart's wakeup is never lost.  A
        consumed wakeup (wrWoken) is passed on to the next putter. }
      if _AtomicAddInt64(@Self.FClosed, 0) <> 0 then
      begin
        if W.Wait(0) = wrWoken then
          Self.FNotFull.WakeOne();
        Exit(2);
      end;
      if Self.FRing.TryEnqueue(AItem) then
      begin
        if W.Wait(0) = wrWoken then
          Self.FNotFull.WakeOne();
        _AtomicAddInt64(@Self.FPutSeq, 1);
        if _AtomicAddInt64(@Self.FEmptyWaiters, 0) > 0 then
          Self.FNotEmpty.WakeOne();
        Exit(1);
      end;
      if _AtomicAddInt64(@Self.FTakeSeq, 0) <> Ticket then
      begin
        if W.Wait(0) = wrWoken then
          Self.FNotFull.WakeOne();
        Continue;
      end;
      if _AtomicAddInt64(@Self.FClosed, 0) <> 0 then
      begin
        if W.Wait(0) = wrWoken then
          Self.FNotFull.WakeOne();
        Exit(2);
      end;
      try
        if ATimeoutMs < 0 then
          W.Wait(-1)
        else
          W.Wait((Rem + Int64(999999)) div Int64(1000000));
      except
        on E: EFiberCancelled do
        begin
          { A wakeup this waiter may have consumed goes on to the next putter. }
          Self.FNotFull.WakeOne();
          raise;
        end;
      end;
    finally
      _AtomicAddInt64(@Self.FFullWaiters, -1);
    end;
  end;
end;

{ As Offer, for takers.  The ring is tried before the closed flag is read,
  so a closed queue drains the items accepted before Close; only a closed
  and drained queue reports 2. }
function TLockFreeBlockingQueue<T>.Poll(out AItem: T;
  ATimeoutMs: Int64): Int;
var
  W: TWaiter;
  Deadline, Rem: Int64;
  Ticket: Int64;
  V: T;
begin
  Result := 0;
  Deadline := 0;
  if ATimeoutMs > 0 then
    Deadline := MonotonicNowNs() + ATimeoutMs * Int64(1000000);
  while True do
  begin
    if Self.FRing.TryDequeue(V) then
    begin
      AItem := V;
      _AtomicAddInt64(@Self.FTakeSeq, 1);
      if _AtomicAddInt64(@Self.FFullWaiters, 0) > 0 then
        Self.FNotFull.WakeOne();
      Exit(1);
    end;
    if _AtomicAddInt64(@Self.FClosed, 0) <> 0 then
      Exit(2);
    if ATimeoutMs = 0 then
      Exit(0);
    Rem := 0;
    if ATimeoutMs > 0 then
    begin
      Rem := Deadline - MonotonicNowNs();
      if Rem <= 0 then
      begin
        { The budget is spent, but an item may have landed after the fast
          path missed: retry the ring before reporting the timeout. }
        if Self.FRing.TryDequeue(V) then
        begin
          AItem := V;
          _AtomicAddInt64(@Self.FTakeSeq, 1);
          if _AtomicAddInt64(@Self.FFullWaiters, 0) > 0 then
            Self.FNotFull.WakeOne();
          Exit(1);
        end;
        Exit(0);
      end;
    end;
    Ticket := _AtomicAddInt64(@Self.FPutSeq, 0);
    { Ring before closed (as on the fast path above): an enqueue that
      landed after the fast path missed must drain even when Close has
      already been called. }
    if Self.FRing.TryDequeue(V) then
    begin
      AItem := V;
      _AtomicAddInt64(@Self.FTakeSeq, 1);
      if _AtomicAddInt64(@Self.FFullWaiters, 0) > 0 then
        Self.FNotFull.WakeOne();
      Exit(1);
    end;
    if _AtomicAddInt64(@Self.FClosed, 0) <> 0 then
      Exit(2);
    if _AtomicAddInt64(@Self.FPutSeq, 0) <> Ticket then
      Continue;
    { One more ring retry: an enqueue may have landed after the re-check
      above while Close landed just after it. }
    if Self.FRing.TryDequeue(V) then
    begin
      AItem := V;
      _AtomicAddInt64(@Self.FTakeSeq, 1);
      if _AtomicAddInt64(@Self.FFullWaiters, 0) > 0 then
        Self.FNotFull.WakeOne();
      Exit(1);
    end;
    if _AtomicAddInt64(@Self.FClosed, 0) <> 0 then
      Exit(2);
    W := Self.FNotEmpty.Enqueue();
    _AtomicAddInt64(@Self.FEmptyWaiters, 1);
    try
      { Ring before closed under registration too: an item that landed
        just before Close still drains instead of stranding. }
      if Self.FRing.TryDequeue(V) then
      begin
        if W.Wait(0) = wrWoken then
          Self.FNotEmpty.WakeOne();
        AItem := V;
        _AtomicAddInt64(@Self.FTakeSeq, 1);
        if _AtomicAddInt64(@Self.FFullWaiters, 0) > 0 then
          Self.FNotFull.WakeOne();
        Exit(1);
      end;
      if _AtomicAddInt64(@Self.FClosed, 0) <> 0 then
      begin
        if W.Wait(0) = wrWoken then
          Self.FNotEmpty.WakeOne();
        Exit(2);
      end;
      if _AtomicAddInt64(@Self.FPutSeq, 0) <> Ticket then
      begin
        if W.Wait(0) = wrWoken then
          Self.FNotEmpty.WakeOne();
        Continue;
      end;
      { One more ring retry before the park: an enqueue may have landed
        after the re-check above while Close landed just after it. }
      if Self.FRing.TryDequeue(V) then
      begin
        if W.Wait(0) = wrWoken then
          Self.FNotEmpty.WakeOne();
        AItem := V;
        _AtomicAddInt64(@Self.FTakeSeq, 1);
        if _AtomicAddInt64(@Self.FFullWaiters, 0) > 0 then
          Self.FNotFull.WakeOne();
        Exit(1);
      end;
      if _AtomicAddInt64(@Self.FClosed, 0) <> 0 then
      begin
        if W.Wait(0) = wrWoken then
          Self.FNotEmpty.WakeOne();
        Exit(2);
      end;
      try
        if ATimeoutMs < 0 then
          W.Wait(-1)
        else
          W.Wait((Rem + Int64(999999)) div Int64(1000000));
      except
        on E: EFiberCancelled do
        begin
          { A wakeup this waiter may have consumed goes on to the next taker. }
          Self.FNotEmpty.WakeOne();
          raise;
        end;
      end;
    finally
      _AtomicAddInt64(@Self.FEmptyWaiters, -1);
    end;
  end;
end;

procedure TLockFreeBlockingQueue<T>.Put(const AItem: T);
begin
  if Self.Offer(AItem, -1) = 2 then
    raise EQueueClosed.Create('TLockFreeBlockingQueue.Put: the queue is closed');
end;

function TLockFreeBlockingQueue<T>.PutWithin(const AItem: T;
  ATimeoutMs: Int32): Boolean;
var
  Budget: Int64;
  R: Int;
begin
  Budget := ATimeoutMs;
  if Budget < 0 then
    Budget := 0;
  R := Self.Offer(AItem, Budget);
  if R = 2 then
    raise EQueueClosed.Create(
      'TLockFreeBlockingQueue.PutWithin: the queue is closed');
  Result := (R = 1);
end;

function TLockFreeBlockingQueue<T>.TryPut(const AItem: T): Boolean;
begin
  Result := (Self.Offer(AItem, 0) = 1);
end;

function TLockFreeBlockingQueue<T>.Take: T;
var
  V: T;
  R: Int;
begin
  R := Self.Poll(V, -1);
  if R = 2 then
    raise EQueueClosed.Create(
      'TLockFreeBlockingQueue.Take: the queue is closed and drained');
  Result := V;
end;

function TLockFreeBlockingQueue<T>.TakeWithin(ATimeoutMs: Int32;
  out AItem: T): Boolean;
var
  Budget: Int64;
begin
  Budget := ATimeoutMs;
  if Budget < 0 then
    Budget := 0;
  Result := (Self.Poll(AItem, Budget) = 1);
end;

function TLockFreeBlockingQueue<T>.TryTake(out AItem: T): Boolean;
begin
  Result := (Self.Poll(AItem, 0) = 1);
end;

procedure TLockFreeBlockingQueue<T>.Close;
begin
  { No wait happens below, so a pending cancellation cannot be delivered
    mid-Close: Close is not a cancellation point.  TBlockingQueue needs
    NonCancellable here only because it takes its state lock; this class
    takes no lock at all. }
  _AtomicXchgPtr(@Self.FClosed, Pointer(1));
  _AtomicAddInt64(@Self.FPutSeq, 1);
  _AtomicAddInt64(@Self.FTakeSeq, 1);
  Self.FNotEmpty.WakeAll();
  Self.FNotFull.WakeAll();
end;

function TLockFreeBlockingQueue<T>.GetClosed: Boolean;
begin
  Result := (_AtomicAddInt64(@Self.FClosed, 0) <> 0);
end;

function TLockFreeBlockingQueue<T>.GetCount: Int32;
begin
  Result := Int32(Self.FRing.GetCount());
end;

{ Every operation takes FLock for an O(1) (or, for Snapshot, O(n) copy)
  section that never waits while holding it.  The value comparer is called
  under FLock by TryReplace and TryRemove, so a comparer must not call back
  into the dictionary (that would be a self-deadlock: TMutex is not
  recursive). }

constructor TConcurrentDictionary<K, V>.Create(
  AValueComparer: IEqualityComparer<V>);
begin
  inherited Create();
  if AValueComparer = nil then
    raise EConcurrencyError.Create(
      'TConcurrentDictionary.Create: the value comparer is nil');
  Self.FComparer := AValueComparer;
  Self.FLock := TMutex.Create();
  Self.FMap := TDictionary<K, V>.Create();
end;

destructor TConcurrentDictionary<K, V>.Destroy;
begin
  Self.FMap.Free();
  Self.FLock.Free();
  inherited Destroy();
end;

function TConcurrentDictionary<K, V>.PutIfAbsent(const AKey: K;
  const AValue: V): Boolean;
begin
  Self.FLock.Lock();
  try
    if Self.FMap.ContainsKey(AKey) then
      Result := False
    else
    begin
      Self.FMap.Add(AKey, AValue);
      Result := True;
    end;
  finally
    Self.FLock.Unlock();
  end;
end;

function TConcurrentDictionary<K, V>.TryReplace(const AKey: K;
  const AExpected: V; const ANewValue: V): Boolean;
var
  Cur: V;
begin
  Self.FLock.Lock();
  try
    Result := False;
    if Self.FMap.TryGetValue(AKey, Cur) then
      if Self.FComparer.Equals(Cur, AExpected) then
      begin
        Self.FMap.Add(AKey, ANewValue);
        Result := True;
      end;
  finally
    Self.FLock.Unlock();
  end;
end;

function TConcurrentDictionary<K, V>.TryRemove(const AKey: K;
  const AExpected: V): Boolean;
var
  Cur: V;
begin
  Self.FLock.Lock();
  try
    Result := False;
    if Self.FMap.TryGetValue(AKey, Cur) then
      if Self.FComparer.Equals(Cur, AExpected) then
      begin
        Self.FMap.Remove(AKey);
        Result := True;
      end;
  finally
    Self.FLock.Unlock();
  end;
end;

function TConcurrentDictionary<K, V>.TryGet(const AKey: K;
  out AValue: V): Boolean;
begin
  Self.FLock.Lock();
  try
    Result := Self.FMap.TryGetValue(AKey, AValue);
  finally
    Self.FLock.Unlock();
  end;
end;

{ TryGet clears the out value on a miss (see TDictionary.TryGetValue), so
  Result already holds the zero value of V below.  The explicit fallback
  uses a zero-initialised local — the language's spelling of the default
  value of a generic V (there is no Default(V) intrinsic) — with normal
  ARC release semantics for a managed V.  This never raises: unlike
  TDictionary.GetItem, a missing key is not an error here. }
function TConcurrentDictionary<K, V>.GetItem(const AKey: K): V;
var
  Zero: V;
begin
  if not Self.TryGet(AKey, Result) then
    Result := Zero;
end;

{ Upsert through TDictionary's own setter (Add replaces in place), which
  releases the replaced managed value.  The value comparer is not
  consulted: this is last-writer-wins, and the conditional operations stay
  the way to do compare-and-set. }
procedure TConcurrentDictionary<K, V>.SetItem(const AKey: K;
  const AValue: V);
begin
  Self.FLock.Lock();
  try
    Self.FMap[AKey] := AValue;
  finally
    Self.FLock.Unlock();
  end;
end;

{ The copy is built under FLock so it is one instant's contents.  The lock is
  taken before the new map is allocated, so a cancelled wait leaks nothing. }
function TConcurrentDictionary<K, V>.Snapshot: TDictionary<K, V>;
var
  KL: TList<K>;
  VL: TList<V>;
  I: Int;
begin
  Self.FLock.Lock();
  try
    Result := TDictionary<K, V>.Create();
    KL := Self.FMap.Keys();
    VL := Self.FMap.Values();
    try
      for I := 0 to KL.Count - 1 do
        Result.Add(KL[I], VL[I]);
    finally
      KL.Free();
      VL.Free();
    end;
  finally
    Self.FLock.Unlock();
  end;
end;

function TConcurrentDictionary<K, V>.GetCount: Int32;
begin
  Self.FLock.Lock();
  try
    Result := Int32(Self.FMap.Count);
  finally
    Self.FLock.Unlock();
  end;
end;

end.
