{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit cp.test.e2e.fibrelocal;

{ End-to-end tests for fibre-local threadvars compiled and run
  (docs/runtime-abi.adoc, "Addressing a fibre-local threadvar").

  OWNER: card A3 (x86-64), A4 (arm64) and A5 (Windows).

  A threadvar that is not [NativeTLS] has one slot per logical fibre.  The
  first group repeats the value shapes cp.test.e2e.threadvar covers --
  initialised, managed, array, cross-unit -- with the access now going
  through the active context, and gives the values that unit expects.  The
  second group needs fibres: two fibres on one worker see different slots,
  and the address of a slot is the same before and after a yield.  That group
  runs only where the backend generates the context-relative sequence: x86-64
  (card A3) and arm64 Mach-O (card A4); the Windows card enables it for its
  target.

  The last group (card A3b) declares a threadvar of the same bare name in two
  units, or in a unit and the program, fibre-local or [NativeTLS] or mixed,
  and checks that each keeps its own slot under its qualified name, built cold
  and then from the cached objects. }

interface

uses
  SysUtils, blaise.testing, cp.test.e2e.base;

type
  TE2EFibreLocalTests = class(TE2ETestCase)
  protected
    procedure SetUp; override;
  published
    procedure TestRun_InitialisedScalarAndStringThreadVars;
    procedure TestRun_ManagedThreadVars_StringClassDynArray;
    procedure TestRun_ArrayThreadVars;
    procedure TestRun_RecordAndAddressForms;
    procedure TestRun_CrossUnitThreadVars_ColdAndWarm;
    procedure TestRun_TwoUnitsOneSlotEach_StableAddress;
    procedure TestRun_SameNamedThreadVarsInTwoUnits_KeepSeparateStorage;
    procedure TestRun_SlotsLieInsideTheContextBlockAtTheirImageOffsets;
    procedure TestRun_NativeTLSThreadVar_StillPerThread;
    procedure TestRun_ThreadStartsFromInitialValue;
    procedure TestRun_TwoFibres_SeeDifferentSlots_AndStableAddress;
    procedure TestRun_ManyFibres_EachHasItsOwnSlot;
    procedure TestRun_FibreSlot_SurvivesYieldAcrossManagedValue;
    procedure TestRun_ManagedValue_MainThreadNoFibres_FinalisedOnceAtExit;
    procedure TestRun_ManagedValue_ReleasedOnceAtFibreExit;
    procedure TestRun_SameNamedThreadVars_FibreLocalPair_SeparateStorage;
    procedure TestRun_SameNamedThreadVars_NativeTLSPair_SeparateStorage;
    procedure TestRun_SameNamedThreadVars_MixedPair_SeparateStorage;
    procedure TestRun_SameNamedThreadVar_UnitAndProgram_SeparateStorage;
  end;

implementation

const
  LE = #10;

procedure TE2EFibreLocalTests.SetUp;
begin
  inherited SetUp();
  SetUpScratch('compiler/target/test-e2e-fibrelocal');
end;

function FibresRunFibreLocal: Boolean;
begin
  { the generated sequence reaches the slot through the active context on
    x86-64 and on arm64 Mach-O; an ELF arm64 host (whose backend refuses
    threadvars) and any other target would see a per-thread variable, and two
    fibres on one thread would share it }
{$IFDEF CPUX86_64}
  Result := True;
{$ELSE}
{$IFDEF CPUARM64}
{$IFDEF DARWIN}
  Result := True;
{$ELSE}
  Result := False;
{$ENDIF}
{$ELSE}
  Result := False;
{$ENDIF}
{$ENDIF}
end;

procedure TE2EFibreLocalTests.TestRun_InitialisedScalarAndStringThreadVars;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertRunsOnAll(
    '''
    program tvprobe;
    threadvar
      N: Int = 41;
      S: string = 'start';
      F: Float64 = 1.5;
      B: Boolean = True;
      Z: Int;
    begin
      WriteLn(N, ' ', S, ' ', F:0:1, ' ', B, ' ', Z);
      N := N + 1; S := S + '!'; F := F * 2; B := not B; Z := 9;
      WriteLn(N, ' ', S, ' ', F:0:1, ' ', B, ' ', Z);
    end.
    ''', '41 start 1.5 True 0' + LE + '42 start! 3.0 False 9' + LE, 0);
end;

procedure TE2EFibreLocalTests.TestRun_ManagedThreadVars_StringClassDynArray;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertRunsOnAll(
    '''
    program tvprobe;
    type
      TC = class N: Int; end;
      IGreet = interface function Hi(): string; end;
      TGreet = class(IGreet) function Hi(): string; end;
    function TGreet.Hi(): string; begin Result := 'hi' end;
    threadvar
      S: string;
      C: TC;
      A: array of Int;
      G: IGreet;
    begin
      S := 'hello'; SetLength(S, 4); WriteLn(S);
      C := TC.Create(); C.N := 9; WriteLn(C.N); C.Free(); WriteLn(C = nil);
      SetLength(A, 3); A[1] := 7; A[2] := A[1] * 2; WriteLn(Length(A), ' ', A[2]);
      G := TGreet.Create(); WriteLn(G.Hi()); G := nil; WriteLn(G = nil);
    end.
    ''', 'hell' + LE + '9' + LE + 'True' + LE + '3 14' + LE + 'hi' + LE + 'True' + LE, 0);
end;

procedure TE2EFibreLocalTests.TestRun_ArrayThreadVars;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertRunsOnAll(
    '''
    program tvprobe;
    threadvar
      A: array[0..3] of string;
      B: array[0..4] of Int = (1, 2, 3, 4, 5);
    var I, T: Int;
    begin
      for I := 0 to 3 do A[I] := IntToStr(I * I);
      WriteLn(A[0], A[1], A[2], A[3]);
      T := 0;
      for I := 0 to 4 do T := T + B[I];
      WriteLn(T);
    end.
    ''', '0149' + LE + '15' + LE, 0);
end;

procedure TE2EFibreLocalTests.TestRun_RecordAndAddressForms;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertRunsOnAll(
    '''
    program tvprobe;
    type TR = record S: string; N: Int; end;
    threadvar R: TR; N: Int;
    var P: ^Int; Q1, Q2: Pointer;
    procedure Bump(var X: Int); begin X := X + 10 end;
    function Mk(const S: string; A: Int): TR; begin Result.S := S; Result.N := A end;
    begin
      R := Mk('pq', 3); WriteLn(R.S, ' ', R.N);
      N := 1; P := @N; P^ := 2; WriteLn(N); Bump(N); WriteLn(N);
      Q1 := @N; Q2 := @N; WriteLn(Q1 = Q2);
    end.
    ''', 'pq 3' + LE + '2' + LE + '12' + LE + 'True' + LE, 0);
end;

const
  UnitXSrc = '''
    unit tvfx;
    interface
    threadvar
      Cnt: Int = 5;
      Name: string;
      Arr: array[0..2] of Int;
    procedure Touch;
    implementation
    procedure Touch;
    begin Cnt := Cnt + 1; Arr[1] := Cnt; Name := Name + 'x' end;
    end.
    ''';
  ProgXSrc = '''
    program tvprobe;
    uses tvfx;
    begin
      WriteLn(Cnt, ' ', Length(Name), ' ', Arr[1]);
      Touch(); Touch();
      Cnt := Cnt + 100;
      WriteLn(Cnt, ' ', Name, ' ', Arr[1]);
    end.
    ''';

procedure TE2EFibreLocalTests.TestRun_CrossUnitThreadVars_ColdAndWarm;
var
  Output: string;
  RCode: Int;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertTrue('cold: ' + Output,
    CompileAndRunWithUnitNative('tvfx', UnitXSrc, ProgXSrc, Output, RCode));
  AssertEquals('exit code', 0, RCode);
  AssertEquals('stdout', '5 0 0' + LE + '107 xx 7' + LE, Output);
  { the unit's object is reused as it stands }
  AssertTrue('warm: ' + Output, CompileAndRunInScratch(ProgXSrc, Output, RCode));
  AssertEquals('warm stdout', '5 0 0' + LE + '107 xx 7' + LE, Output);
end;

const
  UnitASrc = '''
    unit tvfa;
    interface
    threadvar CntA: Int = 1; TagA: string;
    procedure BumpA;
    implementation
    procedure BumpA; begin CntA := CntA + 1; TagA := TagA + 'a' end;
    end.
    ''';
  UnitBSrc = '''
    unit tvfb;
    interface
    threadvar CntB: Int = 50; TagB: string;
    procedure BumpB;
    implementation
    procedure BumpB; begin CntB := CntB + 1; TagB := TagB + 'b' end;
    end.
    ''';
  ProgABSrc = '''
    program tvprobe;
    uses tvfa, tvfb;
    var PA, PB: ^Int;
    begin
      PA := @CntA; PB := @CntB;
      WriteLn(PA <> PB);
      BumpA(); BumpB(); BumpB();
      WriteLn(CntA, ' ', CntB, ' ', TagA, ' ', TagB);
      WriteLn(PA = @CntA, ' ', PB = @CntB, ' ', PA^, ' ', PB^);
    end.
    ''';
  ProgABExpect = 'True' + LE + '2 52 a bb' + LE + 'True True 2 52' + LE;

procedure TE2EFibreLocalTests.TestRun_TwoUnitsOneSlotEach_StableAddress;
var
  Output: string;
  RCode: Int;
begin
  { two units each declare threadvars; every variable is one slot, the
    same address at every use, from freshly compiled and from cached objects }
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertTrue('cold: ' + Output,
    CompileAndRunWithUnits(UnitASrc, UnitBSrc, ProgABSrc, Output, RCode));
  AssertEquals('exit code', 0, RCode);
  AssertEquals('stdout', ProgABExpect, Output);
  AssertTrue('warm: ' + Output, CompileAndRunInScratch(ProgABSrc, Output, RCode));
  AssertEquals('warm stdout', ProgABExpect, Output);
end;

const
  UnitQASrc = '''
    unit tvqa;
    interface
    threadvar QCnt: Int = 10; QTag: string;
    function GetA: Int;
    function AddrA: Pointer;
    procedure BumpA;
    implementation
    function GetA: Int; begin Result := QCnt end;
    function AddrA: Pointer; begin Result := @QCnt end;
    procedure BumpA; begin QCnt := QCnt + 1; QTag := QTag + 'a' end;
    end.
    ''';
  UnitQBSrc = '''
    unit tvqb;
    interface
    threadvar QCnt: Int = 700; QTag: string;
    function GetB: Int;
    function AddrB: Pointer;
    procedure BumpB;
    implementation
    function GetB: Int; begin Result := QCnt end;
    function AddrB: Pointer; begin Result := @QCnt end;
    procedure BumpB; begin QCnt := QCnt + 5; QTag := QTag + 'b' end;
    end.
    ''';
  ProgQSrc = '''
    program tvprobe;
    uses tvqa, tvqb;
    begin
      WriteLn(GetA(), ' ', GetB(), ' ', AddrA() <> AddrB());
      BumpA(); BumpB(); BumpB();
      WriteLn(GetA(), ' ', GetB());
    end.
    ''';
  ProgQExpect = '10 700 True' + LE + '11 710' + LE;

procedure TE2EFibreLocalTests.TestRun_SameNamedThreadVarsInTwoUnits_KeepSeparateStorage;
var
  Output: string;
  RCode: Int;
begin
  { two units each declare QCnt and QTag: each unit's variable is its own
    storage under its unit-qualified symbol, from freshly compiled and from
    cached objects }
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertTrue('cold: ' + Output,
    CompileAndRunWithUnits(UnitQASrc, UnitQBSrc, ProgQSrc, Output, RCode));
  AssertEquals('exit code', 0, RCode);
  AssertEquals('stdout', ProgQExpect, Output);
  AssertTrue('warm: ' + Output, CompileAndRunInScratch(ProgQSrc, Output, RCode));
  AssertEquals('warm stdout', ProgQExpect, Output);
end;

procedure TE2EFibreLocalTests.TestRun_SlotsLieInsideTheContextBlockAtTheirImageOffsets;
begin
  { two variables: each slot is inside the active context's block, the two
    differ by the distance of their template positions (A: 8 bytes, then B),
    and each holds its declared initial value.  On Mach-O this proves the
    SlotPointer bias: slot(V) = SlotBlock + (&_ts_V - template start). }
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  if not FibresRunFibreLocal() then begin Ignore('fibre-local threadvars: not on this host'); Exit; end;
  AssertRTLRunsOnAll(
    '''
    program tvprobe;
    uses runtime.context;
    threadvar A: Int = 11; B: Int = 22;
    var C: PSlotContext; PA, PB, Lo, Hi: Int;
    begin
      A := A + 0;
      C := CtxCurrent();
      PA := Int(@A); PB := Int(@B);
      Lo := Int(C^.SlotBlock); Hi := Lo + C^.SlotSize;
      WriteLn((PA >= Lo) and (PA < Hi), ' ', (PB >= Lo) and (PB < Hi), ' ',
        PA <> PB, ' ', A, ' ', B);
    end.
    ''', 'True True True 11 22' + LE, 0);
end;

procedure TE2EFibreLocalTests.TestRun_NativeTLSThreadVar_StillPerThread;
begin
  { a [NativeTLS] threadvar keeps the per-OS-thread path: it is readable and
    writable with no context at all }
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertRunsOnAll(
    '''
    program tvprobe;
    threadvar
      [NativeTLS] N: Int = 3;
      [NativeTLS] S: string;
      M: Int = 4;
    var P: ^Int;
    begin
      S := 'ab'; N := N + 1; P := @N; P^ := P^ * 2; M := M + N;
      WriteLn(N, ' ', S, ' ', M);
    end.
    ''', '8 ab 12' + LE, 0);
end;

procedure TE2EFibreLocalTests.TestRun_ThreadStartsFromInitialValue;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertRTLRunsOnAll(
    '''
    program tvprobe;
    uses Classes;
    type TW = class(TThread) procedure Execute(); override; end;
    threadvar N: Int = 7;
    procedure TW.Execute(); begin WriteLn('worker ', N); N := 99; WriteLn('worker ', N) end;
    var T: TW;
    begin
      N := 8;
      T := TW.Create(False); T.WaitFor();
      WriteLn('main ', N);
    end.
    ''', 'worker 7' + LE + 'worker 99' + LE + 'main 8' + LE, 0);
end;

const
  SrcTwoFibres =
    '''
    program fibreslots;
    uses async.fibers;
    threadvar
      N: Int = 100;
      S: string;
    var
      FA, FB: TFiberTask;
      PA0, PA1, PB0, PB1: ^Int;
    procedure RunA(AArg: Pointer);
    begin
      PA0 := @N;
      WriteLn('A start ', N);
      N := 1; S := 'a';
      FiberYield();
      PA1 := @N;
      WriteLn('A after ', N, ' ', S, ' ', PA0 = PA1);
    end;
    procedure RunB(AArg: Pointer);
    begin
      PB0 := @N;
      WriteLn('B start ', N, ' [', S, ']');
      N := 2; S := 'b';
      FiberYield();
      PB1 := @N;
      WriteLn('B after ', N, ' ', S, ' ', PB0 = PB1);
    end;
    begin
      FA := SpawnFiber(@RunA, nil);
      FB := SpawnFiber(@RunB, nil);
      RunScheduler();
      WriteLn('distinct ', PA0 <> PB0);
      WriteLn('main ', N, ' [', S, ']');
    end.
    ''';

procedure TE2EFibreLocalTests.TestRun_TwoFibres_SeeDifferentSlots_AndStableAddress;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  if not FibresRunFibreLocal() then begin Ignore('fibre-local threadvars: this host backend does not run them'); Exit; end;
  AssertRTLRunsOnOne(beNative, 'fibreslots', SrcTwoFibres,
    'A start 100' + LE + 'B start 100 []' + LE +
    'A after 1 a True' + LE + 'B after 2 b True' + LE +
    'distinct True' + LE + 'main 100 []' + LE, 0);
end;

const
  SrcManyFibres =
    '''
    program fibremany;
    uses async.fibers;
    threadvar Acc: Int;
    var Sum, Bad: Int;
    procedure Work(AArg: Pointer);
    var I: Int;
    begin
      Acc := Int(AArg) * 1000;
      for I := 1 to 3 do
      begin
        Acc := Acc + 1;
        FiberYield();
      end;
      if Acc <> Int(AArg) * 1000 + 3 then Bad := Bad + 1;
      Sum := Sum + Acc;
    end;
    var I: Int; T: TFiberTask;
    begin
      for I := 1 to 20 do T := SpawnFiber(@Work, Pointer(I));
      RunScheduler();
      WriteLn(Sum, ' ', Bad, ' ', Acc);
    end.
    ''';

procedure TE2EFibreLocalTests.TestRun_ManyFibres_EachHasItsOwnSlot;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  if not FibresRunFibreLocal() then begin Ignore('fibre-local threadvars: this host backend does not run them'); Exit; end;
  { sum of I * 1000 + 3 for I = 1..20 is 210 * 1000 + 60 }
  AssertRTLRunsOnOne(beNative, 'fibremany', SrcManyFibres,
    '210060 0 0' + LE, 0);
end;

const
  SrcManagedAcrossYield =
    '''
    program fibremanaged;
    uses async.fibers;
    type TBox = class V: Int; end;
    threadvar
      Box: TBox;
      Text: string;
      Items: array of Int;
    procedure Work(AArg: Pointer);
    var K: Int;
    begin
      K := Int(AArg);
      Box := TBox.Create(); Box.V := K;
      Text := 'f' + IntToStr(K);
      SetLength(Items, 2); Items[1] := K * 10;
      FiberYield();
      WriteLn(Text, ' ', Box.V, ' ', Items[1], ' ', Length(Items));
    end;
    var A, B: TFiberTask;
    begin
      A := SpawnFiber(@Work, Pointer(1));
      B := SpawnFiber(@Work, Pointer(2));
      RunScheduler();
      WriteLn(Box = nil, ' ', Length(Items));
    end.
    ''';

procedure TE2EFibreLocalTests.TestRun_FibreSlot_SurvivesYieldAcrossManagedValue;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  if not FibresRunFibreLocal() then begin Ignore('fibre-local threadvars: this host backend does not run them'); Exit; end;
  AssertRTLRunsOnOne(beNative, 'fibremanaged', SrcManagedAcrossYield,
    'f1 1 10 2' + LE + 'f2 2 20 2' + LE + 'True 0' + LE, 0);
end;

procedure TE2EFibreLocalTests.TestRun_ManagedValue_MainThreadNoFibres_FinalisedOnceAtExit;
begin
  { no Async.Fibers: runtime.context is linked in by the generated code's
    reference to _CtxAttachRoot alone }
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  if not FibresRunFibreLocal() then begin Ignore('fibre-local threadvars: this host backend does not run them'); Exit; end;
  AssertRunsOnAll(
    '''
    program tvprobe;
    type TNoisy = class destructor Destroy; override; end;
    var Freed: Int;
    destructor TNoisy.Destroy; begin Freed := Freed + 1; WriteLn('freed ', Freed) end;
    threadvar C: TNoisy;
    procedure Make; begin C := TNoisy.Create() end;
    begin Make(); WriteLn('end') end.
    ''', 'end' + LE + 'freed 1' + LE, 0);
end;

const
  SrcReleasedAtFibreExit =
    '''
    program fibrefree;
    uses async.fibers;
    type TNoisy = class destructor Destroy; override; end;
    var Freed: Int;
    destructor TNoisy.Destroy; begin Freed := Freed + 1 end;
    threadvar C: TNoisy; S: string;
    procedure Work(AArg: Pointer);
    begin
      C := TNoisy.Create();
      S := 'v' + IntToStr(Int(AArg));
      FiberYield();
      if S <> 'v' + IntToStr(Int(AArg)) then WriteLn('bad');
    end;
    var I: Int; T: TFiberTask;
    begin
      for I := 1 to 4 do T := SpawnFiber(@Work, Pointer(I));
      RunScheduler();
      WriteLn('freed ', Freed, ' main ', C = nil);
    end.
    ''';

procedure TE2EFibreLocalTests.TestRun_ManagedValue_ReleasedOnceAtFibreExit;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  if not FibresRunFibreLocal() then begin Ignore('fibre-local threadvars: this host backend does not run them'); Exit; end;
  AssertRTLRunsOnOne(beNative, 'fibrefree', SrcReleasedAtFibreExit,
    'freed 4 main True' + LE, 0);
end;

const
  SameFibA = '''
    unit sntfa;
    interface
    threadvar Cnt: Int32 = 10; Tag: string;
    procedure BumpA;
    implementation
    procedure BumpA; begin Cnt := Cnt + 1; Tag := Tag + 'a' end;
    end.
    ''';
  SameFibB = '''
    unit sntfb;
    interface
    threadvar Cnt: Int32 = 20; Tag: string;
    procedure BumpB;
    implementation
    procedure BumpB; begin Cnt := Cnt + 2; Tag := Tag + 'b' end;
    end.
    ''';
  SameNatA = '''
    unit sntna;
    interface
    threadvar [NativeTLS] Cnt: Int32 = 10;
    procedure BumpA;
    implementation
    procedure BumpA; begin Cnt := Cnt + 1 end;
    end.
    ''';
  SameNatB = '''
    unit sntnb;
    interface
    threadvar [NativeTLS] Cnt: Int32 = 20;
    procedure BumpB;
    implementation
    procedure BumpB; begin Cnt := Cnt + 2 end;
    end.
    ''';
  SameMixB = '''
    unit sntmb;
    interface
    threadvar [NativeTLS] Cnt: Int32 = 20;
    procedure BumpB;
    implementation
    procedure BumpB; begin Cnt := Cnt + 2 end;
    end.
    ''';
  SameFibProg = '''
    program sntprog;
    uses sntfa, sntfb;
    begin
      WriteLn(sntfa.Cnt, ' ', sntfb.Cnt);
      sntfa.Cnt := 1; sntfb.Cnt := 2;
      WriteLn(sntfa.Cnt, ' ', sntfb.Cnt);
      BumpA(); BumpB(); BumpB();
      WriteLn(sntfa.Cnt, ' ', sntfb.Cnt, ' ', sntfa.Tag, ' ', sntfb.Tag);
    end.
    ''';
  SameFibExpect = '10 20' + LE + '1 2' + LE + '2 6 a bb' + LE;
  SameNatProg = '''
    program sntprog;
    uses sntna, sntnb;
    begin
      WriteLn(sntna.Cnt, ' ', sntnb.Cnt);
      sntna.Cnt := 1; sntnb.Cnt := 2;
      WriteLn(sntna.Cnt, ' ', sntnb.Cnt);
      BumpA(); BumpB(); BumpB();
      WriteLn(sntna.Cnt, ' ', sntnb.Cnt);
    end.
    ''';
  SameNatExpect = '10 20' + LE + '1 2' + LE + '2 6' + LE;
  SameMixProg = '''
    program sntprog;
    uses sntfa, sntmb;
    begin
      WriteLn(sntfa.Cnt, ' ', sntmb.Cnt);
      sntfa.Cnt := 1; sntmb.Cnt := 2;
      WriteLn(sntfa.Cnt, ' ', sntmb.Cnt);
      BumpA(); BumpB(); BumpB();
      WriteLn(sntfa.Cnt, ' ', sntmb.Cnt, ' ', sntfa.Tag);
    end.
    ''';
  SameMixExpect = '10 20' + LE + '1 2' + LE + '2 6 a' + LE;
  SameUnitInProg = '''
    unit sntpu;
    interface
    threadvar Cnt: Int32 = 10;
    procedure BumpU;
    implementation
    procedure BumpU; begin Cnt := Cnt + 1 end;
    end.
    ''';
  SameProgOwn = '''
    program sntprog;
    uses sntpu;
    threadvar Cnt: Int32 = 20;
    begin
      WriteLn(sntpu.Cnt, ' ', Cnt);
      sntpu.Cnt := 1; Cnt := 2;
      WriteLn(sntpu.Cnt, ' ', Cnt);
      BumpU();
      WriteLn(sntpu.Cnt, ' ', Cnt);
    end.
    ''';
  SameProgExpect = '10 20' + LE + '1 2' + LE + '2 2' + LE;

procedure TE2EFibreLocalTests.TestRun_SameNamedThreadVars_FibreLocalPair_SeparateStorage;
var
  Output: string;
  RCode: Int;
begin
  { two units each declare a fibre-local threadvar of the same bare name: a
    qualified reference reaches the declaring unit's own slot, built cold and
    then from the cached objects }
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertTrue('cold: ' + Output,
    CompileAndRunWithUnits(SameFibA, SameFibB, SameFibProg, Output, RCode));
  AssertEquals('exit code', 0, RCode);
  AssertEquals('stdout', SameFibExpect, Output);
  AssertTrue('warm: ' + Output, CompileAndRunInScratch(SameFibProg, Output, RCode));
  AssertEquals('warm stdout', SameFibExpect, Output);
end;

procedure TE2EFibreLocalTests.TestRun_SameNamedThreadVars_NativeTLSPair_SeparateStorage;
var
  Output: string;
  RCode: Int;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertTrue('cold: ' + Output,
    CompileAndRunWithUnits(SameNatA, SameNatB, SameNatProg, Output, RCode));
  AssertEquals('exit code', 0, RCode);
  AssertEquals('stdout', SameNatExpect, Output);
  AssertTrue('warm: ' + Output, CompileAndRunInScratch(SameNatProg, Output, RCode));
  AssertEquals('warm stdout', SameNatExpect, Output);
end;

procedure TE2EFibreLocalTests.TestRun_SameNamedThreadVars_MixedPair_SeparateStorage;
var
  Output: string;
  RCode: Int;
begin
  { one fibre-local, one [NativeTLS], same bare name }
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertTrue('cold: ' + Output,
    CompileAndRunWithUnits(SameFibA, SameMixB, SameMixProg, Output, RCode));
  AssertEquals('exit code', 0, RCode);
  AssertEquals('stdout', SameMixExpect, Output);
  AssertTrue('warm: ' + Output, CompileAndRunInScratch(SameMixProg, Output, RCode));
  AssertEquals('warm stdout', SameMixExpect, Output);
end;

procedure TE2EFibreLocalTests.TestRun_SameNamedThreadVar_UnitAndProgram_SeparateStorage;
var
  Output: string;
  RCode: Int;
begin
  if not ToolchainAvailable() then begin Ignore('toolchain unavailable'); Exit; end;
  AssertTrue('cold: ' + Output,
    CompileAndRunWithUnitNative('sntpu', SameUnitInProg, SameProgOwn, Output, RCode));
  AssertEquals('exit code', 0, RCode);
  AssertEquals('stdout', SameProgExpect, Output);
  AssertTrue('warm: ' + Output, CompileAndRunInScratch(SameProgOwn, Output, RCode));
  AssertEquals('warm stdout', SameProgExpect, Output);
end;

initialization
  RegisterTest(TE2EFibreLocalTests);

end.
