{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit runtime.context;

{ The active-context pointer, the slot context and its slot block, and the
  root contexts of OS threads (docs/runtime-abi.adoc: "The active context
  pointer", "The slot context and the slot block", "Root contexts").

  WHAT A CONTEXT IS.  A slot context is a 64-byte header (TSlotContext)
  followed, in the SAME allocation, by the slot block: a copy of the program's
  TLS image (the linker's .tdata then .tbss region).  Because the slot block
  has the linker's own TLS layout, the offset the linker resolves for a
  threadvar is also its offset in the block; the slot block is not laid out by
  this unit.  Creation copies the initial image into the block and zeroes the
  rest, so every context starts from each threadvar's declared initial value or
  zero.  Contexts are never recycled.

  SLOTPOINTER.  The header's first field is the base the generated access
  sequence adds to.  ELF (Linux, FreeBSD) is TLS variant II: the linker's
  offsets are zero or negative from the thread pointer, so SlotPointer is the
  aligned END of the block (SlotBlock + SlotSize).  PE (Windows) uses offsets
  from the start of the TLS region, so SlotPointer is SlotBlock.  Mach-O
  (macOS) reads no offset (dyld repacks the TLV descriptors): the generated
  code adds the run-time address of the variable's storage label, so
  SlotPointer is SlotBlock minus the template's start address.  SlotSize is the template size rounded up to its alignment; the
  block start is aligned to at least max(template alignment, 16), by
  over-allocating and rounding, not by trusting the allocator.  The template's
  address, initialised size, total size and alignment come from the platform
  layout seam routine _TlsTemplate (rtl.platform.layout.<os>).

  THE ACTIVE CONTEXT POINTER.  g_active_ctx is native TLS: the context of the
  fibre (or root) executing on this OS thread, nil until the thread first needs
  one.  Its writers are the fibre switch (async.fibers.context.FiberSwitch and
  FiberTrampoline), the root attach routine, the root teardown and
  _CtxDetachCurrentThread; nothing else.  It lives here and not in async.fibers
  because roots and application threadvars exist in programs that never use
  fibres.  Everything this unit keeps per OS thread is [NativeTLS]: it runs
  with no valid context, so it must never need one.

  ROOT CONTEXTS.  A thread that runs Blaise code outside any scheduled fibre
  has a root context: attached lazily by the first call of CtxCurrent or of
  the attach stub _CtxAttachRoot (which the generated access sequence calls on
  its cold path, from A3 on), or at the fixed points where the runtime starts a
  thread that runs fibres (async.fibers.context.FiberCreateMain).  A foreign
  thread that never enters Blaise code costs nothing: no code of this unit runs
  on it.  The thread's root is remembered in g_root_ctx, which is how a thread
  finds its root while a fibre's context is active.

  EXIT HOOKS.  When a root is attached, a thread-exit handler is registered
  once per thread through _BlaiseThreadAtExit, the runtime's existing
  per-thread exit mechanism (glibc __cxa_thread_atexit_impl, the static
  builds' own list, _tlv_atexit on macOS, the Windows list).  It is registered
  AFTER the context is allocated: the allocation arms runtime.mem's own exit
  hook first, and handlers run newest first, so the root is torn down before
  runtime.mem's sweep of the thread's arenas.  It is not a pthread key
  destructor (runtime.mem explains why that ordering is unusable on macOS).
  On Windows the list only runs for threads Blaise created, so attach also
  stores the root in a Fiber Local Storage slot whose destructor is the hook
  for a foreign thread; the teardown clears the slot first, so the callback
  fires only when nothing else tore the root down.  The Windows Server 2022
  guest run exercised that FLS path (docs/native-target-architecture.adoc,
  fibre-local threadvars on x86-64 PE); the statically linked case was not
  separated from the dynamic one in that run.

  TEARDOWN.  Closing is set first, then (only if ManagedArmed) the managed
  threadvar finalisers run with the context active, then the context is freed,
  then g_active_ctx and g_root_ctx are cleared.  It happens at most once per
  context: by the exit hook, or earlier by _CtxDetachCurrentThread, which is
  the RTL entry of DetachCurrentThread (the public wrapper is not here).  A
  second call finds no root and does nothing.  Detach refuses (returns False)
  while a fibre's own context is active on the thread.  ManagedArmed is set by
  CtxArmHook, which runtime.mem's _ThreadVarArm calls for a fibre-local node.

  THE FIBRE TABLE.  This unit does not publish the fibre table or the
  per-thread table of the ABI and does not depend on the unit that does
  (runtime.fibretable, linked only by programs that use fibres).  It offers
  two call-outs instead, set by CtxSetRootHooks: the attach hook runs after a
  root context is attached (the context is already active) and the detach hook
  runs at root teardown, after the finalisers and BEFORE the context is freed.
  Both are nil, and cost one test, in a program that never links the table's
  unit; that unit installs them from its initialization section.  The
  context's Entry field is the table's business, not this unit's.
  NOT HERE.  The Foreign flag is never set: nothing here can tell a thread Blaise created
  from one it did not.  The main thread's root is torn down by the thread-exit
  list on a libc build; a static build ends the main thread with exit_group and
  never runs its list, so the program's _main reaches it through
  _ThreadVarsRelease, which calls CtxDetachHook last (same place the ABI puts
  the release; no backend change).

  LINKING.  This unit has no dependents among the always-linked RTL units: it
  reaches runtime.mem, runtime.exc, runtime.atomic and the layout seam by
  bare symbol name, as the RTL units do among themselves, and nothing in the
  allocator, the exception machinery or the start code refers back to it.  It
  is linked into a program that `uses` it. }

interface

type
  { The slot context header, version 1 (ABI "Context header, version 1").
    Offsets: SlotPointer 0, SlotBlock 8, SlotSize 16, Version 24, Flags 28,
    Id 32, Entry 40, Reserved 48 and 56; 64 bytes.  Not TFiberContext, which
    is the saved stack pointer plus exception snapshot of the fibre switch. }
  PSlotContext = ^TSlotContext;
  TSlotContext = record
    SlotPointer: Pointer;
    SlotBlock: Pointer;
    SlotSize: Int64;
    Version: UInt32;
    Flags: UInt32;
    Id: UInt64;
    Entry: Pointer;
    Reserved0: Pointer;
    Reserved1: Pointer;
  end;

const
  CTX_HEADER_SIZE   = 64;
  CTX_VERSION       = 1;
  { TSlotContext.Flags }
  CTX_FLAG_ROOT          = 1;
  CTX_FLAG_MANAGED_ARMED = 2;
  CTX_FLAG_CLOSING       = 4;
  CTX_FLAG_FOREIGN       = 8;

{ [NativeTLS]: g_active_ctx is the context executing on this OS thread (nil =
  none yet); g_root_ctx is this thread's root, or nil; g_root_hook_armed is 1
  while this thread has an exit handler registered for the root.  All three
  are per OS thread by definition and are read where no context exists. }
threadvar
  [NativeTLS] g_active_ctx: PSlotContext;
  [NativeTLS] g_root_ctx: PSlotContext;
  [NativeTLS] g_root_hook_armed: Int;

{ Create a non-root context (a fibre's) from the program's TLS image.  Does not
  make it active.  Ends the process with a runtime error if it cannot allocate. }
function CtxCreate: PSlotContext;

{ Run the context's finalisers if ManagedArmed, then free it.  A root context
  is not freed here (its owner is the thread); passing one is a no-op. }
procedure CtxFree(ACtx: PSlotContext);

{ The context active on this thread, attaching a root first if there is none. }
function CtxCurrent: PSlotContext;

{ The context active on this thread, or nil; never attaches. }
function CtxActive: PSlotContext;

{ Make ACtx (or nil) the active context of this thread.  The fibre switch calls
  this, and CtxActive, instead of naming g_active_ctx: a reference to a TLS
  symbol defined in another object file is not typed as TLS by the object
  writer, which GNU ld rejects (--linker external), exactly why runtime.exc
  hands the exception pair out through _ExcGetTop and _ExcSetTop. }
procedure CtxInstall(ACtx: PSlotContext);

{ The calling thread's root context, or nil; never attaches. }
function CtxRoot: PSlotContext;

{ Call-outs for the fibre table (see THE FIBRE TABLE above).  Each hook is a
  procedure taking the root context.  Install with nil to remove. }
procedure CtxSetRootHooks(AAttach, ADetach: Pointer);

{ The attach routine behind the stub: attach (or return) this thread's root and
  make it active. }
function _CtxAttachRootImpl: PSlotContext;

{ The attach stub the generated access sequence calls when g_active_ctx is nil.
  Returns the context in the scratch register (%r11 on x86-64, x0 on arm64) and
  preserves every other general and vector register; the flags are not
  preserved.  Realigns the stack itself. }
procedure _CtxAttachRoot;

{ RTL entry of DetachCurrentThread: finalise and free the calling thread's root
  context now and leave g_active_ctx nil.  True if a context was released;
  False if the thread had none (a second call), or a fibre's context is
  active. }
function _CtxDetachCurrentThread: Boolean;

{ Finalise ACtx's managed fibre-local slots: for each teardown record of a
  fibre-local threadvar, release the slot's value and nil it, with ACtx the
  ACTIVE context (finalisers may allocate or touch other fibre-local
  variables).  Sets Closing first.  Runs only if ManagedArmed, and at most once
  per context: a second call finds Closing set and does nothing.  The previous
  active context is put back.  A fibre's root frame calls this on every exit;
  root teardown calls it too, and CtxFree finds it already done. }
procedure _ContextFinalise(ACtx: PSlotContext);

{ Test hook: contexts created and not yet freed, process-wide. }
function CtxLiveCount: Int;

{ Id of the last context created (they start at 1 and are never reused). }
function CtxLastId: Int;

implementation

procedure _TlsTemplate(out AImage: Pointer; out AFileSz, AMemSz, AAlign: Int64);
  external name '_TlsTemplate';
function _BlaiseGetMem(Size: Int64): Pointer; external name '_BlaiseGetMem';
procedure _BlaiseFreeMem(Ptr: Pointer); external name '_BlaiseFreeMem';
function _BlaiseThreadAtExit(Fn, Arg: Pointer): Int32;
  external name '_BlaiseThreadAtExit';
procedure _ThreadVarsReleaseFibreLocal;
  external name '_ThreadVarsReleaseFibreLocal';
procedure _ThreadVarSetHooks(AArm, ADetach: Pointer);
  external name '_ThreadVarSetHooks';
procedure _RuntimeError(ACode: Int32; const AMsg: string);
  external name '_RuntimeError';
function _AtomicAddInt64(Ptr: Pointer; Delta: Int64): Int64;
  external name '_AtomicAddInt64';
function _AtomicXchgPtr(Ptr: Pointer; NewVal: Pointer): Pointer;
  external name '_AtomicXchgPtr';
function _AtomicCASPtr(Ptr: Pointer; Expected, NewVal: Pointer): Boolean;
  external name '_AtomicCASPtr';

{$IFDEF WINDOWS}
function FlsAlloc(ACallback: Pointer): UInt32;
  external 'kernel32' name 'FlsAlloc';
function FlsSetValue(AIndex: UInt32; AData: Pointer): Int32;
  external 'kernel32' name 'FlsSetValue';
{$ENDIF}

const
  CTX_RUNTIME_ERROR_NOMEM = 203;   { FPC's heap overflow error }

type
  PByteCtx = ^UInt8;
  PInt64Ctx = ^Int64;

var
  GNextId: Int64;        { last context id handed out; atomic }
  GLive: Int64;          { contexts created minus freed; atomic }

  { The program's TLS template, read once through _TlsTemplate.  GTemplState
    is 0 before the first read and 1 after; the exchange that sets it is the
    barrier that publishes the four fields (a racing duplicate read stores the
    same values). }
  GTemplState: Int64;
  GTemplImage: Pointer;
  GTemplFileSz: Int64;
  GTemplMemSz: Int64;
  GTemplAlign: Int64;

{$IFDEF WINDOWS}
  GFlsIndex: Int64;      { FLS slot index + 1; 0 = not allocated yet }
{$ENDIF}

procedure TemplateLoad;
var
  Img: Pointer;
  FileSz, MemSz, Align: Int64;
begin
  if _AtomicAddInt64(@GTemplState, 0) <> 0 then Exit;
  Img := nil;
  FileSz := 0;
  MemSz := 0;
  Align := 1;
  _TlsTemplate(Img, FileSz, MemSz, Align);
  if Align < 1 then Align := 1;
  if FileSz > MemSz then FileSz := MemSz;
  GTemplImage := Img;
  GTemplFileSz := FileSz;
  GTemplMemSz := MemSz;
  GTemplAlign := Align;
  _AtomicXchgPtr(@GTemplState, Pointer(1));
end;

function AlignUpCtx(X, A: Int64): Int64;
begin
  Result := (X + A - 1) and (not (A - 1));
end;

procedure CtxArmHook; forward;
procedure CtxDetachHook; forward;

type
  TCtxRootHook = procedure(ACtx: PSlotContext);

var
  GRootAttachHook: Pointer;   { runtime.fibretable: publish a new root }
  GRootDetachHook: Pointer;   { runtime.fibretable: unpublish a root }

procedure CtxSetRootHooks(AAttach, ADetach: Pointer);
begin
  GRootAttachHook := AAttach;
  GRootDetachHook := ADetach;
end;

function CtxAlloc(AFlags: UInt32): PSlotContext;
var
  SlotSize, A, Total, I: Int64;
  Base, Blk: Pointer;
  C: PSlotContext;
  B: PByteCtx;
  Src: PByteCtx;
begin
  TemplateLoad();
  { runtime.mem reaches this unit only through these two hooks (it is linked
    into programs that never use contexts); installing them when a context
    first exists is enough, since nothing fibre-local can be armed or torn
    down before one does.  Idempotent. }
  _ThreadVarSetHooks(Pointer(@CtxArmHook), Pointer(@CtxDetachHook));
  SlotSize := AlignUpCtx(GTemplMemSz, GTemplAlign);
  A := GTemplAlign;
  if A < 16 then A := 16;
  Total := CTX_HEADER_SIZE + A + SlotSize;
  Base := _BlaiseGetMem(Total);
  if Base = nil then
    _RuntimeError(CTX_RUNTIME_ERROR_NOMEM, 'out of memory (slot context)');
  { The header first, field by field, so no garbage is ever visible. }
  C := PSlotContext(Base);
  C^.SlotPointer := nil;
  C^.SlotBlock := nil;
  C^.SlotSize := 0;
  C^.Version := CTX_VERSION;
  C^.Flags := AFlags;
  C^.Id := 0;
  C^.Entry := nil;
  C^.Reserved0 := nil;
  C^.Reserved1 := nil;
  { The block: aligned start, initial image, zero fill. }
  Blk := Pointer(AlignUpCtx(Int64(UInt(Base)) + CTX_HEADER_SIZE, A));
  I := 0;
  Src := PByteCtx(GTemplImage);
  while I < GTemplFileSz do
  begin
    B := PByteCtx(Blk + I);
    B^ := PByteCtx(Src + I)^;
    I := I + 1;
  end;
  while I < SlotSize do
  begin
    B := PByteCtx(Blk + I);
    B^ := 0;
    I := I + 1;
  end;
  C^.SlotBlock := Blk;
  C^.SlotSize := SlotSize;
{$IFDEF WINDOWS}
  C^.SlotPointer := Blk;
{$ELSE}
{$IFDEF DARWIN}
  { Mach-O: the block start minus the run-time address of the template start,
    so SlotPointer + (the run-time address of a variable's storage label
    _ts_V) is the variable's slot.  dyld repacks TLV descriptors, so their
    offset word cannot be read. }
  C^.SlotPointer := Pointer(Int64(UInt(Blk)) - Int64(UInt(GTemplImage)));
{$ELSE}
  { ELF, TLS variant II: the aligned END of the block. }
  C^.SlotPointer := Pointer(Blk + SlotSize);
{$ENDIF}
{$ENDIF}
  C^.Id := UInt64(_AtomicAddInt64(@GNextId, 1) + 1);
  _AtomicAddInt64(@GLive, 1);
  Result := C;
end;

procedure CtxRelease(C: PSlotContext);
begin
  _AtomicAddInt64(@GLive, -1);
  _BlaiseFreeMem(C);
end;

procedure _ContextFinalise(ACtx: PSlotContext);
var
  Prev: PSlotContext;
begin
  if ACtx = nil then Exit;
  if (ACtx^.Flags and CTX_FLAG_CLOSING) <> 0 then Exit;
  ACtx^.Flags := ACtx^.Flags or CTX_FLAG_CLOSING;
  if (ACtx^.Flags and CTX_FLAG_MANAGED_ARMED) <> 0 then
  begin
    Prev := g_active_ctx;
    g_active_ctx := ACtx;
    _ThreadVarsReleaseFibreLocal();
    g_active_ctx := Prev;
  end;
end;

{ The arm hook runtime.mem calls from _ThreadVarArm for a fibre-local node:
  the active context (attaching a root first if none) now may hold a managed
  value.  The detach hook is _CtxDetachCurrentThread without a result. }
procedure CtxArmHook;
var
  C: PSlotContext;
begin
  C := CtxCurrent();
  C^.Flags := C^.Flags or CTX_FLAG_MANAGED_ARMED;
end;

procedure CtxDetachHook;
begin
  _CtxDetachCurrentThread();
end;

function CtxCreate: PSlotContext;
begin
  Result := CtxAlloc(0);
end;

procedure CtxFree(ACtx: PSlotContext);
begin
  if ACtx = nil then Exit;
  if (ACtx^.Flags and CTX_FLAG_ROOT) <> 0 then Exit;
  _ContextFinalise(ACtx);
  CtxRelease(ACtx);
end;

function CtxActive: PSlotContext;
begin
  Result := g_active_ctx;
end;

procedure CtxInstall(ACtx: PSlotContext);
begin
  g_active_ctx := ACtx;
end;

function CtxRoot: PSlotContext;
begin
  Result := g_root_ctx;
end;

function CtxLiveCount: Int;
begin
  Result := Int(_AtomicAddInt64(@GLive, 0));
end;

function CtxLastId: Int;
begin
  Result := Int(_AtomicAddInt64(@GNextId, 0));
end;

{ Root teardown, shared by the exit hook, the FLS callback and detach.  The
  context's own thread runs it, so its threadvars are readable. }
procedure RootTeardown(C: PSlotContext);
var
  H: TCtxRootHook;
begin
  g_active_ctx := C;
  _ContextFinalise(C);
  { Unpublish before the context is freed (the entry points at it). }
  if GRootDetachHook <> nil then
  begin
    H := TCtxRootHook(GRootDetachHook);
    H(C);
  end;
  g_root_ctx := nil;
  CtxRelease(C);
  g_active_ctx := nil;
end;

{$IFDEF WINDOWS}
procedure FlsClear;
begin
  if GFlsIndex <> 0 then
    FlsSetValue(UInt32(GFlsIndex - 1), nil);
end;

{ FLS destructor: runs at thread exit for a root nothing else tore down (a
  foreign thread).  The slot is cleared before every other teardown, so a root
  the exit list already released never reaches here. }
procedure RootFlsCallback(AData: Pointer); cdecl;
begin
  if AData <> nil then
    RootTeardown(PSlotContext(AData));
end;

procedure FlsArm(C: PSlotContext);
var
  Idx: UInt32;
begin
  if GFlsIndex = 0 then
  begin
    Idx := FlsAlloc(Pointer(@RootFlsCallback));
    if Idx = $FFFFFFFF then Exit;
    if not _AtomicCASPtr(@GFlsIndex, nil, Pointer(Int64(Idx) + 1)) then
      { another thread allocated first; its slot is used, this one is leaked
        (FlsFree is not worth a second import for a startup race). }
      ;
  end;
  FlsSetValue(UInt32(GFlsIndex - 1), C);
end;
{$ENDIF}

{ The exit handler: tear down this thread's root, if it still has one. }
procedure RootExitHook(Arg: Pointer);
var
  C: PSlotContext;
begin
  g_root_hook_armed := 0;
  C := g_root_ctx;
  if C = nil then Exit;
{$IFDEF WINDOWS}
  FlsClear();
{$ENDIF}
  RootTeardown(C);
end;

function _CtxAttachRootImpl: PSlotContext;
var
  C: PSlotContext;
  H: TCtxRootHook;
  Fresh: Boolean;
begin
  C := g_active_ctx;
  if C <> nil then Exit(C);
  C := g_root_ctx;
  Fresh := C = nil;
  if Fresh then
  begin
    C := CtxAlloc(CTX_FLAG_ROOT);
    g_root_ctx := C;
    { After the allocation: it arms runtime.mem's exit hook first, so this
      handler is the newer one and runs first. }
    if g_root_hook_armed = 0 then
    begin
      g_root_hook_armed := 1;
      _BlaiseThreadAtExit(Pointer(@RootExitHook), nil);
    end;
{$IFDEF WINDOWS}
    FlsArm(C);
{$ENDIF}
  end;
  g_active_ctx := C;
  if Fresh and (GRootAttachHook <> nil) then
  begin
    H := TCtxRootHook(GRootAttachHook);
    H(C);
  end;
  Result := C;
end;

function CtxCurrent: PSlotContext;
begin
  Result := g_active_ctx;
  if Result = nil then
    Result := _CtxAttachRootImpl();
end;

function _CtxDetachCurrentThread: Boolean;
var
  C: PSlotContext;
begin
  C := g_root_ctx;
  if C = nil then Exit(False);
  if (g_active_ctx <> nil) and (g_active_ctx <> C) then Exit(False);
{$IFDEF WINDOWS}
  FlsClear();
{$ENDIF}
  RootTeardown(C);
  Result := True;
end;

{ The attach stub.  Called from the middle of arbitrary instruction streams, so
  it saves every register the Pascal routine it calls may clobber, realigns the
  stack, and returns the context in the scratch register only. }
{$IFDEF CPUARM64}
{ x0 returns the context; x1-x17, x30 and d0-d7, d16-d31 are saved in a
  352-byte block (x18 is the platform register and is never touched; d8-d15 are
  callee-saved).  Blaise code uses scalar floating point only, so the low
  halves are all there is to save.  The callee's symbol is spelled with the
  Mach-O underscore on macOS, as the backend spells every call. }
{$IFDEF DARWIN}
procedure _CtxAttachRoot; assembler; nostackframe;
asm
    sub sp, sp, #352
    stp x29, x30, [sp]
    mov x29, sp
    stp x1, x2, [sp, #16]
    stp x3, x4, [sp, #32]
    stp x5, x6, [sp, #48]
    stp x7, x8, [sp, #64]
    stp x9, x10, [sp, #80]
    stp x11, x12, [sp, #96]
    stp x13, x14, [sp, #112]
    stp x15, x16, [sp, #128]
    str x17, [sp, #144]
    stp d0, d1, [sp, #160]
    stp d2, d3, [sp, #176]
    stp d4, d5, [sp, #192]
    stp d6, d7, [sp, #208]
    stp d16, d17, [sp, #224]
    stp d18, d19, [sp, #240]
    stp d20, d21, [sp, #256]
    stp d22, d23, [sp, #272]
    stp d24, d25, [sp, #288]
    stp d26, d27, [sp, #304]
    stp d28, d29, [sp, #320]
    stp d30, d31, [sp, #336]
    bl __CtxAttachRootImpl
    ldp x1, x2, [sp, #16]
    ldp x3, x4, [sp, #32]
    ldp x5, x6, [sp, #48]
    ldp x7, x8, [sp, #64]
    ldp x9, x10, [sp, #80]
    ldp x11, x12, [sp, #96]
    ldp x13, x14, [sp, #112]
    ldp x15, x16, [sp, #128]
    ldr x17, [sp, #144]
    ldp d0, d1, [sp, #160]
    ldp d2, d3, [sp, #176]
    ldp d4, d5, [sp, #192]
    ldp d6, d7, [sp, #208]
    ldp d16, d17, [sp, #224]
    ldp d18, d19, [sp, #240]
    ldp d20, d21, [sp, #256]
    ldp d22, d23, [sp, #272]
    ldp d24, d25, [sp, #288]
    ldp d26, d27, [sp, #304]
    ldp d28, d29, [sp, #320]
    ldp d30, d31, [sp, #336]
    ldp x29, x30, [sp]
    add sp, sp, #352
    ret
end;
{$ELSE}
procedure _CtxAttachRoot; assembler; nostackframe;
asm
    sub sp, sp, #352
    stp x29, x30, [sp]
    mov x29, sp
    stp x1, x2, [sp, #16]
    stp x3, x4, [sp, #32]
    stp x5, x6, [sp, #48]
    stp x7, x8, [sp, #64]
    stp x9, x10, [sp, #80]
    stp x11, x12, [sp, #96]
    stp x13, x14, [sp, #112]
    stp x15, x16, [sp, #128]
    str x17, [sp, #144]
    stp d0, d1, [sp, #160]
    stp d2, d3, [sp, #176]
    stp d4, d5, [sp, #192]
    stp d6, d7, [sp, #208]
    stp d16, d17, [sp, #224]
    stp d18, d19, [sp, #240]
    stp d20, d21, [sp, #256]
    stp d22, d23, [sp, #272]
    stp d24, d25, [sp, #288]
    stp d26, d27, [sp, #304]
    stp d28, d29, [sp, #320]
    stp d30, d31, [sp, #336]
    bl _CtxAttachRootImpl
    ldp x1, x2, [sp, #16]
    ldp x3, x4, [sp, #32]
    ldp x5, x6, [sp, #48]
    ldp x7, x8, [sp, #64]
    ldp x9, x10, [sp, #80]
    ldp x11, x12, [sp, #96]
    ldp x13, x14, [sp, #112]
    ldp x15, x16, [sp, #128]
    ldr x17, [sp, #144]
    ldp d0, d1, [sp, #160]
    ldp d2, d3, [sp, #176]
    ldp d4, d5, [sp, #192]
    ldp d6, d7, [sp, #208]
    ldp d16, d17, [sp, #224]
    ldp d18, d19, [sp, #240]
    ldp d20, d21, [sp, #256]
    ldp d22, d23, [sp, #272]
    ldp d24, d25, [sp, #288]
    ldp d26, d27, [sp, #304]
    ldp d28, d29, [sp, #320]
    ldp d30, d31, [sp, #336]
    ldp x29, x30, [sp]
    add sp, sp, #352
    ret
end;
{$ENDIF}
{$ELSE}
{ x86-64: the context comes back in %r11.  Saved: %rax %rcx %rdx %rsi %rdi
  %r8-%r10 and %xmm0-%xmm15 (full width); the rest is callee-saved.  %rbp
  frames the stub so the frame-pointer walk stays valid and the pops can find
  their place after the realignment. }
procedure _CtxAttachRoot; assembler; nostackframe;
asm
    pushq %rbp
    movq  %rsp, %rbp
    pushq %rax
    pushq %rcx
    pushq %rdx
    pushq %rsi
    pushq %rdi
    pushq %r8
    pushq %r9
    pushq %r10
    subq  $272, %rsp
    andq  $0xfffffffffffffff0, %rsp
    movdqu %xmm0, (%rsp)
    movdqu %xmm1, 16(%rsp)
    movdqu %xmm2, 32(%rsp)
    movdqu %xmm3, 48(%rsp)
    movdqu %xmm4, 64(%rsp)
    movdqu %xmm5, 80(%rsp)
    movdqu %xmm6, 96(%rsp)
    movdqu %xmm7, 112(%rsp)
    movdqu %xmm8, 128(%rsp)
    movdqu %xmm9, 144(%rsp)
    movdqu %xmm10, 160(%rsp)
    movdqu %xmm11, 176(%rsp)
    movdqu %xmm12, 192(%rsp)
    movdqu %xmm13, 208(%rsp)
    movdqu %xmm14, 224(%rsp)
    movdqu %xmm15, 240(%rsp)
    call _CtxAttachRootImpl
    movq  %rax, %r11
    movdqu (%rsp), %xmm0
    movdqu 16(%rsp), %xmm1
    movdqu 32(%rsp), %xmm2
    movdqu 48(%rsp), %xmm3
    movdqu 64(%rsp), %xmm4
    movdqu 80(%rsp), %xmm5
    movdqu 96(%rsp), %xmm6
    movdqu 112(%rsp), %xmm7
    movdqu 128(%rsp), %xmm8
    movdqu 144(%rsp), %xmm9
    movdqu 160(%rsp), %xmm10
    movdqu 176(%rsp), %xmm11
    movdqu 192(%rsp), %xmm12
    movdqu 208(%rsp), %xmm13
    movdqu 224(%rsp), %xmm14
    movdqu 240(%rsp), %xmm15
    leaq  -64(%rbp), %rsp
    popq  %r10
    popq  %r9
    popq  %r8
    popq  %rdi
    popq  %rsi
    popq  %rdx
    popq  %rcx
    popq  %rax
    popq  %rbp
    ret
end;
{$ENDIF}

{ Install the runtime.mem hooks as soon as the unit is linked in: a routine's
  _ThreadVarArm runs on entry, before any access has attached a root or created
  a context, so installing only at the first context would miss that arm. }
initialization
  _ThreadVarSetHooks(Pointer(@CtxArmHook), Pointer(@CtxDetachHook));

end.
