{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit cp.test.fibrelocal;

{ Assembly tests for the code generated for a fibre-local threadvar
  (docs/runtime-abi.adoc, "Addressing a fibre-local threadvar").

  OWNER: card A3 (x86-64), A4 (arm64) and A5 (Windows).  The x86-64 tests are
  here; each later card adds its own target's tests to this file.

  Windows x86-64 (A5): the same decision, with the PE sequence.  The two loads
  that reach the image's TLS block (%gs:88, then the block pointer) also read
  g_active_ctx, which is [NativeTLS]; the context's SlotPointer -- the block
  start on PE -- plus the variable's positive TPOFF32 offset is the slot.
  These are assembly assertions only: UNVERIFIED ON WINDOWS, nothing here
  runs the generated code.

  x86-64 (ELF): a threadvar that is not [NativeTLS] is reached through the
  active context.  The sequence loads %fs:g_active_ctx@tpoff into %r11, calls
  the attach stub _CtxAttachRoot when it is nil, loads the context's
  SlotPointer, and adds the variable's own TPOFF offset to it.  A [NativeTLS]
  threadvar keeps the thread-pointer form (%fs:Var@tpoff). }

interface

uses
  blaise.testing, cp.test.targets, cp.test.harness;

type
  TFibreLocalTests = class(TTestCase)
  published
    procedure TestX86_Read_UsesActiveContext;
    procedure TestX86_Write_UsesActiveContext;
    procedure TestX86_AddressOf_UsesActiveContext;
    procedure TestX86_FibreLocal_NeverTouchesThreadPointerDirectly;
    procedure TestX86_Sequence_NilChecksAndCallsAttachStub;
    procedure TestX86_NativeTLS_KeepsThreadPointerSequence;
    procedure TestX86_NativeTLS_AddressOf_KeepsThreadPointerSequence;
    procedure TestX86_Mixed_EachKeepsItsOwnSequence;
    procedure TestX86_StorageIsAnOrdinaryTlsSymbol;
    procedure TestX86_InitialisedThreadVar_StaysInTdata;
    procedure TestX86_ManagedFinaliser_AddressesTheSlotThroughTheContext;
    procedure TestX86_ManagedFinaliser_NativeKeepsThreadPointer;
    procedure TestX86_ManagedRecordIsUnchanged;
    procedure TestX86_ManagedRoutine_AttachesContextBeforeArming;
    procedure TestX86_ManagedNode_RegisteredCarriesFibreLocalBit;
    procedure TestX86_UsedUnit_FibreLocalAndNativeFollowTheirDeclarations;
    procedure TestX86_InterfacePair_UsesContextForBothHalves;
    procedure TestX86_ContextSymbolIsNeverFibreLocal;
    { Windows x86-64 (assembly only) }
    procedure TestWin_Read_ReachesTheContextThroughTheTebBlock;
    procedure TestWin_Write_And_AddressOf_UseTheSlotBase;
    procedure TestWin_FibreLocal_NeverUsesFsOrMarkers;
    procedure TestWin_NativeTLS_KeepsTheTlsIndexSequence;
    procedure TestWin_Mixed_EachKeepsItsOwnSequence;
    procedure TestWin_StorageIsAnOrdinaryTlsSymbol;
    procedure TestWin_ManagedFinaliser_AddressesTheSlotThroughTheContext;
    procedure TestWin_ManagedNode_RegisteredCarriesFibreLocalBit;
    procedure TestWin_ManagedRoutine_AttachesContextBeforeArming;
    procedure TestWin_UsedUnit_FibreLocalAndNativeFollowTheirDeclarations;
    procedure TestWin_InterfacePair_UsesContextForBothHalves;
    procedure TestWin_ContextSymbolIsNeverFibreLocal;
    procedure TestWin_LinuxOutputIsUnchangedByTheSharedSequence;
  end;

implementation

const
  SrcRead = '''
    program P;
    threadvar N: Int;
    var X: Int;
    begin X := N end.
    ''';
  SrcWrite = '''
    program P;
    threadvar N: Int;
    begin N := 5 end.
    ''';
  SrcAddr = '''
    program P;
    threadvar N: Int;
    var Q: Pointer;
    begin Q := @N end.
    ''';
  SrcNativeRead = '''
    program P;
    threadvar [NativeTLS] N: Int;
    var X: Int;
    begin X := N end.
    ''';
  SrcNativeAddr = '''
    program P;
    threadvar [NativeTLS] N: Int;
    var Q: Pointer;
    begin Q := @N end.
    ''';
  SrcMixed = '''
    program P;
    threadvar
      F: Int;
      [NativeTLS] G: Int;
    begin F := 1; G := 2 end.
    ''';
  SrcInit = '''
    program P;
    threadvar
      N: Int32 = 5;
      Z: Int32;
    begin WriteLn(N + Z) end.
    ''';
  SrcManaged = '''
    program P;
    threadvar S: string;
    begin S := 'x' end.
    ''';
  SrcManagedNative = '''
    program P;
    threadvar [NativeTLS] S: string;
    begin S := 'x' end.
    ''';
  SrcRecord = '''
    program P;
    type TR = record S: string; N: Int32; end;
    threadvar R: TR;
    begin R.N := 4; R.S := 'a' end.
    ''';
  SrcIntf = '''
    program P;
    type IGreet = interface function Hi(): string; end;
    threadvar G: IGreet;
    begin G := nil end.
    ''';

  CtxLoad = #9'movq %fs:g_active_ctx@tpoff, %r11';
  SlotBase = #9'movq (%r11), %r11';

  TargetWin = 'windows-x86_64';
  { the PE block load, then g_active_ctx read through it }
  WinBlock = #9'movq %gs:88, %r11' + #10 + #9'movq (%r11), %r11';
  WinCtxLoad = WinBlock + #10 + #9'movq g_active_ctx@tpoff(%r11), %r11';
  { the whole attach-checked slot base for the first sequence of a routine }
  WinSlotBase0 = WinCtxLoad + #10 + #9'testq %r11, %r11' + #10 +
    #9'jnz .Lflv0' + #10 + #9'callq _CtxAttachRoot' + #10 + '.Lflv0:' + #10 +
    SlotBase;

function Occurrences(const AText, ASub: string): Int;
var
  P, From: Int;
begin
  Result := 0;
  From := 0;
  while True do
  begin
    P := Pos(ASub, Copy(AText, From, Length(AText) - From));
    if P < 0 then Exit;
    Result := Result + 1;
    From := From + P + Length(ASub);
  end;
end;

procedure TFibreLocalTests.TestX86_Read_UsesActiveContext;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcRead, TargetX86_64);
  AssertTrue('reads the active context from native TLS', Pos(CtxLoad, Asm_) >= 0);
  AssertTrue('takes the context''s SlotPointer', Pos(SlotBase, Asm_) >= 0);
  AssertTrue('the variable is read at its TPOFF offset from the slot base',
    Pos(#9'movq N@tpoff(%r11), %rax', Asm_) >= 0);
  AssertTrue('the load is not through the thread pointer',
    Pos('%fs:N@tpoff', Asm_) < 0);
end;

procedure TFibreLocalTests.TestX86_Write_UsesActiveContext;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcWrite, TargetX86_64);
  AssertTrue('reads the active context', Pos(CtxLoad, Asm_) >= 0);
  AssertTrue('stores at the slot', Pos(', N@tpoff(%r11)', Asm_) >= 0);
  AssertTrue('the store is not through the thread pointer',
    Pos('%fs:N@tpoff', Asm_) < 0);
end;

procedure TFibreLocalTests.TestX86_AddressOf_UsesActiveContext;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcAddr, TargetX86_64);
  AssertTrue('@N is the slot base plus the variable''s offset',
    Pos(#9'leaq N@tpoff(%r11), ', Asm_) >= 0);
  AssertTrue('@N never takes the static template address',
    Pos('leaq N(%rip)', Asm_) < 0);
  AssertTrue('@N is never formed through the segment', Pos('leaq %fs:', Asm_) < 0);
  AssertTrue('@N does not add the offset to the bare thread pointer',
    Pos('movq %fs:0', Asm_) < 0);
end;

procedure TFibreLocalTests.TestX86_FibreLocal_NeverTouchesThreadPointerDirectly;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcRead, TargetX86_64) + GenAsm(SrcWrite, TargetX86_64) +
          GenAsm(SrcAddr, TargetX86_64);
  AssertTrue('no %fs:N operand', Pos('%fs:N@tpoff', Asm_) < 0);
  AssertTrue('the only %fs reference is the context pointer',
    Occurrences(Asm_, '%fs:') = Occurrences(Asm_, '%fs:g_active_ctx@tpoff'));
end;

procedure TFibreLocalTests.TestX86_Sequence_NilChecksAndCallsAttachStub;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcRead, TargetX86_64);
  AssertTrue('test, branch over the attach, call, label, SlotPointer',
    Pos(CtxLoad + #10 + #9'testq %r11, %r11' + #10 + #9'jnz .Lflv0' + #10 +
        #9'callq _CtxAttachRoot' + #10 + '.Lflv0:' + #10 + SlotBase, Asm_) >= 0);
  AssertTrue('every sequence has its own label',
    Occurrences(Asm_, '.Lflv') mod 2 = 0);
end;

procedure TFibreLocalTests.TestX86_NativeTLS_KeepsThreadPointerSequence;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcNativeRead, TargetX86_64);
  AssertTrue('read through %fs:N@tpoff', Pos(#9'movq %fs:N@tpoff, %rax', Asm_) >= 0);
  AssertTrue('no context load', Pos('g_active_ctx', Asm_) < 0);
  AssertTrue('no attach call', Pos('_CtxAttachRoot', Asm_) < 0);
end;

procedure TFibreLocalTests.TestX86_NativeTLS_AddressOf_KeepsThreadPointerSequence;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcNativeAddr, TargetX86_64);
  AssertTrue('thread pointer base', Pos(#9'movq %fs:0, ', Asm_) >= 0);
  AssertTrue('plus the offset', Pos('leaq N@tpoff(', Asm_) >= 0);
  AssertTrue('no context load', Pos('g_active_ctx', Asm_) < 0);
  AssertTrue('no scratch base register', Pos('N@tpoff(%r11)', Asm_) < 0);
end;

procedure TFibreLocalTests.TestX86_Mixed_EachKeepsItsOwnSequence;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcMixed, TargetX86_64);
  AssertTrue('fibre-local F through the context',
    Pos('F@tpoff(%r11)', Asm_) >= 0);
  AssertTrue('native G through the thread pointer',
    Pos('%fs:G@tpoff', Asm_) >= 0);
  AssertTrue('F is not native', Pos('%fs:F@tpoff', Asm_) < 0);
  AssertTrue('G is not fibre-local', Pos('G@tpoff(%r11)', Asm_) < 0);
end;

procedure TFibreLocalTests.TestX86_StorageIsAnOrdinaryTlsSymbol;
var
  Fl, Nat: string;
  Tbss: Int;
begin
  { fibre-local and native storage are the same: an ordinary .tbss symbol, no
    offset symbol, no size symbol, no initial-image section }
  Fl := GenAsm(SrcRead, TargetX86_64);
  Nat := GenAsm(SrcNativeRead, TargetX86_64);
  Tbss := Pos('.section .tbss', Fl);
  AssertTrue('a .tbss section', Tbss >= 0);
  AssertTrue('N in .tbss', Pos(#10 + 'N:', Fl) > Tbss);
  AssertTrue('the same .tbss definition as the native variable',
    Pos(#10 + 'N:' + #10 + #9 + '.skip 8', Fl) > Tbss);
  AssertTrue('no offset symbol', (Pos('N_off', Fl) < 0) and (Pos('N@off', Fl) < 0));
  AssertTrue('no size symbol', Pos('tls_size', Fl) < 0);
  AssertTrue('no new section',
    (Occurrences(Fl, '.section') = Occurrences(Nat, '.section')));
end;

procedure TFibreLocalTests.TestX86_InitialisedThreadVar_StaysInTdata;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcInit, TargetX86_64);
  AssertTrue('the initial value is in the TLS image',
    Pos('.section .tdata,"awT",@progbits' + #10 + '.balign 4' + #10 + '.globl N' +
        #10 + 'N:' + #10 + #9 + '.long 5', Asm_) >= 0);
  AssertTrue('the uninitialised one stays zerofill',
    Pos('Z:' + #10 + #9 + '.skip 4', Asm_) >= 0);
  AssertTrue('both reached through the context',
    (Pos('N@tpoff(%r11)', Asm_) >= 0) and (Pos('Z@tpoff(%r11)', Asm_) >= 0));
end;

procedure TFibreLocalTests.TestX86_ManagedFinaliser_AddressesTheSlotThroughTheContext;
var
  Asm_: string;
  F, E: Int;
begin
  Asm_ := GenAsm(SrcManaged, TargetX86_64);
  AssertTrue('node record: Next, Fini, Registered (fibre-local bit)',
    Pos('_tvn_S:' + #10 + #9 + '.quad 0' + #10 + #9 + '.quad _tvf_S' + #10 +
        #9 + '.quad 2', Asm_) >= 0);
  F := Pos(#10 + '_tvf_S:', Asm_);
  AssertTrue('finaliser present', F >= 0);
  E := Pos('.type _tvf_S, @function', Asm_);
  AssertTrue('finaliser ends', E > F);
  AssertTrue('the finaliser takes the active context',
    Pos(CtxLoad, Copy(Asm_, F, E - F)) >= 0);
  AssertTrue('returns without attaching when there is no context',
    Pos(#9'jz .Ltvfskip_S', Copy(Asm_, F, E - F)) >= 0);
  AssertTrue('and never calls the attach stub',
    Pos('_CtxAttachRoot', Copy(Asm_, F, E - F)) < 0);
  AssertTrue('the slot is the context''s SlotPointer plus the offset',
    Pos(#9'leaq S@tpoff(%r11), %rbx', Copy(Asm_, F, E - F)) >= 0);
  AssertTrue('it nils the slot, then releases the old value',
    Pos(#9'movq (%rbx), %rdi' + #10 + #9'movq $0, (%rbx)' + #10 +
        #9'callq _StringRelease', Copy(Asm_, F, E - F)) >= 0);
end;

procedure TFibreLocalTests.TestX86_ManagedFinaliser_NativeKeepsThreadPointer;
var
  Asm_: string;
  F, E: Int;
begin
  Asm_ := GenAsm(SrcManagedNative, TargetX86_64);
  F := Pos(#10 + '_tvf_S:', Asm_);
  E := Pos('.type _tvf_S, @function', Asm_);
  AssertTrue('finaliser present', (F >= 0) and (E > F));
  AssertTrue('thread pointer base', Pos(#9'movq %fs:0, %rbx', Copy(Asm_, F, E - F)) >= 0);
  AssertTrue('no context', Pos('g_active_ctx', Copy(Asm_, F, E - F)) < 0);
end;

procedure TFibreLocalTests.TestX86_ManagedNode_RegisteredCarriesFibreLocalBit;
begin
  AssertTrue('fibre-local: Registered pre-set to 2',
    Pos('_tvn_S:' + #10 + #9 + '.quad 0' + #10 + #9 + '.quad _tvf_S' + #10 +
        #9 + '.quad 2', GenAsm(SrcManaged, TargetX86_64)) >= 0);
  AssertTrue('[NativeTLS]: Registered stays 0',
    Pos('_tvn_S:' + #10 + #9 + '.quad 0' + #10 + #9 + '.quad _tvf_S' + #10 +
        #9 + '.quad 0', GenAsm(SrcManagedNative, TargetX86_64)) >= 0);
end;

procedure TFibreLocalTests.TestX86_ManagedRoutine_AttachesContextBeforeArming;
const
  Src = '''
    program P;
    threadvar S: string;
    procedure Put(const A: string);
    begin S := A end;
    begin Put('x') end.
    ''';
  SrcN = '''
    program P;
    threadvar [NativeTLS] S: string;
    procedure Put(const A: string);
    begin S := A end;
    begin Put('x') end.
    ''';
var
  Asm_: string;
begin
  Asm_ := GenAsm(Src, TargetX86_64);
  AssertTrue('the context is attached, then the node armed',
    Pos(#9'callq _CtxAttachRoot' + #10 + '.Ltva', Asm_) >= 0);
  AssertTrue('and the arm call follows',
    Pos(#9'leaq _tvn_S(%rip), %rdi' + #10 + #9'callq _ThreadVarArm', Asm_) >= 0);
  AssertTrue('a [NativeTLS] routine does neither',
    Pos('.Ltva', GenAsm(SrcN, TargetX86_64)) < 0);
end;

procedure TFibreLocalTests.TestX86_ManagedRecordIsUnchanged;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcRecord, TargetX86_64);
  AssertTrue('field store at the slot plus the field offset',
    Pos('R@tpoff(%r11)', Asm_) >= 0);
  AssertTrue('the .tbss definition is the record''s full size',
    Pos('R:' + #10 + #9 + '.skip 16', Asm_) >= 0);
  AssertTrue('the node and finaliser are emitted',
    (Pos('_tvn_R:', Asm_) >= 0) and (Pos('_tvf_R:', Asm_) >= 0));
end;

procedure TFibreLocalTests.TestX86_UsedUnit_FibreLocalAndNativeFollowTheirDeclarations;
const
  USrc = '''
    unit tvu;
    interface
    threadvar
      F: Int;
      [NativeTLS] G: Int;
    implementation
    end.
    ''';
  PSrc = '''
    program P;
    uses tvu;
    begin F := 1; G := 2 end.
    ''';
var
  Asm_: string;
begin
  Asm_ := GenAsmWithUnit(USrc, PSrc, TargetX86_64);
  AssertTrue('the used unit''s fibre-local variable through the context',
    Pos('tvu_F@tpoff(%r11)', Asm_) >= 0);
  AssertTrue('the used unit''s [NativeTLS] variable through the thread pointer',
    Pos('%fs:tvu_G@tpoff', Asm_) >= 0);
  AssertTrue('the fibre-local one is not native', Pos('%fs:tvu_F@tpoff', Asm_) < 0);
  AssertTrue('the native one is not fibre-local', Pos('tvu_G@tpoff(%r11)', Asm_) < 0);
end;

procedure TFibreLocalTests.TestX86_InterfacePair_UsesContextForBothHalves;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcIntf, TargetX86_64);
  AssertTrue('obj half through the context', Pos('G_obj@tpoff(%r11)', Asm_) >= 0);
  AssertTrue('itab half through the context', Pos('G_itab@tpoff(%r11)', Asm_) >= 0);
  AssertTrue('the pair is laid out in .tbss',
    Pos('G_obj:' + #10 + #9 + '.skip 8' + #10 + 'G_itab:' + #10 + #9 + '.skip 8',
        Asm_) >= 0);
end;

procedure TFibreLocalTests.TestX86_ContextSymbolIsNeverFibreLocal;
var
  Asm_: string;
begin
  { the sequence names g_active_ctx with the thread pointer only; the stub is
    a plain call }
  Asm_ := GenAsm(SrcRead, TargetX86_64);
  AssertTrue('g_active_ctx is read through the thread pointer',
    Pos('%fs:g_active_ctx@tpoff', Asm_) >= 0);
  AssertTrue('g_active_ctx is never reached through a slot base',
    Pos('g_active_ctx@tpoff(%r11)', Asm_) < 0);
  AssertTrue('the program defines no g_active_ctx', Pos(#10 + 'g_active_ctx:', Asm_) < 0);
end;

{ ---- Windows x86-64: assembly only, unverified on Windows ---- }

procedure TFibreLocalTests.TestWin_Read_ReachesTheContextThroughTheTebBlock;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcRead, TargetWin);
  AssertTrue('the exact PE sequence, then the variable at its TPOFF offset',
    Pos(WinSlotBase0 + #10 + #9'movq N@tpoff(%r11), %rax', Asm_) >= 0);
  AssertTrue('no marker survives', Pos('%flv<', Asm_) < 0);
end;

procedure TFibreLocalTests.TestWin_Write_And_AddressOf_UseTheSlotBase;
var
  W, A: string;
begin
  W := GenAsm(SrcWrite, TargetWin);
  AssertTrue('a store goes to the slot', Pos(', N@tpoff(%r11)', W) >= 0);
  AssertTrue('after the attach-checked slot base', Pos(WinSlotBase0, W) >= 0);
  A := GenAsm(SrcAddr, TargetWin);
  AssertTrue('@N is the slot base plus the variable''s offset',
    Pos(WinSlotBase0 + #10 + #9'leaq N@tpoff(%r11), ', A) >= 0);
  AssertTrue('@N never takes the static template address',
    Pos('leaq N(%rip)', A) < 0);
  AssertTrue('@N is not the block of the TLS index form',
    Pos('leaq N@tpoff(%rax)', A) < 0);
end;

procedure TFibreLocalTests.TestWin_FibreLocal_NeverUsesFsOrMarkers;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcRead, TargetWin) + GenAsm(SrcWrite, TargetWin) +
          GenAsm(SrcAddr, TargetWin) + GenAsm(SrcManaged, TargetWin);
  AssertTrue('no %fs on Windows', Pos('%fs:', Asm_) < 0);
  AssertTrue('no fibre-local marker', Pos('%flv<', Asm_) < 0);
  AssertTrue('no native marker', Pos('%tls<', Asm_) < 0);
  AssertTrue('every active-context read is through the block',
    Occurrences(Asm_, 'g_active_ctx@tpoff(%r11)') =
    Occurrences(Asm_, 'g_active_ctx'));
end;

procedure TFibreLocalTests.TestWin_NativeTLS_KeepsTheTlsIndexSequence;
var
  R, A: string;
begin
  R := GenAsm(SrcNativeRead, TargetWin);
  AssertTrue('the existing block load, then the variable',
    Pos(WinBlock + #10 + #9'movq N@tpoff(%r11), %rax', R) >= 0);
  AssertTrue('no context', Pos('g_active_ctx', R) < 0);
  AssertTrue('no attach', Pos('_CtxAttachRoot', R) < 0);
  A := GenAsm(SrcNativeAddr, TargetWin);
  AssertTrue('the address form loads the block into the destination',
    Pos(#9'movq %gs:88, %rax' + #10 + #9'movq (%rax), %rax' + #10 +
        #9'leaq N@tpoff(%rax), %rax', A) >= 0);
  AssertTrue('no context for the address either', Pos('g_active_ctx', A) < 0);
end;

procedure TFibreLocalTests.TestWin_Mixed_EachKeepsItsOwnSequence;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcMixed, TargetWin);
  AssertTrue('F through the context', Pos(WinSlotBase0, Asm_) >= 0);
  AssertTrue('F at the slot', Pos(', F@tpoff(%r11)', Asm_) >= 0);
  AssertTrue('G through the block load alone',
    Pos(WinBlock + #10 + #9'movq %rax, G@tpoff(%r11)', Asm_) >= 0);
  AssertTrue('exactly one context read per fibre-local access',
    Occurrences(Asm_, 'g_active_ctx@tpoff(%r11)') = 1);
end;

procedure TFibreLocalTests.TestWin_StorageIsAnOrdinaryTlsSymbol;
var
  Fl, Nat: string;
begin
  Fl := GenAsm(SrcRead, TargetWin);
  Nat := GenAsm(SrcNativeRead, TargetWin);
  AssertTrue('the same .tbss definition as the native variable',
    Pos(#10 + 'N:' + #10 + #9 + '.skip 8', Fl) >= 0);
  AssertTrue('no offset or size symbol',
    (Pos('N_off', Fl) < 0) and (Pos('tls_size', Fl) < 0));
  AssertTrue('no new section',
    Occurrences(Fl, '.section') = Occurrences(Nat, '.section'));
end;

procedure TFibreLocalTests.TestWin_ManagedFinaliser_AddressesTheSlotThroughTheContext;
var
  Asm_, Fin: string;
  F, E: Int;
begin
  Asm_ := GenAsm(SrcManaged, TargetWin);
  F := Pos(#10 + '_tvf_S:', Asm_);
  E := Pos('.type _tvf_S, @function', Asm_);
  AssertTrue('finaliser present', (F >= 0) and (E > F));
  Fin := Copy(Asm_, F, E - F);
  AssertTrue('the finaliser reads the context through the block',
    Pos(WinCtxLoad + #10 + #9'testq %r11, %r11' + #10 +
        #9'jz .Ltvfskip_S' + #10 + SlotBase + #10 +
        #9'leaq S@tpoff(%r11), %rbx', Fin) >= 0);
  AssertTrue('and never attaches', Pos('_CtxAttachRoot', Fin) < 0);
  AssertTrue('and never touches %fs', Pos('%fs:', Fin) < 0);
end;

procedure TFibreLocalTests.TestWin_ManagedNode_RegisteredCarriesFibreLocalBit;
begin
  AssertTrue('fibre-local: Registered pre-set to 2',
    Pos('_tvn_S:' + #10 + #9 + '.quad 0' + #10 + #9 + '.quad _tvf_S' + #10 +
        #9 + '.quad 2', GenAsm(SrcManaged, TargetWin)) >= 0);
  AssertTrue('[NativeTLS]: Registered stays 0',
    Pos('_tvn_S:' + #10 + #9 + '.quad 0' + #10 + #9 + '.quad _tvf_S' + #10 +
        #9 + '.quad 0', GenAsm(SrcManagedNative, TargetWin)) >= 0);
end;

procedure TFibreLocalTests.TestWin_ManagedRoutine_AttachesContextBeforeArming;
const
  Src = '''
    program P;
    threadvar S: string;
    procedure Put(const A: string);
    begin S := A end;
    begin Put('x') end.
    ''';
  SrcN = '''
    program P;
    threadvar [NativeTLS] S: string;
    procedure Put(const A: string);
    begin S := A end;
    begin Put('x') end.
    ''';
var
  Asm_: string;
begin
  Asm_ := GenAsm(Src, TargetWin);
  AssertTrue('the context is read through the block, attached, then armed',
    Pos(WinCtxLoad + #10 + #9'testq %r11, %r11' + #10 + #9'jnz .Ltva', Asm_) >= 0);
  AssertTrue('the attach call sits between the test and the arm label',
    Pos(#9'callq _CtxAttachRoot' + #10 + '.Ltva', Asm_) >= 0);
  AssertTrue('and the arm call follows',
    Pos(#9'leaq _tvn_S(%rip), %rdi' + #10 + #9'callq _ThreadVarArm', Asm_) >= 0);
  AssertTrue('a [NativeTLS] routine does neither',
    Pos('.Ltva', GenAsm(SrcN, TargetWin)) < 0);
end;

procedure TFibreLocalTests.TestWin_UsedUnit_FibreLocalAndNativeFollowTheirDeclarations;
const
  USrc = '''
    unit tvu;
    interface
    threadvar
      F: Int;
      [NativeTLS] G: Int;
    implementation
    end.
    ''';
  PSrc = '''
    program P;
    uses tvu;
    begin F := 1; G := 2 end.
    ''';
var
  Asm_: string;
begin
  Asm_ := GenAsmWithUnit(USrc, PSrc, TargetWin);
  AssertTrue('the used unit''s fibre-local variable through the context',
    (Pos('tvu_F@tpoff(%r11)', Asm_) >= 0) and (Pos('g_active_ctx', Asm_) >= 0));
  AssertTrue('the used unit''s [NativeTLS] variable through the block alone',
    Pos(WinBlock + #10 + #9'movq %rax, tvu_G@tpoff(%r11)', Asm_) >= 0);
end;

procedure TFibreLocalTests.TestWin_InterfacePair_UsesContextForBothHalves;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcIntf, TargetWin);
  AssertTrue('obj half through the context', Pos('G_obj@tpoff(%r11)', Asm_) >= 0);
  AssertTrue('itab half through the context', Pos('G_itab@tpoff(%r11)', Asm_) >= 0);
end;

procedure TFibreLocalTests.TestWin_ContextSymbolIsNeverFibreLocal;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcRead, TargetWin);
  AssertTrue('g_active_ctx is read at its own offset in the block',
    Pos(#9'movq g_active_ctx@tpoff(%r11), %r11', Asm_) >= 0);
  AssertTrue('always straight after the block load, never after a SlotPointer',
    Occurrences(Asm_, WinCtxLoad) = Occurrences(Asm_, 'g_active_ctx@tpoff'));
  AssertTrue('the program defines no g_active_ctx', Pos(#10 + 'g_active_ctx:', Asm_) < 0);
end;

procedure TFibreLocalTests.TestWin_LinuxOutputIsUnchangedByTheSharedSequence;
var
  Asm_: string;
begin
  Asm_ := GenAsm(SrcRead, TargetX86_64);
  AssertTrue('the ELF sequence is as before',
    Pos(CtxLoad + #10 + #9'testq %r11, %r11' + #10 + #9'jnz .Lflv0' + #10 +
        #9'callq _CtxAttachRoot' + #10 + '.Lflv0:' + #10 + SlotBase, Asm_) >= 0);
  AssertTrue('no PE block load on Linux', Pos('%gs:', Asm_) < 0);
end;

initialization
  RegisterTest(TFibreLocalTests);

end.
