{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for the active-context pointer, slot contexts and root contexts
  (runtime.context, with the context switch of async.fibers.context).

  Every test that needs "a thread with no context" runs its body on a fresh
  pthread, because the test runner's own thread may already have attached a
  root.  Live contexts are counted through runtime.context.CtxLiveCount by
  difference, so a context another test left alive does not matter.

  NATIVE BACKEND ONLY (inline-asm fibre switch, pthreads).

  Self-registers via the initialization section. }

unit Context.Tests;

interface

uses
  blaise.testing;

type
  TContextTests = class(TTestCase)
  published
    procedure TestHeaderLayout;
    procedure TestRootAttachedOnFirstUse;
    procedure TestForeignThreadRootFreedAtExit;
    procedure TestDetachFreesOnceAndSecondCallIsHarmless;
    procedure TestReattachAfterDetachGivesNewContext;
    procedure TestTwoFibresSeeDifferentContexts;
    procedure TestFibreContextReinstatedAfterSwitch;
    procedure TestFibreContextFreedWithFibre;
    procedure TestSlotBlockIsCopyOfTlsImage;
    procedure TestAttachStubPreservesRegisters;
  end;

implementation

uses
  SysUtils, runtime.context, runtime.thread, async.fibers.context;

type
  PInt64T = ^Int64;

var
  { Written by thread bodies, read by the test after pthread_join. }
  GCtx1, GCtx2, GCtx3, GRootSeen: Pointer;
  GId1, GId3: Int64;
  GActiveBefore: Pointer;
  GLiveInside, GLiveAfterDetach: Int64;
  GDetach1, GDetach2: Boolean;
  GActiveAfterDetach: Pointer;
  GVersion, GFlags, GSlotSize: Int64;
  GProbe: array[0..127] of Int64;
  GProbeMis: Int64;

  { fibre test state }
  GMainFib, GFibA, GFibB: PFiber;
  GCtxA, GCtxA2, GCtxB, GCtxMainSeen: Pointer;
  GLiveAfterFree: Int64;
  GMainFlags: Int64;

{ Run Proc(nil) on a fresh pthread and wait for it, including its exit
  handlers (the thread-exit hook runs before pthread_join returns). }
procedure RunOnThread(AProc: Pointer);
var
  T: Int64;
begin
  T := 0;
  pthread_create(@T, nil, AProc, nil);
  pthread_join(T, nil);
end;

{ --- thread bodies --------------------------------------------------------- }

procedure BodyFirstUse(Arg: Pointer);
begin
  GActiveBefore := CtxActive();
  GCtx1 := CtxCurrent();
  GCtx2 := CtxCurrent();
  GRootSeen := CtxRoot();
  if GCtx1 <> nil then
  begin
    GVersion := PSlotContext(GCtx1)^.Version;
    GFlags := PSlotContext(GCtx1)^.Flags;
    GSlotSize := PSlotContext(GCtx1)^.SlotSize;
    GId1 := Int64(PSlotContext(GCtx1)^.Id);
  end;
  GLiveInside := CtxLiveCount();
end;

procedure BodyDetach(Arg: Pointer);
begin
  GCtx1 := CtxCurrent();
  GLiveInside := CtxLiveCount();
  GDetach1 := _CtxDetachCurrentThread();
  GLiveAfterDetach := CtxLiveCount();
  GActiveAfterDetach := CtxActive();
  GDetach2 := _CtxDetachCurrentThread();
  GCtx2 := Pointer(Int64(CtxLiveCount()));
end;

procedure BodyReattach(Arg: Pointer);
begin
  GCtx1 := CtxCurrent();
  GId1 := Int64(PSlotContext(GCtx1)^.Id);
  _CtxDetachCurrentThread();
  GCtx3 := CtxCurrent();
  GId3 := Int64(PSlotContext(GCtx3)^.Id);
  { left attached: the exit hook must free this one }
end;

{ --- tests ----------------------------------------------------------------- }

procedure TContextTests.TestHeaderLayout;
begin
  AssertEquals('header size', 64, SizeOf(TSlotContext));
end;

procedure TContextTests.TestRootAttachedOnFirstUse;
begin
  GActiveBefore := Pointer(1);
  GCtx1 := nil;
  GCtx2 := nil;
  RunOnThread(Pointer(@BodyFirstUse));
  AssertTrue('a fresh thread has no context before first use',
    GActiveBefore = nil);
  AssertTrue('first use attaches a root', GCtx1 <> nil);
  AssertTrue('the next call returns the same context', GCtx1 = GCtx2);
  AssertTrue('the root is remembered as the thread''s root', GRootSeen = GCtx1);
  AssertEquals('header version', 1, GVersion);
  AssertEquals('Root flag set, nothing else', 1, GFlags);
  AssertTrue('ids start at 1 and are never zero', GId1 >= 1);
  AssertTrue('slot size is a multiple of 8', (GSlotSize and 7) = 0);
end;

procedure TContextTests.TestForeignThreadRootFreedAtExit;
var
  Before, After: Int64;
begin
  Before := CtxLiveCount();
  RunOnThread(Pointer(@BodyFirstUse));
  After := CtxLiveCount();
  AssertEquals('the root was live while the thread ran', Before + 1,
    GLiveInside);
  AssertEquals('the thread-exit hook freed the root', Before, After);
end;

procedure TContextTests.TestDetachFreesOnceAndSecondCallIsHarmless;
var
  Before, After: Int64;
begin
  Before := CtxLiveCount();
  RunOnThread(Pointer(@BodyDetach));
  After := CtxLiveCount();
  AssertEquals('root live before detach', Before + 1, GLiveInside);
  AssertTrue('first detach releases the root', GDetach1);
  AssertEquals('detach freed it at once', Before, GLiveAfterDetach);
  AssertTrue('detach leaves the active pointer nil',
    GActiveAfterDetach = nil);
  AssertFalse('a second detach is harmless and reports nothing to do',
    GDetach2);
  AssertEquals('a second detach frees nothing more', Before, Int64(GCtx2));
  AssertEquals('the exit hook finds nothing left to free', Before, After);
end;

procedure TContextTests.TestReattachAfterDetachGivesNewContext;
var
  Before, After: Int64;
begin
  Before := CtxLiveCount();
  RunOnThread(Pointer(@BodyReattach));
  After := CtxLiveCount();
  AssertTrue('a re-attached root is a new context, with a new id',
    GId3 > GId1);
  AssertEquals('the exit hook freed the re-attached root', Before, After);
end;

{ --- fibres ---------------------------------------------------------------- }

procedure FibreA(Arg: Pointer);
begin
  GCtxA := CtxActive();
  FiberSwitch(GFibA, GMainFib);
  { resumed: our own context must be the active one again }
  GCtxA2 := CtxActive();
end;

procedure FibreB(Arg: Pointer);
begin
  GCtxB := CtxActive();
  FiberSwitch(GFibB, GMainFib);
end;

procedure FibreBodyOnThread(Arg: Pointer);
begin
  GMainFib := FiberCreateMain();
  GCtxMainSeen := CtxActive();
  GMainFlags := PSlotContext(GCtxMainSeen)^.Flags;
  GFibA := FiberSpawn(@FibreA, nil, 0);
  GFibB := FiberSpawn(@FibreB, nil, 0);
  GLiveInside := CtxLiveCount();
  FiberSwitch(GMainFib, GFibA);
  GCtx1 := CtxActive();          { back on the main context }
  FiberSwitch(GMainFib, GFibB);
  GCtx2 := CtxActive();
  FiberSwitch(GMainFib, GFibA);  { resume A, which then finishes }
  GCtx3 := CtxActive();
  FiberSwitch(GMainFib, GFibB);  { let B finish }
  FiberFree(GFibA);
  FiberFree(GFibB);
  GLiveAfterFree := CtxLiveCount();
  FiberFree(GMainFib);
end;

procedure TContextTests.TestTwoFibresSeeDifferentContexts;
begin
  GCtxA := nil;
  GCtxB := nil;
  RunOnThread(Pointer(@FibreBodyOnThread));
  AssertTrue('fibre A has a context', GCtxA <> nil);
  AssertTrue('fibre B has a context', GCtxB <> nil);
  AssertTrue('two fibres on one thread see different contexts',
    GCtxA <> GCtxB);
  AssertTrue('a fibre does not use the thread''s root context',
    (GCtxA <> GCtxMainSeen) and (GCtxB <> GCtxMainSeen));
  AssertTrue('the main context is the thread''s root',
    (GCtxMainSeen <> nil) and ((GMainFlags and CTX_FLAG_ROOT) <> 0));
end;

procedure TContextTests.TestFibreContextReinstatedAfterSwitch;
begin
  GCtxA := nil;
  GCtxA2 := nil;
  RunOnThread(Pointer(@FibreBodyOnThread));
  AssertTrue('the fibre ran', GCtxA <> nil);
  AssertTrue('the fibre''s context is reinstated after a switch',
    GCtxA2 = GCtxA);
  AssertTrue('the main context is reinstated when control comes back',
    (GCtx1 = GCtxMainSeen) and (GCtx2 = GCtxMainSeen) and
    (GCtx3 = GCtxMainSeen));
end;

procedure TContextTests.TestFibreContextFreedWithFibre;
var
  Before: Int64;
begin
  Before := CtxLiveCount();
  RunOnThread(Pointer(@FibreBodyOnThread));
  { inside: root + A + B alive; after FiberFree of both: only the root }
  AssertEquals('both fibre contexts and the root were live',
    Before + 3, GLiveInside);
  AssertEquals('FiberFree released each fibre''s context', Before + 1,
    GLiveAfterFree);
  AssertEquals('the thread-exit hook released the root', Before,
    CtxLiveCount());
end;

{ --- the slot block is a copy of the TLS image (ELF variant II, x86-64) ----- }

{$IFDEF LINUX}
{$IFNDEF CPUARM64}
threadvar
  { [NativeTLS]: the test reads the variable's linker offset from the thread
    pointer, which only a native threadvar's address gives (a fibre-local one
    addresses through the active context since card A3). }
  [NativeTLS] GTvProbe: Int64 = 424242;

function ThreadPointer: Pointer; assembler; nostackframe;
asm
    movq %fs:0, %rax
    ret
end;
{$ENDIF}
{$ENDIF}

procedure TContextTests.TestSlotBlockIsCopyOfTlsImage;
{$IFDEF LINUX}
{$IFNDEF CPUARM64}
var
  C: PSlotContext;
  Off: Int64;
  Slot: PInt64T;
{$ENDIF}
{$ENDIF}
begin
{$IFDEF LINUX}
{$IFNDEF CPUARM64}
  { The linker's TLS offset of GTvProbe from the thread pointer (negative on
    variant II); SlotPointer + that offset is the variable's address in a
    context's block.  Change this thread's own copy first: a fresh context
    must still hold the declared initial value. }
  GTvProbe := 7;
  Off := Int64(UInt(@GTvProbe)) - Int64(UInt(ThreadPointer()));
  C := CtxCreate();
  AssertTrue('SlotPointer is the aligned end of the block',
    Int64(UInt(C^.SlotPointer)) = Int64(UInt(C^.SlotBlock)) + C^.SlotSize);
  AssertTrue('the block start is 16-aligned',
    (Int64(UInt(C^.SlotBlock)) and 15) = 0);
  AssertTrue('the variable lies inside the block',
    (Off < 0) and (-Off <= C^.SlotSize));
  Slot := PInt64T(Pointer(C^.SlotPointer) + Off);
  AssertEquals('a fresh context starts from the declared initial value',
    424242, Slot^);
  CtxFree(C);
  AssertEquals('this thread''s own copy is untouched', 7, GTvProbe);
{$ELSE}
  AssertTrue('slot layout is checked on the x86-64 ELF targets', True);
{$ENDIF}
{$ELSE}
  AssertTrue('slot layout is checked on the x86-64 ELF targets', True);
{$ENDIF}
end;

{ --- the attach stub preserves registers ------------------------------------ }

{ GProbe: inputs in the low words, outputs from word 64. }
{$IFDEF CPUARM64}
{ Loads x1..x17 from words 1..17 and d0 d1 d7 d16 d31 from words 24..28, calls
  the stub whose address is the third argument, stores x0..x17 to words
  64..81 and the same d registers to words 88..92. }
procedure StubProbe(P: Pointer; Mis: Int64; Fn: Pointer);
  assembler; nostackframe;
asm
    sub sp, sp, #48
    stp x29, x30, [sp]
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x2
    ldr x1, [x19, #8]
    ldr x2, [x19, #16]
    ldr x3, [x19, #24]
    ldr x4, [x19, #32]
    ldr x5, [x19, #40]
    ldr x6, [x19, #48]
    ldr x7, [x19, #56]
    ldr x8, [x19, #64]
    ldr x9, [x19, #72]
    ldr x10, [x19, #80]
    ldr x11, [x19, #88]
    ldr x12, [x19, #96]
    ldr x13, [x19, #104]
    ldr x14, [x19, #112]
    ldr x15, [x19, #120]
    ldr x16, [x19, #128]
    ldr x17, [x19, #136]
    ldr d0, [x19, #192]
    ldr d1, [x19, #200]
    ldr d7, [x19, #208]
    ldr d16, [x19, #216]
    ldr d31, [x19, #224]
    blr x20
    str x0, [x19, #512]
    str x1, [x19, #520]
    str x2, [x19, #528]
    str x3, [x19, #536]
    str x4, [x19, #544]
    str x5, [x19, #552]
    str x6, [x19, #560]
    str x7, [x19, #568]
    str x8, [x19, #576]
    str x9, [x19, #584]
    str x10, [x19, #592]
    str x11, [x19, #600]
    str x12, [x19, #608]
    str x13, [x19, #616]
    str x14, [x19, #624]
    str x15, [x19, #632]
    str x16, [x19, #640]
    str x17, [x19, #648]
    str d0, [x19, #704]
    str d1, [x19, #712]
    str d7, [x19, #720]
    str d16, [x19, #728]
    str d31, [x19, #736]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp]
    add sp, sp, #48
    ret
end;
{$ELSE}
{$IFDEF LINUX}
{ Loads rax rcx rdx rsi rdi r8 r9 r10 from words 0..7 and xmm0 xmm1 xmm15 from
  words 16..21, calls the stub (with the stack deliberately misaligned when Mis
  is non-zero), stores the same registers to words 64..71, r11 to word 72 and
  the xmm registers to words 80..85. }
procedure StubProbe(P: Pointer; Mis: Int64); assembler; nostackframe;
asm
    pushq %rbp
    movq  %rsp, %rbp
    pushq %rbx
    pushq %r12
    movq  %rdi, %rbx
    movq  %rsi, %r12
    movdqu 128(%rbx), %xmm0
    movdqu 144(%rbx), %xmm1
    movdqu 160(%rbx), %xmm15
    movq  8(%rbx), %rcx
    movq  16(%rbx), %rdx
    movq  24(%rbx), %rsi
    movq  40(%rbx), %r8
    movq  48(%rbx), %r9
    movq  56(%rbx), %r10
    movq  32(%rbx), %rdi
    movq  0(%rbx), %rax
    testq %r12, %r12
    jz    .Lctxp_a
    subq  $8, %rsp
.Lctxp_a:
    call  _CtxAttachRoot
    testq %r12, %r12
    jz    .Lctxp_b
    addq  $8, %rsp
.Lctxp_b:
    movq  %rax, 512(%rbx)
    movq  %rcx, 520(%rbx)
    movq  %rdx, 528(%rbx)
    movq  %rsi, 536(%rbx)
    movq  %rdi, 544(%rbx)
    movq  %r8, 552(%rbx)
    movq  %r9, 560(%rbx)
    movq  %r10, 568(%rbx)
    movq  %r11, 576(%rbx)
    movdqu %xmm0, 640(%rbx)
    movdqu %xmm1, 656(%rbx)
    movdqu %xmm15, 672(%rbx)
    popq  %r12
    popq  %rbx
    popq  %rbp
    ret
end;
{$ENDIF}
{$ENDIF}

{$IFDEF CPUARM64}
procedure BodyStub(Arg: Pointer);
var
  I: Int64;
begin
  for I := 0 to 127 do
    GProbe[I] := $1000 + I * $111;
  GActiveBefore := CtxActive();
  StubProbe(@GProbe[0], GProbeMis, Pointer(@_CtxAttachRoot));
  GCtx1 := CtxActive();
end;
{$ELSE}
{$IFDEF LINUX}
procedure BodyStub(Arg: Pointer);
var
  I: Int64;
begin
  for I := 0 to 127 do
    GProbe[I] := $1000 + I * $111;
  GProbe[0] := $0DEADBEEF1;
  GActiveBefore := CtxActive();
  StubProbe(@GProbe[0], GProbeMis);
  GCtx1 := CtxActive();
end;
{$ENDIF}
{$ENDIF}

procedure TContextTests.TestAttachStubPreservesRegisters;
{$IFDEF CPUARM64}
var
  I: Int64;
begin
  GProbeMis := 0;
  GCtx1 := nil;
  RunOnThread(Pointer(@BodyStub));
  AssertTrue('thread had no context before the stub', GActiveBefore = nil);
  AssertTrue('the stub attached a root', GCtx1 <> nil);
  AssertTrue('x0 returns the context', Pointer(GProbe[64]) = GCtx1);
  for I := 1 to 17 do
    AssertEquals('x' + IntToStr(I) + ' preserved', GProbe[I], GProbe[64 + I]);
  for I := 24 to 28 do
    AssertEquals('d register word ' + IntToStr(I) + ' preserved', GProbe[I],
      GProbe[I + 64]);
end;
{$ELSE}
{$IFDEF LINUX}
var
  I: Int64;
  Pass: Int64;
begin
  for Pass := 0 to 1 do
  begin
    GProbeMis := Pass;
    GCtx1 := nil;
    RunOnThread(Pointer(@BodyStub));
    AssertTrue('thread had no context before the stub', GActiveBefore = nil);
    AssertTrue('the stub attached a root', GCtx1 <> nil);
    AssertTrue('the context comes back in r11', Pointer(GProbe[72]) = GCtx1);
    AssertEquals('rax preserved', GProbe[0], GProbe[64]);
    for I := 1 to 7 do
      AssertEquals('general register ' + IntToStr(I) + ' preserved',
        GProbe[I], GProbe[64 + I]);
    for I := 0 to 1 do
    begin
      AssertEquals('xmm0 preserved', GProbe[16 + I], GProbe[80 + I]);
      AssertEquals('xmm1 preserved', GProbe[18 + I], GProbe[82 + I]);
      AssertEquals('xmm15 preserved', GProbe[20 + I], GProbe[84 + I]);
    end;
  end;
end;
{$ELSE}
begin
  AssertTrue('the stub probe runs on Linux x86-64 and arm64', True);
end;
{$ENDIF}
{$ENDIF}

initialization
  RegisterTest(TContextTests);

end.
