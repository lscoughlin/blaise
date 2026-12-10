{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit cp.test.opdf.fibrelocal;

{ OPDF output for fibre-local threadvars (docs/runtime-abi.adoc, "How pdr
  resolves a fibre-local variable"; opdebugger docs/opdf-specification.adoc,
  recGlobalVarEx (26), recFibreTable (27), LocationExpr 6).

  TOpdfFibreLocalTests drives the emitter and checks its assembly text:
    - a fibre-local threadvar (not [NativeTLS]) is one recGlobalVarEx of
      location kind 6 and no recGlobalVar, on x86-64 (its own symbol in
      .tdata/.tbss) and on arm64 Mach-O (the _ts_<sym> storage label, never
      the TLV descriptor);
    - a [NativeTLS] threadvar keeps its old record on x86-64 and has none on
      arm64; an ordinary global is unchanged;
    - the table locator is written by the program object when the fibre
      table unit is linked, names the switch leaf only when its unit is
      linked, and is absent otherwise;
    - a unit's own OPDF references only symbols its own object defines.

  TOpdfFibreLocalE2ETests builds a program with --debug-opdf and reads the
  emitted records back out of the linked binary, where the linker has
  resolved the addresses. }

interface

uses
  Classes, SysUtils, process, streams, blaise.testing,
  uLexer, uParser, uAST, uSemantic, uSymbolTable, uDebugOPDF,
  blaise.codegen.native, blaise.codegen.target, cp.test.harness,
  cp.test.e2e.base, uStrCompat;

type
  TOpdfFibreLocalTests = class(TTestCase)
  private
    function Emit(const ASrc: string; AArch: Byte; ADarwin: Boolean;
      const ALinked: array of string): string;
    function Has(const AText, AFragment: string): Boolean;
    { OPDF of unit AUnitSrc (unit mode) plus the program's, for ATarget:
      the .quad symbols they reference that the generated assembly never
      defines, one per line ('' = all resolve); AUnitOpdf receives the
      unit's own section text. }
    function UnitUndefinedSyms(const AUnitSrc, AProgSrc, ATarget: string;
      out AUnitOpdf: string): string;
  published
    procedure TestX86_FibreLocal_RecordKind6;
    procedure TestX86_FibreLocal_NoGlobalVarRecord;
    procedure TestX86_FibreLocal_RecordSize;
    procedure TestArm64_FibreLocal_RecordKind6_StorageLabel;
    procedure TestArm64_FibreLocal_NoGlobalVarRecord;
    procedure TestX86_NativeTls_KeepsGlobalVarRecord;
    procedure TestArm64_NativeTls_HasNoRecord;
    procedure TestX86_OrdinaryGlobal_Unchanged;
    procedure TestArm64_OrdinaryGlobal_Unchanged;
    procedure TestFormatVersion_StaysTwo;
    procedure TestLocator_X86_FourAddresses;
    procedure TestLocator_Arm64_MachOSymbols;
    procedure TestLocator_SwitchLeafAbsent_WithoutItsUnit;
    procedure TestLocator_AbsentWithoutFibreTable;
    procedure TestLocator_WrittenOncePerProgram;
    procedure TestUnit_X86_FibreLocalSymbolsDefined;
    procedure TestUnit_Arm64_FibreLocalSymbolsDefined;
    procedure TestUnit_NoLocatorInUnitOpdf;
  end;

  TOpdfFibreLocalE2ETests = class(TE2ETestCase)
  protected
    procedure SetUp; override;
  private
    function  BlaisePath(): string;
    function  RunTool(const AExe: string; const AArgs: array of string;
      out AOut: string): Int;
    function  ReadAll(const AFile: string): string;
    function  U64At(const AData: string; APos: Int): Int64;
    { The position of the NameLen field of a recGlobalVarEx for AName in
      AData (-1 when there is none).  The match is verified: the kind byte 6
      precedes the 8-byte LocationData and RecType 26 starts the record. }
    function  FindVarEx(const AData, AName: string): Int;
    { True when AData holds a plain recGlobalVar (type 2) for AName: its
      5-byte header, 4-byte TypeID and 8-byte address precede NameLen. }
    function  HasPlainGlobalVar(const AData, AName: string): Boolean;
    { The position of the first address of the table locator (-1: none). }
    function  FindLocator(const AData: string): Int;
    function  BuildWithOpdf(const ADirName, ASrc: string;
      out ABin: string): Boolean;
  published
    procedure TestE2E_FibreLocalRecordsReadBack;
    procedure TestE2E_NoFibreRuntime_NoLocator;
  end;

implementation

const
  SrcFibre = '''
    program P;
    threadvar Cnt: Int32;
    begin Cnt := 1 end.
    ''';
  SrcNative = '''
    program P;
    threadvar [NativeTLS] Nat: Int32;
    begin Nat := 1 end.
    ''';
  SrcMixed = '''
    program P;
    threadvar
      Cnt: Int32;
      [NativeTLS] Nat: Int32;
    var
      Plain: Int32;
    begin Cnt := 1; Nat := 2; Plain := 3 end.
    ''';
  SrcPlain = '''
    program P;
    var Plain: Int32;
    begin Plain := 3 end.
    ''';

  FibreTableUnit = 'runtime.fibretable';
  SwitchUnit = 'async.fibers.context';

  { a unit with a fibre-local and a native threadvar and a plain global of
    its own, and a program that uses it }
  TlsUnitSrc = '''
    unit TlsUnit;
    interface
    threadvar
      GFib: Int64;
      [NativeTLS] GNat: Int64;
    var
      GPlain: Int64;
    procedure Touch();
    implementation
    procedure Touch();
    begin
      GFib := 1;
      GNat := 2;
      GPlain := 3;
    end;
    end.
    ''';
  TlsProgSrc = '''
    program P;
    uses TlsUnit;
    begin
      Touch();
    end.
    ''';

function TOpdfFibreLocalTests.Emit(const ASrc: string; AArch: Byte;
  ADarwin: Boolean; const ALinked: array of string): string;
var
  L:  TLexer;
  P:  TParser;
  Pr: TProgram;
  A:  TSemanticAnalyser;
  E:  TOPDFEmitter;
  I:  Int;
begin
  L  := TLexer.Create(ASrc);
  P  := TParser.Create(L);
  Pr := P.Parse();
  A  := TSemanticAnalyser.Create();
  try
    A.Analyse(Pr);
    E := TOPDFEmitter.Create(Pr, 'test.pas');
    try
      E.TargetArch := AArch;
      E.DarwinSymbols := ADarwin;
      for I := 0 to High(ALinked) do
        E.NoteLinkedUnit(ALinked[I]);
      Result := E.GetOutput();
    finally
      E.Free();
    end;
  finally
    A.Free();
    Pr.Free();
    P.Free();
    L.Free();
  end;
end;

function TOpdfFibreLocalTests.Has(const AText, AFragment: string): Boolean;
begin
  Result := Pos(AFragment, AText) >= 0;
end;

function TOpdfFibreLocalTests.UnitUndefinedSyms(const AUnitSrc, AProgSrc,
  ATarget: string; out AUnitOpdf: string): string;
var
  U: TUnit;
  Pr: TProgram;
  A: TSemanticAnalyser;
  CG: TCodeGenNative;
  EP, EU: TOPDFEmitter;
  Tgt: TTargetDesc;
  AsmText, Line, Sym: string;
  Lines: TStringList;
  I, Sp: Int;
  Lx: TLexer;
  Ps: TParser;
begin
  Result := '';
  if not ParseTargetName(ATarget, Tgt) then
    raise Exception.Create('unknown target ' + ATarget);
  Lx := TLexer.Create(AUnitSrc);
  Ps := TParser.Create(Lx);
  try
    U := Ps.ParseUnit();
  finally
    Ps.Free();
    Lx.Free();
  end;
  Lx := TLexer.Create(AProgSrc);
  Ps := TParser.Create(Lx);
  try
    Pr := Ps.Parse();
  finally
    Ps.Free();
    Lx.Free();
  end;
  Lines := TStringList.Create();
  A := TSemanticAnalyser.Create();
  try
    A.AnalyseUnitForExport(U);
    A.Analyse(Pr);
    CG := TCodeGenNative.Create();
    try
      CG.SetTarget(Tgt);
      CG.SetSymbolTable(Pr.SymbolTable);
      CG.SetOpdfMode(True);
      CG.AppendUnit(U);
      CG.AppendProgram(Pr);
      AsmText := CG.GetOutput();
      EU := TOPDFEmitter.CreateForUnit(U, Pr.SymbolTable, 'u.pas');
      EP := TOPDFEmitter.Create(Pr, 'p.pas');
      try
        if Tgt.CPU = cpuArm64 then
        begin
          EU.TargetArch := 4;
          EP.TargetArch := 4;
        end;
        EU.DarwinSymbols := Tgt.OS = osMacOS;
        EP.DarwinSymbols := Tgt.OS = osMacOS;
        EU.SetFacts(CG.GetDebugFacts());
        EP.SetFacts(CG.GetDebugFacts());
        AUnitOpdf := EU.GetOutput();
        Lines.Text := AUnitOpdf + LineEnding + EP.GetOutput();
      finally
        EU.Free();
        EP.Free();
      end;
    finally
      CG.Free();
    end;
    for I := 0 to Lines.Count - 1 do
    begin
      Line := Trim(Lines[I]);
      if Copy(Line, 0, 6) <> '.quad ' then Continue;
      Sym := Trim(Copy(Line, 6, Length(Line) - 6));
      Sp := Pos(' ', Sym);
      if Sp >= 0 then
        Sym := Copy(Sym, 0, Sp);
      { numeric payloads and assembler-local labels are not linker symbols;
        the recRuntimeHelper routines live in the RTL's own objects }
      if (Sym = '') or ((StrAt(Sym, 0) >= 48) and (StrAt(Sym, 0) <= 57)) or
         (Copy(Sym, 0, 2) = '.L') or
         (Pos('_StringRelease', Sym) >= 0) or
         (Pos('_DynArrayRelease', Sym) >= 0) or
         (Sym = '_Raise') or (Sym = '__Raise') or
         (Sym = '_RuntimeError') or (Sym = '__RuntimeError') then
        Continue;
      if Pos(LineEnding + Sym + ':', AsmText) < 0 then
        Result := Result + Sym + LineEnding;
    end;
  finally
    A.Free();
    Lines.Free();
    Pr.Free();
    U.Free();
  end;
end;

{ ---- the variable record ------------------------------------------------- }

procedure TOpdfFibreLocalTests.TestX86_FibreLocal_RecordKind6;
var
  O: string;
begin
  O := Emit(SrcFibre, 2, False, []);
  AssertTrue('recGlobalVarEx comment',
    Has(O, '# recGlobalVarEx (fibre-local): Cnt'));
  AssertTrue('RecType 26', Has(O, '.byte 26  # RecType'));
  AssertTrue('LocationExpr 6', Has(O, '.byte 6  # LocationExpr (fibre-local)'));
  { the variable's own symbol in .tdata/.tbss: the template address }
  AssertTrue('LocationData is the variable symbol, 8 bytes',
    Has(O, '.quad Cnt  # LocationData (linker-resolved TLS template address)'));
end;

procedure TOpdfFibreLocalTests.TestX86_FibreLocal_NoGlobalVarRecord;
var
  O: string;
begin
  O := Emit(SrcFibre, 2, False, []);
  AssertFalse('no recGlobalVar for the fibre-local variable',
    Has(O, '# recGlobalVar: Cnt'));
  AssertFalse('no plain Address quad for it',
    Has(O, '.quad Cnt  # Address (linker-resolved)'));
end;

procedure TOpdfFibreLocalTests.TestX86_FibreLocal_RecordSize;
var
  O: string;
begin
  { TypeID 4 + LocationExpr 1 + LocationData 8 + NameLen 2 + the name }
  O := Emit(SrcFibre, 2, False, []);
  AssertTrue('RecSize = 15 + len("Cnt")', Has(O, '.4byte 18  # RecSize'));
end;

procedure TOpdfFibreLocalTests.TestArm64_FibreLocal_RecordKind6_StorageLabel;
var
  O: string;
begin
  O := Emit(SrcFibre, 4, True, []);
  AssertTrue('RecType 26', Has(O, '.byte 26  # RecType'));
  AssertTrue('LocationExpr 6', Has(O, '.byte 6  # LocationExpr (fibre-local)'));
  { the _ts_<sym> storage label (never DarwinSym'd), not the TLV
    descriptor _tv_<sym> }
  AssertTrue('LocationData is the _ts_ storage label',
    Has(O, '.quad _ts_Cnt  # LocationData (linker-resolved TLS template address)'));
  AssertFalse('never the descriptor', Has(O, '_tv_Cnt'));
end;

procedure TOpdfFibreLocalTests.TestArm64_FibreLocal_NoGlobalVarRecord;
var
  O: string;
begin
  O := Emit(SrcFibre, 4, True, []);
  AssertFalse('no recGlobalVar', Has(O, '# recGlobalVar: Cnt'));
  AssertFalse('no _g_ address', Has(O, '_g_Cnt'));
end;

procedure TOpdfFibreLocalTests.TestX86_NativeTls_KeepsGlobalVarRecord;
var
  O: string;
begin
  O := Emit(SrcNative, 2, False, []);
  AssertTrue('old recGlobalVar', Has(O, '# recGlobalVar: Nat'));
  AssertTrue('old address quad', Has(O, '.quad Nat  # Address (linker-resolved)'));
  AssertFalse('no kind-6 record', Has(O, 'recGlobalVarEx'));
  AssertFalse('no RecType 26', Has(O, '.byte 26  # RecType'));
end;

procedure TOpdfFibreLocalTests.TestArm64_NativeTls_HasNoRecord;
var
  O: string;
begin
  O := Emit(SrcNative, 4, True, []);
  AssertFalse('no recGlobalVar', Has(O, '# recGlobalVar: Nat'));
  AssertFalse('no recGlobalVarEx', Has(O, 'recGlobalVarEx'));
end;

procedure TOpdfFibreLocalTests.TestX86_OrdinaryGlobal_Unchanged;
var
  O: string;
begin
  O := Emit(SrcMixed, 2, False, []);
  AssertTrue('Plain keeps recGlobalVar', Has(O, '# recGlobalVar: Plain'));
  AssertTrue('Plain keeps its address quad',
    Has(O, '.quad Plain  # Address (linker-resolved)'));
  AssertTrue('Nat keeps recGlobalVar', Has(O, '# recGlobalVar: Nat'));
  AssertTrue('Cnt is kind 6', Has(O, '# recGlobalVarEx (fibre-local): Cnt'));
  AssertFalse('Plain is not kind 6',
    Has(O, '# recGlobalVarEx (fibre-local): Plain'));
end;

procedure TOpdfFibreLocalTests.TestArm64_OrdinaryGlobal_Unchanged;
var
  O: string;
begin
  O := Emit(SrcMixed, 4, True, []);
  AssertTrue('Plain keeps recGlobalVar', Has(O, '# recGlobalVar: Plain'));
  AssertTrue('Plain keeps its _g_ quad',
    Has(O, '.quad _g_Plain  # Address (linker-resolved)'));
  AssertTrue('Cnt is kind 6', Has(O, '# recGlobalVarEx (fibre-local): Cnt'));
  AssertFalse('Nat has no record', Has(O, '# recGlobalVar: Nat'));
end;

procedure TOpdfFibreLocalTests.TestFormatVersion_StaysTwo;
var
  O: string;
begin
  O := Emit(SrcFibre, 2, False, [FibreTableUnit, SwitchUnit]);
  AssertTrue('version 2', Has(O, '.2byte 2                        # Version'));
end;

{ ---- the table locator --------------------------------------------------- }

procedure TOpdfFibreLocalTests.TestLocator_X86_FourAddresses;
var
  O: string;
begin
  O := Emit(SrcFibre, 2, False, [FibreTableUnit, SwitchUnit]);
  AssertTrue('RecType 27', Has(O, '.byte 27  # RecType'));
  AssertTrue('RecSize 33', Has(O, '.4byte 33  # RecSize'));
  AssertTrue('LocatorVersion 1', Has(O, '.byte 1  # LocatorVersion'));
  AssertTrue('fibre table', Has(O, '.quad g_fibre_table  # FibreTableAddr'));
  AssertTrue('thread table', Has(O, '.quad g_thread_table  # ThreadTableAddr'));
  AssertTrue('switch leaf', Has(O, '.quad _FiberSwap  # SwitchRoutineAddr'));
  AssertTrue('template start',
    Has(O, '.quad __tls_template_start  # TlsTemplateAddr'));
end;

procedure TOpdfFibreLocalTests.TestLocator_Arm64_MachOSymbols;
var
  O: string;
begin
  { arm64 names a global '_g_' + name (bare for an RTL unit), so the two
    headers are _g_g_fibre_table / _g_g_thread_table; the leaf and the
    linker-defined template start take the platform underscore }
  O := Emit(SrcFibre, 4, True, [FibreTableUnit, SwitchUnit]);
  AssertTrue('RecType 27', Has(O, '.byte 27  # RecType'));
  AssertTrue('fibre table', Has(O, '.quad _g_g_fibre_table  # FibreTableAddr'));
  AssertTrue('thread table', Has(O, '.quad _g_g_thread_table  # ThreadTableAddr'));
  AssertTrue('switch leaf', Has(O, '.quad __FiberSwap  # SwitchRoutineAddr'));
  AssertTrue('template start',
    Has(O, '.quad ___tls_template_start  # TlsTemplateAddr'));
end;

procedure TOpdfFibreLocalTests.TestLocator_SwitchLeafAbsent_WithoutItsUnit;
var
  O: string;
begin
  O := Emit(SrcFibre, 2, False, [FibreTableUnit]);
  AssertTrue('locator present', Has(O, '.byte 27  # RecType'));
  AssertTrue('switch routine is 0', Has(O, '.quad 0  # SwitchRoutineAddr'));
  AssertFalse('no _FiberSwap reference', Has(O, '_FiberSwap'));
end;

procedure TOpdfFibreLocalTests.TestLocator_AbsentWithoutFibreTable;
var
  O: string;
begin
  { a program that links no fibre runtime references no table symbol }
  O := Emit(SrcFibre, 2, False, []);
  AssertFalse('no recFibreTable record', Has(O, 'recFibreTable'));
  AssertFalse('no RecType 27', Has(O, '.byte 27  # RecType'));
  AssertFalse('no table symbol', Has(O, 'g_fibre_table'));
  O := Emit(SrcPlain, 2, False, [SwitchUnit]);
  AssertFalse('the switch unit alone does not write it',
    Has(O, 'recFibreTable'));
  { the variable record does not depend on the locator }
  O := Emit(SrcFibre, 2, False, []);
  AssertTrue('kind 6 record still written',
    Has(O, '# recGlobalVarEx (fibre-local): Cnt'));
end;

procedure TOpdfFibreLocalTests.TestLocator_WrittenOncePerProgram;
var
  O, Rest: string;
  P: Int;
begin
  O := Emit(SrcMixed, 2, False,
    [FibreTableUnit, SwitchUnit, FibreTableUnit, 'RUNTIME.FIBRETABLE']);
  P := Pos('# recFibreTable', O);
  AssertTrue('one locator', P >= 0);
  Rest := Copy(O, P + 1, Length(O) - P - 1);
  AssertTrue('and only one', Pos('# recFibreTable', Rest) < 0);
end;

{ ---- unit mode ----------------------------------------------------------- }

procedure TOpdfFibreLocalTests.TestUnit_X86_FibreLocalSymbolsDefined;
var
  UOpdf: string;
begin
  { a unit's threadvar and global are unit-prefixed like every other
    global: the unit's OPDF must name the prefixed label its own object
    defines (the bare name was an undefined symbol) }
  AssertEquals('every OPDF symbol is defined', '',
    UnitUndefinedSyms(TlsUnitSrc, TlsProgSrc, TargetX86_64, UOpdf));
  AssertTrue('GFib is kind 6 in the unit OPDF',
    Has(UOpdf, '# recGlobalVarEx (fibre-local): GFib'));
  AssertTrue('GPlain keeps recGlobalVar',
    Has(UOpdf, '# recGlobalVar: GPlain'));
  AssertTrue('GNat keeps recGlobalVar on x86-64',
    Has(UOpdf, '# recGlobalVar: GNat'));
  AssertTrue('prefixed symbol',
    Has(UOpdf, '.quad ' + MangleUnitPrefix('TlsUnit') + 'GFib  #'));
end;

procedure TOpdfFibreLocalTests.TestUnit_Arm64_FibreLocalSymbolsDefined;
var
  UOpdf: string;
begin
  AssertEquals('every OPDF symbol is defined', '',
    UnitUndefinedSyms(TlsUnitSrc, TlsProgSrc, TargetArm64, UOpdf));
  AssertTrue('GFib is kind 6 in the unit OPDF',
    Has(UOpdf, '# recGlobalVarEx (fibre-local): GFib'));
  AssertTrue('the _ts_ storage label, prefixed',
    Has(UOpdf, '.quad _ts_' + MangleUnitPrefix('TlsUnit') + 'GFib  #'));
  AssertFalse('GNat has no record on arm64', Has(UOpdf, 'GNat'));
end;

procedure TOpdfFibreLocalTests.TestUnit_NoLocatorInUnitOpdf;
var
  UOpdf: string;
begin
  UnitUndefinedSyms(TlsUnitSrc, TlsProgSrc, TargetX86_64, UOpdf);
  AssertFalse('the locator belongs to the program object',
    Has(UOpdf, 'recFibreTable'));
end;

{ ---- end to end: read the records back out of a linked binary ------------ }

procedure TOpdfFibreLocalE2ETests.SetUp;
begin
  inherited SetUp();
  { one scratch directory per test: no unit or object of another test is
    ever on the path }
  SetUpScratch('compiler/target/test-e2e-opdf-fibrelocal/' + TestName);
end;

function TOpdfFibreLocalE2ETests.BlaisePath(): string;
var
  Root: string;
begin
  Root := GetEnvironmentVariable('BLAISE_PROJECT_ROOT');
  if Root <> '' then
    Result := IncludeTrailingPathDelimiter(Root) + 'compiler/target/blaise'
  else
    Result := ExtractFilePath(ParamStr(0)) + 'blaise';
end;

function TOpdfFibreLocalE2ETests.RunTool(const AExe: string;
  const AArgs: array of string; out AOut: string): Int;
var
  Proc:  TProcess;
  I:     Int;
  Chunk: string;
begin
  Proc := TProcess.Create(nil);
  try
    Proc.Executable := AExe;
    for I := 0 to High(AArgs) do
      Proc.Parameters.Add(AArgs[I]);
    Proc.Execute();
    AOut := '';
    repeat
      Chunk := Proc.ReadOutput();
      AOut := AOut + Chunk
    until (Chunk = '') and not Proc.Running;
    Proc.WaitOnExit();
    Result := Proc.ExitCode
  finally
    Proc.Free()
  end
end;

function TOpdfFibreLocalE2ETests.ReadAll(const AFile: string): string;
var
  FIn: TFileInputStream;
begin
  FIn := TFileInputStream.Create(AFile);
  try
    SetLength(Result, Int32(FIn.Size()));
    if Length(Result) > 0 then
      FIn.Read(PChar(Result), Length(Result));
  finally
    FIn.Free();
  end;
end;

function TOpdfFibreLocalE2ETests.U64At(const AData: string; APos: Int): Int64;
var
  I: Int;
begin
  Result := 0;
  for I := 7 downto 0 do
    Result := (Result shl 8) or Int64(StrAt(AData, APos + I));
end;

function TOpdfFibreLocalE2ETests.FindVarEx(const AData, AName: string): Int;
var
  Pat, Rest: string;
  Base, P: Int;
begin
  { NameLen (2 bytes, little endian) then the name }
  Pat := Chr(Length(AName)) + Chr(0) + AName;
  Result := -1;
  Base := 0;
  while Base < Length(AData) do
  begin
    Rest := Copy(AData, Base, Length(AData) - Base);
    P := Pos(Pat, Rest);
    if P < 0 then Exit;
    P := P + Base;
    { 8 bytes LocationData, the kind byte 6, 4 bytes TypeID, and before them
      the 5-byte record header, whose type is 26 }
    if (P >= 18) and (StrAt(AData, P - 9) = 6) and
       (StrAt(AData, P - 18) = 26) then
      Exit(P);
    Base := P + 1;
  end;
end;

function TOpdfFibreLocalE2ETests.HasPlainGlobalVar(const AData,
  AName: string): Boolean;
var
  Pat, Rest: string;
  Base, P: Int;
begin
  Result := False;
  Pat := Chr(Length(AName)) + Chr(0) + AName;
  Base := 0;
  while Base < Length(AData) do
  begin
    Rest := Copy(AData, Base, Length(AData) - Base);
    P := Pos(Pat, Rest);
    if P < 0 then Exit;
    P := P + Base;
    if (P >= 17) and (StrAt(AData, P - 17) = 2) and
       (StrAt(AData, P - 16) = 14 + Length(AName)) then
      Exit(True);
    Base := P + 1;
  end;
end;

function TOpdfFibreLocalE2ETests.FindLocator(const AData: string): Int;
begin
  { RecType 27, RecSize 33 (4 bytes), LocatorVersion 1; the addresses follow }
  Result := Pos(Chr(27) + Chr(33) + Chr(0) + Chr(0) + Chr(0) + Chr(1), AData);
  if Result >= 0 then
    Result := Result + 6;
end;

function TOpdfFibreLocalE2ETests.BuildWithOpdf(const ADirName, ASrc: string;
  out ABin: string): Boolean;
var
  Pas, Cache, Captured: string;
  Rc: Int;
begin
  Result := False;
  Pas := FScratch + '/' + ADirName + '.pas';
  ABin := FScratch + '/' + ADirName;
  Cache := FScratch + '/' + ADirName + '.units';
  WriteFile(Pas, ASrc);
  ForceDirectories(Cache);
  Rc := RunTool(BlaisePath(), ['--source', Pas, '--output', ABin,
                  '--backend', 'native', '--debug-opdf',
                  '--unit-cache', Cache], Captured);
  AssertEquals('blaise --debug-opdf exit code (out: ' + Captured + ')', 0, Rc);
  AssertTrue('binary exists', FileExists(ABin));
  Result := True;
end;

procedure TOpdfFibreLocalE2ETests.TestE2E_FibreLocalRecordsReadBack;
const
  Src =
    '''
    program FibreOpdf;
    uses async.fibers.context;
    threadvar
      GAlpha: Int64;
      GBeta: Int32;
      [NativeTLS] GNat: Int32;
    begin
      GAlpha := 1;
      GBeta := 2;
      GNat := 3;
      WriteLn(GAlpha + GBeta + GNat)
    end.
    ''';
var
  Bin, Data, Captured: string;
  Loc, PA, PB, PN: Int;
  Fibre, Thread, Switch, Tls, OffA, OffB: Int64;
begin
  if not ToolchainAvailable() then
  begin
    Fail('toolchain missing — compiler or RTL not found');
    Exit
  end;
  if not BuildWithOpdf('opdf_fibrelocal_e2e', Src, Bin) then Exit;
  AssertEquals('program exit code', 0, RunTool(Bin, [], Captured));
  AssertEquals('program output', '6' + #10, Captured);

  Data := ReadAll(Bin);

  { the table locator: version 1, and the four addresses, linker-resolved }
  Loc := FindLocator(Data);
  AssertTrue('the table locator is in the binary', Loc >= 0);
  Fibre  := U64At(Data, Loc);
  Thread := U64At(Data, Loc + 8);
  Switch := U64At(Data, Loc + 16);
  Tls    := U64At(Data, Loc + 24);
  AssertTrue('fibre table address resolved', Fibre <> 0);
  AssertTrue('thread table address resolved', Thread <> 0);
  AssertTrue('the two tables are different symbols', Fibre <> Thread);
  AssertTrue('switch routine address resolved', Switch <> 0);
  AssertTrue('TLS template start resolved', Tls <> 0);

  { the two fibre-local variables: kind 6, an address inside the template }
  PA := FindVarEx(Data, 'GAlpha');
  PB := FindVarEx(Data, 'GBeta');
  AssertTrue('GAlpha is a kind-6 recGlobalVarEx', PA >= 0);
  AssertTrue('GBeta is a kind-6 recGlobalVarEx', PB >= 0);
  OffA := U64At(Data, PA - 8) - Tls;
  OffB := U64At(Data, PB - 8) - Tls;
  AssertTrue('GAlpha lies in the template', (OffA >= 0) and (OffA < 64));
  AssertTrue('GBeta lies in the template', (OffB >= 0) and (OffB < 64));
  AssertTrue('different variables, different offsets', OffA <> OffB);
  { the Int64 is 8 bytes and the Int32 4: neither overlaps the other }
  AssertTrue('the slots do not overlap',
    ((OffA + 8) <= OffB) or ((OffB + 4) <= OffA));
  { and no plain recGlobalVar for either }
  AssertFalse('GAlpha has no recGlobalVar', HasPlainGlobalVar(Data, 'GAlpha'));
  AssertFalse('GBeta has no recGlobalVar', HasPlainGlobalVar(Data, 'GBeta'));

  { [NativeTLS]: the old record on x86-64, none on arm64 }
  PN := Pos(Chr(4) + Chr(0) + 'GNat', Data);
  if HostTarget().CPU = cpuArm64 then
    AssertTrue('no record for a [NativeTLS] threadvar on arm64', PN < 0)
  else
  begin
    AssertTrue('[NativeTLS] threadvar keeps its recGlobalVar',
      HasPlainGlobalVar(Data, 'GNat'));
    AssertTrue('and has no kind-6 record', FindVarEx(Data, 'GNat') < 0);
  end;
end;

procedure TOpdfFibreLocalE2ETests.TestE2E_NoFibreRuntime_NoLocator;
const
  Src =
    '''
    program NoFibreOpdf;
    threadvar GOnly: Int32;
    begin
      GOnly := 5;
      WriteLn(GOnly)
    end.
    ''';
var
  Bin, Data, Captured: string;
begin
  if not ToolchainAvailable() then
  begin
    Fail('toolchain missing — compiler or RTL not found');
    Exit
  end;
  if not BuildWithOpdf('opdf_nofibre_e2e', Src, Bin) then Exit;
  AssertEquals('program exit code', 0, RunTool(Bin, [], Captured));
  AssertEquals('program output', '5' + #10, Captured);
  Data := ReadAll(Bin);
  { the variable record does not depend on the fibre runtime ... }
  AssertTrue('GOnly is a kind-6 recGlobalVarEx', FindVarEx(Data, 'GOnly') >= 0);
  { ... the locator does: no fibre table is linked, so none is written }
  AssertTrue('no table locator', FindLocator(Data) < 0);
end;

initialization
  RegisterTest(TOpdfFibreLocalTests);
  RegisterTest(TOpdfFibreLocalE2ETests);

end.
