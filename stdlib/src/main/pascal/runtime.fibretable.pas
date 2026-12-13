{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit runtime.fibretable;

{ The fibre table and the per-thread table (docs/runtime-abi.adoc, "The fibre
  table and the per-thread table", "The switch protocol and what a stopped
  reader sees", "Order of stores", "Exported symbols and the locator").

  pdr reads both tables from outside the process with ordinary memory reads
  while every OS thread is stopped; this unit is their only writer.  The two
  headers are the data symbols g_fibre_table and g_thread_table (ELF and PE:
  bare; Mach-O: one more leading underscore, which the backend adds).  The
  unit is named runtime.* ON PURPOSE: the unit-name prefix is what makes the
  backends emit a unit's globals under their bare names (IsUnmangledUnit), and
  a table the debugger finds by a fixed name must not carry a unit prefix.
  The file lives in the stdlib because it is part of the fibre runtime:
  async.fibers.context and async.fibers use it, so a program that never links the fibre
  runtime does not link the tables and pays nothing.

  LAYOUT (frozen by the ABI document; a change bumps the version fields).
    header (64 bytes)  Magic 0, Version 8, HeaderSize 12, EntrySize 16,
      ContextVersion 20, EntryCount 24, EntryCapacity 32, Entries 40,
      Generation 48, TlsTemplateAddr 56.
    fibre entry (128 bytes)  Gen 0, Id 8, State 16, Flags 20, SavedSP 24,
      SavedPC 32, SavedFP 40, CurOsThread 48, LastOsThread 56, SwitchCount 64,
      SlotBlock 72, SlotSize 80, BoundOsThread 88, StackBase 96, StackSize 104,
      Name 112, Context 120.
    thread entry (32 bytes)  OsThreadId 0, ActiveCtx 8, RootCtx 16, Flags 24.

  STORAGE.  Both entry arrays are anonymous mappings made once at start-up and
  never moved or freed, so an entry's address is stable for the life of the
  process and a context's Entry pointer never goes stale.  The ABI allows the
  arrays to grow by copying; this implementation instead reserves the whole
  capacity up front (untouched pages cost address space only) and publishes
  that capacity.  When the fibre table is full a new fibre simply has no
  entry (it runs, unpublished); nothing else depends on an entry existing.
  The writers serialise on one spin lock (add and remove of an entry, claim and
  release of a thread entry); the switch path takes no lock, because it only
  writes the two entries of the contexts it switches between.

  THE SWITCH PROTOCOL.  FiberSwitchBegin (before the register swap) makes both
  entries' Gen odd, then writes the outgoing and incoming fields.  FiberSwitchEnd
  (the first code on the incoming stack after the swap, in the continuation of
  FiberSwitch and at the start of FiberTrampoline) publishes the thread table's
  ActiveCtx, installs g_active_ctx, fills the outgoing entry's saved SP, PC and
  FP from the frame at its saved stack pointer and makes both Gen even again.
  The cross-thread rule (the scheduler makes a parked fibre resumable only after
  the completion step) already holds in async.fibers: a yielded or blocked task
  is re-enqueued or settled by its owning worker after FiberSwitch returned.
  The outgoing entry is handed from Begin to End in two native-TLS cells (the
  swap never leaves the OS thread).  Stores to the fields are plain aligned
  stores written in source order, which the backends emit as written (no store
  reordering); Flags bits that another thread may change (CancelPending) go
  through a compare-and-swap on the aligned 8-byte word that holds State and
  Flags.

  OS THREAD ID.  The kernel thread id on Linux (gettid), the LWP id on FreeBSD
  (thr_self), the 64-bit thread id pthread_threadid_np returns on macOS (the
  value pdr's macOS adapter reports) and GetCurrentThreadId on Windows.  The
  FreeBSD and Windows guest runs of the fibre suites exercised these paths
  (docs/concurrency-guide.adoc, "Platforms and verification").

  ROOTS.  FiberEntryAddRoot registers the calling thread's root context,
  claims the thread's thread-table entry and registers a thread-exit handler
  that releases both.  FiberCreateMain calls it for the main thread.  Every
  other root (a foreign pthread, a TThread thread) is attached lazily by
  runtime.context, which calls out on attach and on teardown: this unit's
  initialization section installs FtRootAttached and FtRootDetached with
  CtxSetRootHooks.  Attach publishes the root (FiberEntryAddRoot returns the
  existing entry for the main thread, so nothing is registered twice).
  Teardown (thread exit, or DetachCurrentThread) releases the root's entry and
  the thread's entry before the context is freed; a later attach on the same
  thread claims fresh ones.  A context that is not the thread's root (an
  executor submission's fresh context, with a scheduler created inside it)
  shares the root's entry and never replaces it.

  NOT HERE.  This unit writes neither the Bound flag nor BoundOsThread: FiberBind
  and FiberUnbind in async.fibers write them.  The Name field stays 0. }

interface

uses
  runtime.context;

type
  { Header of either table (64 bytes).  The thread table leaves ContextVersion
    and TlsTemplateAddr zero. }
  TFibreTableHeader = record
    Magic: UInt64;
    Version: UInt32;
    HeaderSize: UInt32;
    EntrySize: UInt32;
    ContextVersion: UInt32;
    EntryCount: Int64;
    EntryCapacity: Int64;
    Entries: Pointer;
    Generation: UInt64;
    TlsTemplateAddr: Pointer;
  end;

  PFibreEntry = ^TFibreEntry;
  TFibreEntry = record
    Gen: UInt64;
    Id: UInt64;
    State: UInt32;
    Flags: UInt32;
    SavedSP: Pointer;
    SavedPC: Pointer;
    SavedFP: Pointer;
    CurOsThread: UInt64;
    LastOsThread: UInt64;
    SwitchCount: UInt64;
    SlotBlock: Pointer;
    SlotSize: Int64;
    BoundOsThread: UInt64;
    StackBase: Pointer;
    StackSize: Int64;
    Name: Pointer;
    Context: Pointer;
  end;

  PThreadEntry = ^TThreadEntry;
  TThreadEntry = record
    OsThreadId: UInt64;
    ActiveCtx: Pointer;
    RootCtx: Pointer;
    Flags: UInt32;
    Reserved: UInt32;
  end;

const
  FIBRE_TABLE_VERSION = 1;
  FIBRE_HEADER_SIZE   = 64;
  FIBRE_ENTRY_SIZE    = 128;
  THREAD_ENTRY_SIZE   = 32;

  { 'BLFIBTBL' and 'BLTHRTBL' as little-endian 64-bit words. }
  FIBRE_MAGIC  = $4C42544249464C42;
  THREAD_MAGIC = $4C42545248544C42;

  { TFibreEntry.State }
  FST_FREE      = 0;
  FST_READY     = 1;
  FST_RUNNING   = 2;
  FST_SLEEPING  = 3;
  FST_BLOCKED   = 4;
  FST_DONE      = 5;
  FST_FAILED    = 6;
  FST_CANCELLED = 7;
  FST_SWITCHED  = 8;

  { TFibreEntry.Flags }
  FFLAG_ROOT           = 1;
  FFLAG_BOUND          = 2;
  FFLAG_CANCEL_PENDING = 4;

  { TThreadEntry.Flags }
  TFLAG_POOL_WORKER = 1;

var
  { The published headers.  Their addresses are the locator's first two
    addresses. }
  g_fibre_table: TFibreTableHeader;
  g_thread_table: TFibreTableHeader;

{ The calling OS thread's id in the numbering pdr reports (cached per thread). }
function FibreOsThreadId: UInt64;

{ Register the root context ACtx of the calling thread (a no-op returning the
  existing entry when ACtx already has one), claim the thread's thread-table
  entry and arm the thread-exit release.  nil if the table is full. }
function FiberEntryAddRoot(ACtx: PSlotContext): PFibreEntry;

{ Register a spawned fibre's context.  ASavedSP is the fibre's initial saved
  stack pointer (the synthetic first frame, whose PC is the trampoline and
  whose FP is 0); the entry starts Ready.  nil if the table is full. }
function FiberEntryAddFibre(ACtx: PSlotContext; ASavedSP: Pointer;
  AStackBase: Pointer; AStackSize: Int64): PFibreEntry;

{ Release an entry: State Free first, then the rest.  Detaches it from its
  context.  Safe on nil. }
procedure FiberEntryRemove(AEntry: PFibreEntry);

{ Read the resume address and the frame pointer out of the frame at the saved
  stack pointer ASP (the frame shape of the ABI document). }
procedure FibreSavedFrame(ASP: Pointer; out APC, AFP: Pointer);

{ Set or clear a Flags bit of the entry, only while it still belongs to the
  fibre AId (an entry is recycled; an id never is).  Safe from any thread. }
procedure FiberEntryFlag(AEntry: PFibreEntry; AId: UInt64; AMask: UInt32;
  ASet: Boolean);

{ The thread table entry of the calling thread gets the PoolWorker flag (it
  stays set: a thread that has run a pool worker loop, including the caller
  that joins a multicore batch, keeps it). }
procedure FibreThreadMarkPoolWorker;

{ The switch protocol.  Begin: AOut leaves, AIn is entered, on the calling
  thread; AOutSPAddr is the address of the outgoing fibre's saved stack
  pointer cell; AParkState is the State the outgoing entry takes (0 = Ready,
  or Switched for a root).  End: the first code on the incoming stack; AMyCtx
  and AMy are the incoming fibre's context and entry (AMy may be nil). }
procedure FibreSwitchBegin(AOut, AIn: PFibreEntry; AOutSPAddr: Pointer;
  AParkState: UInt32);
procedure FibreSwitchEnd(AMyCtx: PSlotContext; AMy: PFibreEntry);

implementation

function _libc_mmap(Addr: Pointer; Length: Int64; Prot, Flags, Fd: Int32;
  Offset: Int64): Pointer; external name 'mmap';
function _MapAnonFlag: Int32; external name '_MapAnonFlag';
procedure _TlsTemplate(out AImage: Pointer; out AFileSz, AMemSz, AAlign: Int64);
  external name '_TlsTemplate';
function _BlaiseThreadAtExit(Fn, Arg: Pointer): Int32;
  external name '_BlaiseThreadAtExit';
function _AtomicXchgPtr(Ptr: Pointer; NewVal: Pointer): Pointer;
  external name '_AtomicXchgPtr';
function _AtomicCASPtr(Ptr: Pointer; Expected, NewVal: Pointer): Boolean;
  external name '_AtomicCASPtr';

{$IFDEF WINDOWS}
function GetCurrentThreadId: UInt32; external 'kernel32' name 'GetCurrentThreadId';
{$ELSE}
{$IFDEF DARWIN}
function pthread_threadid_np(AThread: Pointer; ATid: Pointer): Int32;
  external name 'pthread_threadid_np';
{$ELSE}
{$IFDEF FREEBSD}
function thr_self(ATid: Pointer): Int32; external name 'thr_self';
{$ENDIF}
{$ENDIF}
{$ENDIF}

const
  FIBRE_CAPACITY_MAX  = 1048576;   { 128 MiB of address space }
  FIBRE_CAPACITY_MIN  = 1024;
  THREAD_CAPACITY     = 8192;      { 256 KiB }

type
  PInt32Ft = ^Int32;
  PInt64Ft = ^Int64;
  PPtrFt = ^Pointer;
  PUInt8Ft = ^UInt8;

var
  GFtLock: Int64;           { spin lock of the writers; 0 = free }
  GFtFreeIdx: PInt32Ft;     { free entry indices (a stack) }
  GFtFreeTop: Int64;
  GFtThreadCap: Int64;

{ [NativeTLS]: all of these describe the OS thread, are read by the switch
  with no valid context, and must not themselves need one.  GFtPrevEntry and
  GFtPrevSP carry the outgoing entry from FibreSwitchBegin to FibreSwitchEnd
  across the register swap (which never leaves the thread). }
threadvar
  [NativeTLS] GFtTid: UInt64;
  [NativeTLS] GFtThreadEntry: PThreadEntry;
  [NativeTLS] GFtRootEntry: PFibreEntry;
  [NativeTLS] GFtExitArmed: Int;
  [NativeTLS] GFtPrevEntry: PFibreEntry;
  [NativeTLS] GFtPrevSP: Pointer;

{ ---------------------------------------------------------------------------
  OS thread id
  --------------------------------------------------------------------------- }
{$IFDEF WINDOWS}
function FtRawThreadId: UInt64;
begin
  Result := GetCurrentThreadId();
end;
{$ELSE}
{$IFDEF DARWIN}
function FtRawThreadId: UInt64;
var
  T: UInt64;
begin
  T := 0;
  pthread_threadid_np(nil, @T);
  Result := T;
end;
{$ELSE}
{$IFDEF FREEBSD}
function FtRawThreadId: UInt64;
var
  T: Int64;
begin
  T := 0;
  thr_self(@T);
  Result := UInt64(T);
end;
{$ELSE}
{ Linux: the gettid system call, a raw syscall so that static and libc builds
  agree. }
{$IFDEF CPUARM64}
function FtRawGetTid: Int64; assembler; nostackframe;
asm
    mov x8, #178
    svc #0
    ret
end;
{$ELSE}
function FtRawGetTid: Int64; assembler; nostackframe;
asm
    movl $186, %eax
    syscall
    ret
end;
{$ENDIF}
function FtRawThreadId: UInt64;
begin
  Result := UInt64(FtRawGetTid());
end;
{$ENDIF}
{$ENDIF}
{$ENDIF}

function FibreOsThreadId: UInt64;
begin
  Result := GFtTid;
  if Result = 0 then
  begin
    Result := FtRawThreadId();
    GFtTid := Result;
  end;
end;

{ ---------------------------------------------------------------------------
  Locking and storage
  --------------------------------------------------------------------------- }

procedure FtLock;
begin
  while not _AtomicCASPtr(@GFtLock, nil, Pointer(1)) do
  begin
  end;
end;

procedure FtUnlock;
begin
  _AtomicXchgPtr(@GFtLock, nil);
end;

function FtMapZero(ABytes: Int64): Pointer;
var
  P: Pointer;
begin
  { PROT_READ|PROT_WRITE, MAP_PRIVATE|anonymous: zero-filled pages. }
  P := _libc_mmap(nil, ABytes, 3, 2 or _MapAnonFlag(), -1, 0);
  if (P = nil) or (P = Pointer(-1)) then
    Result := nil
  else
    Result := P;
end;

procedure FtBumpGen(AHdr: Pointer);
var
  H: ^TFibreTableHeader;
begin
  H := AHdr;
  H^.Generation := H^.Generation + 1;
end;

procedure FtInitTables;
var
  Cap: Int64;
  Ents, Idx: Pointer;
  Img: Pointer;
  FileSz, MemSz, Align: Int64;
begin
  Cap := FIBRE_CAPACITY_MAX;
  Ents := nil;
  Idx := nil;
  while Cap >= FIBRE_CAPACITY_MIN do
  begin
    Ents := FtMapZero(Cap * FIBRE_ENTRY_SIZE);
    if Ents <> nil then
    begin
      Idx := FtMapZero(Cap * 4);
      if Idx <> nil then
        Break;
    end;
    Ents := nil;
    Cap := Cap div 2;
  end;
  if (Ents = nil) or (Idx = nil) then
    Cap := 0;

  Img := nil;
  FileSz := 0;
  MemSz := 0;
  Align := 1;
  _TlsTemplate(Img, FileSz, MemSz, Align);
  if MemSz = 0 then
    Img := nil;

  g_fibre_table.Magic := FIBRE_MAGIC;
  g_fibre_table.Version := FIBRE_TABLE_VERSION;
  g_fibre_table.HeaderSize := FIBRE_HEADER_SIZE;
  g_fibre_table.EntrySize := FIBRE_ENTRY_SIZE;
  g_fibre_table.ContextVersion := CTX_VERSION;
  g_fibre_table.EntryCount := 0;
  g_fibre_table.Generation := 0;
  g_fibre_table.TlsTemplateAddr := Img;
  if Cap > 0 then
  begin
    g_fibre_table.Entries := Ents;
    g_fibre_table.EntryCapacity := Cap;
    GFtFreeIdx := PInt32Ft(Idx);
  end
  else
  begin
    g_fibre_table.Entries := nil;
    g_fibre_table.EntryCapacity := 0;
  end;
  GFtFreeTop := 0;

  GFtThreadCap := THREAD_CAPACITY;
  Ents := FtMapZero(GFtThreadCap * THREAD_ENTRY_SIZE);
  if Ents = nil then
    GFtThreadCap := 0;
  g_thread_table.Magic := THREAD_MAGIC;
  g_thread_table.Version := FIBRE_TABLE_VERSION;
  g_thread_table.HeaderSize := FIBRE_HEADER_SIZE;
  g_thread_table.EntrySize := THREAD_ENTRY_SIZE;
  g_thread_table.ContextVersion := 0;
  g_thread_table.EntryCount := 0;
  g_thread_table.Generation := 0;
  g_thread_table.TlsTemplateAddr := nil;
  if GFtThreadCap > 0 then
  begin
    g_thread_table.Entries := Ents;
    g_thread_table.EntryCapacity := GFtThreadCap;
  end
  else
  begin
    g_thread_table.Entries := nil;
    g_thread_table.EntryCapacity := 0;
  end;
end;

{ ---------------------------------------------------------------------------
  Entries
  --------------------------------------------------------------------------- }

function FtEntryAt(AIndex: Int64): PFibreEntry;
begin
  Result := PFibreEntry(g_fibre_table.Entries + AIndex * FIBRE_ENTRY_SIZE);
end;

function FtIndexOf(AEntry: PFibreEntry): Int64;
begin
  Result := (Int64(UInt(AEntry)) - Int64(UInt(g_fibre_table.Entries))) div
            FIBRE_ENTRY_SIZE;
end;

{ Take an unused entry (State Free, every other field zero) and its index; nil
  when the table is full or absent.  Caller holds the lock. }
function FtTakeEntry: PFibreEntry;
var
  Idx: Int64;
begin
  Result := nil;
  if g_fibre_table.EntryCapacity = 0 then Exit;
  if GFtFreeTop > 0 then
  begin
    GFtFreeTop := GFtFreeTop - 1;
    Idx := Int64(PInt32Ft(Pointer(GFtFreeIdx) + GFtFreeTop * 4)^);
  end
  else
  begin
    if g_fibre_table.EntryCount >= g_fibre_table.EntryCapacity then Exit;
    Idx := g_fibre_table.EntryCount;
  end;
  Result := FtEntryAt(Idx);
end;

{ Publish a filled entry (ABI "Adding an entry"): the caller already stored
  every field but State.  Id is stored before the other fields, State last,
  then EntryCount (if the index is at or past it) and Generation. }
procedure FtPublishEntry(AEntry: PFibreEntry; AState: UInt32);
var
  Idx: Int64;
begin
  AEntry^.State := AState;
  Idx := FtIndexOf(AEntry);
  if Idx >= g_fibre_table.EntryCount then
    g_fibre_table.EntryCount := Idx + 1;
  FtBumpGen(@g_fibre_table);
end;

procedure FtFillEntry(E: PFibreEntry; ACtx: PSlotContext; AFlags: UInt32;
  ASavedSP: Pointer; AStackBase: Pointer; AStackSize: Int64);
var
  T: UInt64;
  PC, FP: Pointer;
begin
  T := 0;
  PC := nil;
  FP := nil;
  if ASavedSP <> nil then
    FibreSavedFrame(ASavedSP, PC, FP);
  E^.Id := ACtx^.Id;
  E^.Flags := AFlags;
  E^.SavedSP := ASavedSP;
  E^.SavedPC := PC;
  E^.SavedFP := FP;
  if (AFlags and FFLAG_ROOT) <> 0 then
    T := FibreOsThreadId();
  E^.CurOsThread := T;
  E^.LastOsThread := T;
  E^.SwitchCount := 0;
  E^.SlotBlock := ACtx^.SlotBlock;
  E^.SlotSize := ACtx^.SlotSize;
  E^.BoundOsThread := 0;
  E^.StackBase := AStackBase;
  E^.StackSize := AStackSize;
  E^.Name := nil;
  E^.Context := ACtx;
  ACtx^.Entry := E;
end;

function FiberEntryAddFibre(ACtx: PSlotContext; ASavedSP: Pointer;
  AStackBase: Pointer; AStackSize: Int64): PFibreEntry;
var
  E: PFibreEntry;
begin
  Result := nil;
  if ACtx = nil then Exit;
  FtLock();
  E := FtTakeEntry();
  if E <> nil then
  begin
    FtFillEntry(E, ACtx, 0, ASavedSP, AStackBase, AStackSize);
    FtPublishEntry(E, FST_READY);
  end;
  FtUnlock();
  Result := E;
end;

procedure FiberEntryRemove(AEntry: PFibreEntry);
var
  C: PSlotContext;
  Idx: Int64;
begin
  if AEntry = nil then Exit;
  FtLock();
  AEntry^.State := FST_FREE;
  C := PSlotContext(AEntry^.Context);
  if C <> nil then
    C^.Entry := nil;
  AEntry^.Flags := 0;
  AEntry^.SavedSP := nil;
  AEntry^.SavedPC := nil;
  AEntry^.SavedFP := nil;
  AEntry^.CurOsThread := 0;
  AEntry^.LastOsThread := 0;
  AEntry^.SwitchCount := 0;
  AEntry^.SlotBlock := nil;
  AEntry^.SlotSize := 0;
  AEntry^.BoundOsThread := 0;
  AEntry^.StackBase := nil;
  AEntry^.StackSize := 0;
  AEntry^.Name := nil;
  AEntry^.Context := nil;
  AEntry^.Id := 0;
  { Gen keeps counting through reuse, and stays even. }
  if (AEntry^.Gen and 1) <> 0 then
    AEntry^.Gen := AEntry^.Gen + 1;
  Idx := FtIndexOf(AEntry);
  PInt32Ft(Pointer(GFtFreeIdx) + GFtFreeTop * 4)^ := Int32(Idx);
  GFtFreeTop := GFtFreeTop + 1;
  FtBumpGen(@g_fibre_table);
  FtUnlock();
end;

procedure FibreSavedFrame(ASP: Pointer; out APC, AFP: Pointer);
begin
{$IFDEF CPUARM64}
  AFP := PPtrFt(ASP + 80)^;
  APC := PPtrFt(ASP + 88)^;
{$ELSE}
  AFP := PPtrFt(ASP + 40)^;
  APC := PPtrFt(ASP + 48)^;
{$ENDIF}
end;

procedure FiberEntryFlag(AEntry: PFibreEntry; AId: UInt64; AMask: UInt32;
  ASet: Boolean);
var
  W: Pointer;
  Old, New, Bits: Int64;
begin
  if (AEntry = nil) or (AId = 0) then Exit;
  W := Pointer(AEntry) + 16;       { State (low half) and Flags (high half) }
  Bits := Int64(AMask) shl 32;
  while AEntry^.Id = AId do
  begin
    Old := PInt64Ft(W)^;
    if ASet then
      New := Old or Bits
    else
      New := Old and (not Bits);
    if Old = New then Exit;
    if _AtomicCASPtr(W, Pointer(Old), Pointer(New)) then Exit;
  end;
end;

{ ---------------------------------------------------------------------------
  Thread table
  --------------------------------------------------------------------------- }

{ Release the calling thread's thread-table entry (if it has one). }
procedure FtThreadRelease;
var
  TE: PThreadEntry;
begin
  TE := GFtThreadEntry;
  GFtThreadEntry := nil;
  if TE <> nil then
  begin
    TE^.OsThreadId := 0;
    TE^.ActiveCtx := nil;
    TE^.RootCtx := nil;
    TE^.Flags := 0;
    FtLock();
    FtBumpGen(@g_thread_table);
    FtUnlock();
  end;
end;

procedure FtThreadExitRelease(AArg: Pointer);
var
  RE: PFibreEntry;
begin
  RE := GFtRootEntry;
  GFtRootEntry := nil;
  if RE <> nil then
  begin
    { The root context is still alive here (runtime.context's own exit handler
      was registered earlier and runs after this one), unless an earlier
      DetachCurrentThread freed it. }
    if CtxRoot() <> PSlotContext(RE^.Context) then
      RE^.Context := nil;
    FiberEntryRemove(RE);
  end;
  FtThreadRelease();
  GFtExitArmed := 0;
end;

{ Claim (or re-find) this thread's entry (ABI "Claiming a thread-table
  entry": ActiveCtx and RootCtx first, OsThreadId last). }
function FtThreadEntry: PThreadEntry;
var
  I, N: Int64;
  E, Free: PThreadEntry;
  T: UInt64;
begin
  Result := GFtThreadEntry;
  if Result <> nil then Exit;
  if GFtThreadCap = 0 then Exit;
  T := FibreOsThreadId();
  FtLock();
  Free := nil;
  E := nil;
  N := g_thread_table.EntryCount;
  I := 0;
  while I < N do
  begin
    Result := PThreadEntry(g_thread_table.Entries + I * THREAD_ENTRY_SIZE);
    if Result^.OsThreadId = T then
    begin
      E := Result;      { a stale entry of an earlier thread with this id }
      Break;
    end;
    if (Free = nil) and (Result^.OsThreadId = 0) then
      Free := Result;
    I := I + 1;
  end;
  if E = nil then
  begin
    E := Free;
    if (E = nil) and (N < GFtThreadCap) then
    begin
      E := PThreadEntry(g_thread_table.Entries + N * THREAD_ENTRY_SIZE);
      g_thread_table.EntryCount := N + 1;
    end;
  end;
  if E <> nil then
  begin
    E^.ActiveCtx := CtxActive();
    E^.RootCtx := CtxRoot();
    E^.Flags := 0;
    E^.OsThreadId := T;
    FtBumpGen(@g_thread_table);
  end;
  FtUnlock();
  Result := E;
  GFtThreadEntry := E;
  if (E <> nil) and (GFtExitArmed = 0) then
  begin
    GFtExitArmed := 1;
    _BlaiseThreadAtExit(Pointer(@FtThreadExitRelease), nil);
  end;
end;

procedure FibreThreadMarkPoolWorker;
var
  TE: PThreadEntry;
begin
  TE := FtThreadEntry();
  if TE <> nil then
    TE^.Flags := TE^.Flags or TFLAG_POOL_WORKER;
end;

function FiberEntryAddRoot(ACtx: PSlotContext): PFibreEntry;
var
  E, Old: PFibreEntry;
  TE: PThreadEntry;
  R: PSlotContext;
begin
  Result := nil;
  if ACtx = nil then Exit;
  if ACtx^.Entry <> nil then Exit(PFibreEntry(ACtx^.Entry));
  { A context that is not the thread's root (an executor submission's fresh
    context, installed while a scheduler is created inside it) shares the
    thread's root entry.  It must not take over GFtRootEntry: that would remove
    the live root's entry while the root context still points at it, and the
    thread-exit teardown would then remove (and free) the same entry a second
    time, after it had been handed to another fibre. }
  if (ACtx^.Flags and CTX_FLAG_ROOT) = 0 then
  begin
    R := CtxRoot();
    if (R <> nil) and (R <> ACtx) then
      Exit(PFibreEntry(R^.Entry));
  end;
  TE := FtThreadEntry();
  { A root of this thread that was torn down and replaced (detach, then a new
    attach): drop the stale entry first. }
  Old := GFtRootEntry;
  if Old <> nil then
  begin
    GFtRootEntry := nil;
    Old^.Context := nil;
    FiberEntryRemove(Old);
  end;
  FtLock();
  E := FtTakeEntry();
  if E <> nil then
  begin
    FtFillEntry(E, ACtx, FFLAG_ROOT, nil, nil, 0);
    FtPublishEntry(E, FST_RUNNING);
  end;
  FtUnlock();
  GFtRootEntry := E;
  if (TE <> nil) and (E <> nil) then
    TE^.RootCtx := ACtx;
  Result := E;
end;

{ runtime.context call-outs (CtxSetRootHooks).  Attach: the root is already
  the active context. }
procedure FtRootAttached(ACtx: PSlotContext);
begin
  if FiberEntryAddRoot(ACtx) <> nil then
    if GFtThreadEntry <> nil then
      GFtThreadEntry^.ActiveCtx := ACtx;
end;

{ Teardown: the context is still allocated.  The thread-exit handler stays
  armed (a later attach re-claims and the handler is still registered). }
procedure FtRootDetached(ACtx: PSlotContext);
var
  E: PFibreEntry;
begin
  E := PFibreEntry(ACtx^.Entry);
  if E <> nil then
  begin
    if E = GFtRootEntry then
      GFtRootEntry := nil;
    FiberEntryRemove(E);
  end;
  FtThreadRelease();
end;

{ ---------------------------------------------------------------------------
  The switch
  --------------------------------------------------------------------------- }

procedure FibreSwitchBegin(AOut, AIn: PFibreEntry; AOutSPAddr: Pointer;
  AParkState: UInt32);
var
  T: UInt64;
begin
  T := FibreOsThreadId();
  { 1. Mark.  An odd Gen says "in transition": the saved fields are unusable. }
  if AOut <> nil then
    AOut^.Gen := AOut^.Gen + 1;
  if AIn <> nil then
    AIn^.Gen := AIn^.Gen + 1;
  { 2. Outgoing and incoming fields. }
  if AOut <> nil then
  begin
    if AParkState = 0 then
    begin
      if (AOut^.Flags and FFLAG_ROOT) <> 0 then
        AParkState := FST_SWITCHED
      else
        AParkState := FST_READY;
    end;
    AOut^.State := AParkState;
    AOut^.LastOsThread := T;
    AOut^.CurOsThread := 0;
  end;
  if AIn <> nil then
  begin
    AIn^.State := FST_RUNNING;
    AIn^.CurOsThread := T;
    AIn^.LastOsThread := T;
    AIn^.SwitchCount := AIn^.SwitchCount + 1;
  end;
  GFtPrevEntry := AOut;
  GFtPrevSP := AOutSPAddr;
end;

procedure FibreSwitchEnd(AMyCtx: PSlotContext; AMy: PFibreEntry);
var
  TE: PThreadEntry;
  Prev: PFibreEntry;
  SPAddr, SP, PC, FP: Pointer;
begin
  Prev := GFtPrevEntry;
  SPAddr := GFtPrevSP;
  GFtPrevEntry := nil;
  GFtPrevSP := nil;
  { 4. Completion: the thread table first, then the active-context pointer. }
  TE := GFtThreadEntry;
  if TE = nil then
    TE := FtThreadEntry();
  if TE <> nil then
    TE^.ActiveCtx := AMyCtx;
  CtxInstall(AMyCtx);
  if Prev <> nil then
  begin
    SP := PPtrFt(SPAddr)^;
    PC := nil;
    FP := nil;
    FibreSavedFrame(SP, PC, FP);
    Prev^.SavedSP := SP;
    Prev^.SavedPC := PC;
    Prev^.SavedFP := FP;
    if (Prev^.Gen and 1) <> 0 then
      Prev^.Gen := Prev^.Gen + 1;
  end;
  if (AMy <> nil) and ((AMy^.Gen and 1) <> 0) then
    AMy^.Gen := AMy^.Gen + 1;
end;

initialization
  FtInitTables();
  CtxSetRootHooks(Pointer(@FtRootAttached), Pointer(@FtRootDetached));

end.
