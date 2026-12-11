{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit async.reclaim;

{ Epoch-based reclamation shared by the lock-free queue (G3) and the
  lock-free dictionary (G5).  Card G1; design record docs/lock-free-design.adoc
  (the epoch section matches this code).

  PROTOCOL.  A retired node is freed only after the global epoch has advanced
  at least twice past its retire tag: `EpochCollect` advances the global epoch
  by one when every pinned participant holds the current epoch, then frees
  the calling thread's retired nodes (plus adopted orphans) tagged at or
  below (global - 2).  The linearisation point of an advance is the successful
  CAS on the global epoch; a failed CAS still frees what the reloaded epoch
  already covers.  A participant that stays pinned stalls every future
  advance — hence the fibre rule: pin, perform a bounded number of atomic
  steps, unpin, and NEVER park while pinned (no FiberYield, sleep, I/O, lock,
  wait-queue or cancellation wait between EpochPin and EpochUnpin).

  ORDERING.  Only the five full-barrier atomics in runtime.atomic exist (see
  the design document: no acquire/release, no fence, no 32-bit CAS).  Shared
  words are read with the add-zero idiom (`_AtomicAddInt64(addr, 0)`) and
  published with CAS/XCHG.  Pin stores the observed epoch into the record,
  then executes a barrier-atomic before the caller reads any shared node;
  unpin clears the record, then a barrier-atomic.  All collector list surgery
  touches only the collector's own retire list; cross-thread transfers (list
  publication, orphan hand-off and adoption) go through CAS/XCHG, never a
  mutex.  The steady-state pin path (record already allocated) allocates
  nothing, takes no lock and never parks; the FIRST pin or retire on an OS
  thread performs the one lazy allocation plus the lock-free list push and
  hook registration below.

  RECLAMATION RULE.  Retire a node only after it is unreachable from shared
  structure (after the unlinking CAS).  Copy a managed value out from under
  the pin before the CAS that unlinks its node; the free proc releases the
  node's value and storage.  The free proc runs on whichever thread collects,
  with no epoch pinned by the collector on the node's behalf — it must touch
  only the retired node.

  THREAD-EXIT CHOICE (card G1 header rule).  The hook mechanism: the
  per-thread exit hook `_BlaiseThreadAtExit` from runtime.mem, declared here
  with `external name` — the same binding async.thread and runtime.fibretable
  already use from the stdlib, so no RTL change was needed (the stop condition
  does not trigger).  The hook runs ON the exiting thread, reads that
  thread's [NativeTLS] record, marks it unpinned (a stale pinned stamp would
  stall every future advance), and pushes its retire chain onto the global
  orphan stack for the next collector to adopt.  If hook registration fails
  (slots are finite), the record stays linked and its leftovers are freed at
  process exit instead.  The main thread gets no thread-exit hook (see the
  async.thread header: its root handle is finished by finalization, and hooks
  run from exit() after unit globals release on macOS); the main thread's
  retired nodes are freed by this unit's finalization like everything else
  still retired.  At process shutdown the finalization below frees every
  remaining retired node; no thread can still be pinned then by the same
  contract the rest of the runtime assumes. }

interface

type
  { Frees one retired node: releases the node's value, then its storage.
    Runs on the collecting thread; touches only the retired node. }
  TRetireProc = procedure(APtr: Pointer);

{ Enter a critical region on the calling OS thread.  Nested pins count; only
  the outermost pin stores the epoch. }
procedure EpochPin;
{ Leave a critical region.  Only the outermost unpin clears the record.
  Unpin without pin is a no-op. }
procedure EpochUnpin;
{ Tag APtr with the current epoch on the calling thread's retire list.
  Retire only unreachable nodes (after the unlinking CAS).  Every 64th retire
  calls EpochCollect. }
procedure EpochRetire(APtr: Pointer; AFree: TRetireProc);
{ Adopt orphans; try to advance the global epoch one step; free what the
  reloaded epoch already covers (tagged at or below global - 2).  Optional
  to call; never blocks. }
procedure EpochCollect;
{ Retired but not yet freed, over all participants plus orphans.  Advisory
  (racy under concurrency); exact when quiescent.  For tests. }
function EpochPendingCount: Int64;

implementation

uses
  runtime.atomic;

function _BlaiseThreadAtExit(Fn, Arg: Pointer): Int32;
  external name '_BlaiseThreadAtExit';

const
  UNPINNED_EPOCH = -1;    { TParticipant.Epoch when the thread holds no pin;
                            epochs start at 0 and only grow, so -1 is unique }
  RETIRE_COLLECT_MASK = 63; { call EpochCollect every 64 retires (power of two) }

type
  PRetireNode = ^TRetireNode;
  TRetireNode = record
    Next: Pointer;        { next node on the owner's list, or orphan stack }
    Epoch: Int64;         { global epoch observed at retire time }
    Ptr: Pointer;         { the retired node }
    Free: TRetireProc;    { how to free it }
  end;

  PParticipant = ^TParticipant;
  TParticipant = record
    Next: Pointer;        { next record on the global participant stack }
    Epoch: Int64;         { UNPINNED_EPOCH, else the epoch observed at pin }
    Depth: Int32;         { nesting depth; only outermost pin/unpin act }
    Hooked: Int32;        { thread-exit hook registered for this thread }
    RetireHead: Pointer;  { head of this thread's retire list (owner-only) }
    RetireCount: Int64;   { nodes on RetireHead (owner-only) }
  end;

var
  GEpoch: Int64;          { global epoch; mutated only through atomics }
  GPartHead: Pointer;     { Treiber stack of PParticipant: push-only, records
                            are never unlinked, so a scan needs no lock }
  GOrphanHead: Pointer;   { Treiber stack of PRetireNode handed off at exit }
  GOrphanCount: Int64;    { nodes on GOrphanHead (atomic) }

threadvar
  { This OS thread's participant record — [NativeTLS], NOT fibre-local: a
    fibre can migrate between OS threads between operations, but never inside
    one pinned region, which contains no park point, so the record is stable
    for the whole region.  Plain pointer: no managed threadvar finaliser. }
  [NativeTLS] GTLParticipant: PParticipant;

{ Runs ON the exiting thread: mark its record unpinned and hand its retire
  chain to the orphan stack.  Uses only lock-free atomics: no mutex, no
  allocation, no pin.  A thread that never pinned or retired has no record
  and nothing to hand off. }
procedure ReclaimThreadExit(AArg: Pointer);
var
  P: PParticipant;
  Head, Tail, N: PRetireNode;
  Old: Pointer;
  C: Int64;
begin
  P := GTLParticipant;
  if P = nil then
    Exit;
  { Unconditional: nobody can reach through this thread after exit, and a
    stale pinned stamp would stall every future epoch advance. }
  P^.Epoch := UNPINNED_EPOCH;
  _AtomicAddInt64(@P^.Epoch, 0);
  P^.Depth := 0;
  Head := PRetireNode(_AtomicAddInt64(@P^.RetireHead, 0));
  if Head = nil then
    Exit;
  P^.RetireHead := nil;
  P^.RetireCount := 0;
  C := 0;
  Tail := Head;
  N := Head;
  while N <> nil do
  begin
    C := C + 1;
    Tail := N;
    N := PRetireNode(N^.Next);
  end;
  { Treiber push of the whole chain: concurrent pushes may land above it. }
  repeat
    Old := Pointer(_AtomicAddInt64(@GOrphanHead, 0));
    Tail^.Next := Old;
  until _AtomicCASPtr(@GOrphanHead, Old, Head);
  _AtomicAddInt64(@GOrphanCount, C);
end;

{ The calling thread's record, allocating and publishing it on first use.
  Starts unpinned, so a concurrent collector scan that misses the push (or
  sees it before the first pin) is still correct. }
function EnsureParticipant: PParticipant;
var
  P: PParticipant;
  Old: Pointer;
begin
  P := GTLParticipant;
  if P = nil then
  begin
    P := PParticipant(GetMem(SizeOf(TParticipant)));
    P^.Next := nil;
    P^.Epoch := UNPINNED_EPOCH;
    P^.Depth := 0;
    P^.Hooked := 0;
    P^.RetireHead := nil;
    P^.RetireCount := 0;
    repeat
      Old := Pointer(_AtomicAddInt64(@GPartHead, 0));
      P^.Next := Old;
    until _AtomicCASPtr(@GPartHead, Old, P);
    { Same binding async.thread and runtime.fibretable already use; no RTL
      change.  On failure the record stays linked and finalization frees its
      leftovers at process exit (see the header). }
    if _BlaiseThreadAtExit(Pointer(@ReclaimThreadExit), nil) = 0 then
      P^.Hooked := 1;
    GTLParticipant := P;
  end;
  Result := P;
end;

{ True when no participant blocks an advance from ACur: every pinned record
  holds ACur.  Records are never unlinked, so the walk needs no lock; a
  record pushed concurrently starts unpinned and cannot block. }
function ParticipantsCurrent(ACur: Int64): Boolean;
var
  P: PParticipant;
  E: Int64;
begin
  P := PParticipant(Pointer(_AtomicAddInt64(@GPartHead, 0)));
  while P <> nil do
  begin
    E := _AtomicAddInt64(@P^.Epoch, 0);
    if (E <> UNPINNED_EPOCH) and (E <> ACur) then
    begin
      Result := False;
      Exit;
    end;
    P := PParticipant(P^.Next);
  end;
  Result := True;
end;

{ Free the caller's nodes tagged at or below AMaxEpoch; keep the rest.
  Owner-only list surgery: plain pointer writes, no atomics needed. }
procedure FreeEligible(AP: PParticipant; AMaxEpoch: Int64);
var
  Keep, KeepTail, N, Next: PRetireNode;
  F: TRetireProc;
begin
  Keep := nil;
  KeepTail := nil;
  N := PRetireNode(AP^.RetireHead);
  AP^.RetireHead := nil;
  AP^.RetireCount := 0;
  while N <> nil do
  begin
    Next := PRetireNode(N^.Next);
    if N^.Epoch <= AMaxEpoch then
    begin
      F := N^.Free;
      F(N^.Ptr);
      FreeMem(N);
    end
    else
    begin
      N^.Next := nil;
      if KeepTail = nil then
      begin
        Keep := N;
        KeepTail := N;
      end
      else
      begin
        KeepTail^.Next := Pointer(N);
        KeepTail := N;
      end;
      AP^.RetireCount := AP^.RetireCount + 1;
    end;
    N := Next;
  end;
  AP^.RetireHead := Pointer(Keep);
end;

{ Move the whole orphan stack onto the caller's retire list, tags preserved.
  The XCHG claims the stack; chained nodes are then owner-local. }
procedure AdoptOrphans(AP: PParticipant);
var
  Head, Tail, N: PRetireNode;
  C: Int64;
begin
  Head := PRetireNode(_AtomicXchgPtr(@GOrphanHead, nil));
  if Head = nil then
    Exit;
  C := 0;
  Tail := Head;
  N := Head;
  while N <> nil do
  begin
    C := C + 1;
    Tail := N;
    N := PRetireNode(N^.Next);
  end;
  Tail^.Next := AP^.RetireHead;
  AP^.RetireHead := Pointer(Head);
  AP^.RetireCount := AP^.RetireCount + C;
  _AtomicAddInt64(@GOrphanCount, -C);
end;

{ Free one chain of retire nodes regardless of tags (process shutdown: no
  thread can still be pinned, per the header contract). }
procedure FreeChain(AHead: Pointer);
var
  N, Next: PRetireNode;
  F: TRetireProc;
begin
  N := PRetireNode(AHead);
  while N <> nil do
  begin
    Next := PRetireNode(N^.Next);
    F := N^.Free;
    F(N^.Ptr);
    FreeMem(N);
    N := Next;
  end;
end;

procedure EpochPin;
var
  P: PParticipant;
begin
  P := EnsureParticipant();
  if P^.Depth > 0 then
  begin
    P^.Depth := P^.Depth + 1;
    Exit;
  end;
  { Store the current global epoch, then a full barrier before the caller
    reads any shared node (add-zero is a full barrier on both ISAs; no
    standalone fence exists). }
  P^.Epoch := _AtomicAddInt64(@GEpoch, 0);
  _AtomicAddInt64(@P^.Epoch, 0);
  P^.Depth := 1;
end;

procedure EpochUnpin;
var
  P: PParticipant;
begin
  P := GTLParticipant;
  if P = nil then
    Exit;
  if P^.Depth <= 0 then
    Exit;
  P^.Depth := P^.Depth - 1;
  if P^.Depth > 0 then
    Exit;
  P^.Epoch := UNPINNED_EPOCH;
  { Full barrier: the clear must reach a collector's scan. }
  _AtomicAddInt64(@P^.Epoch, 0);
end;

procedure EpochRetire(APtr: Pointer; AFree: TRetireProc);
var
  P: PParticipant;
  N: PRetireNode;
begin
  P := EnsureParticipant();
  N := PRetireNode(GetMem(SizeOf(TRetireNode)));
  N^.Next := P^.RetireHead;
  N^.Epoch := _AtomicAddInt64(@GEpoch, 0);
  N^.Ptr := APtr;
  N^.Free := AFree;
  P^.RetireHead := Pointer(N);
  P^.RetireCount := P^.RetireCount + 1;
  if (P^.RetireCount and RETIRE_COLLECT_MASK) = 0 then
    EpochCollect();
end;

procedure EpochCollect;
var
  P: PParticipant;
  Cur, R: Int64;
begin
  P := EnsureParticipant();
  AdoptOrphans(P);
  Cur := _AtomicAddInt64(@GEpoch, 0);
  if ParticipantsCurrent(Cur) then
    _AtomicCASPtr(@GEpoch, Pointer(Cur), Pointer(Cur + 1));
  { Whatever advanced (this call or another thread), the reloaded epoch R
    rests on R completed advances, each of which saw every pinned participant
    current — so tags at or below R - 2 are freeable. }
  R := _AtomicAddInt64(@GEpoch, 0);
  if R >= 2 then
    FreeEligible(P, R - 2);
end;

function EpochPendingCount: Int64;
var
  P: PParticipant;
  Total: Int64;
begin
  Total := _AtomicAddInt64(@GOrphanCount, 0);
  P := PParticipant(Pointer(_AtomicAddInt64(@GPartHead, 0)));
  while P <> nil do
  begin
    Total := Total + P^.RetireCount;
    P := PParticipant(P^.Next);
  end;
  Result := Total;
end;

{ Process shutdown: free everything still retired — every participant list
  and the orphan stack, regardless of tags. }
procedure FreeAllRetired;
var
  P: PParticipant;
begin
  P := PParticipant(Pointer(_AtomicAddInt64(@GPartHead, 0)));
  while P <> nil do
  begin
    FreeChain(P^.RetireHead);
    P^.RetireHead := nil;
    P^.RetireCount := 0;
    P := PParticipant(P^.Next);
  end;
  FreeChain(_AtomicXchgPtr(@GOrphanHead, nil));
end;

initialization
  GEpoch := 0;
  GPartHead := nil;
  GOrphanHead := nil;
  GOrphanCount := 0;

finalization
  FreeAllRetired();

end.
