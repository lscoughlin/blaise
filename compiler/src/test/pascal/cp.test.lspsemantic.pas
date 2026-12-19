{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit cp.test.lspsemantic;

interface

uses
  blaise.testing,
  uLexer, uParser, uAST, uSymbolTable, uSemantic, uToolingFacts,
  SysUtils, Classes, Generics.Collections;

type
  TLspSemanticTests = class(TTestCase)
  private
    function ParseUnitSrc(const ASrc, AFileName: string): TUnit;
    function ParseProgSrc(const ASrc, AFileName: string): TProgram;
    function FindDecl(AFacts: TToolingFacts; AKind: TToolingDeclKind;
      const AOwnerName, AName: string; AIsIntf: Boolean;
      out ADecl: TToolingDecl): Boolean;
    function FindDeclAnySection(AFacts: TToolingFacts; AKind: TToolingDeclKind;
      const AOwnerName, AName: string; out ADecl: TToolingDecl): Boolean;
  published
    procedure TestToolingFacts_CompleteUnitAndKeyStability;
    procedure TestToolingFacts_MultiRoutineErrorResilience;
    procedure TestToolingFacts_MissingUnitHint;
    procedure TestToolingFacts_ProgramStatementErrorRecovery;
    procedure TestToolingFacts_GenericXrefNormalization;
  end;

implementation

function TLspSemanticTests.ParseUnitSrc(const ASrc, AFileName: string): TUnit;
var
  L: TLexer;
  P: TParser;
begin
  L := TLexer.Create(ASrc, AFileName);
  P := TParser.Create(L);
  try
    Result := P.ParseUnit();
  finally
    P.Free();
    L.Free();
  end;
end;

function TLspSemanticTests.ParseProgSrc(const ASrc, AFileName: string): TProgram;
var
  L: TLexer;
  P: TParser;
begin
  L := TLexer.Create(ASrc, AFileName);
  P := TParser.Create(L);
  try
    Result := P.Parse();
  finally
    P.Free();
    L.Free();
  end;
end;

function TLspSemanticTests.FindDecl(AFacts: TToolingFacts; AKind: TToolingDeclKind;
  const AOwnerName, AName: string; AIsIntf: Boolean;
  out ADecl: TToolingDecl): Boolean;
var
  I: Int;
  D: TToolingDecl;
begin
  Result := False;
  for I := 0 to AFacts.Decls.Count - 1 do
  begin
    D := AFacts.Decls.Get(I);
    if (D.Kind = AKind) and
       SameText(D.OwnerName, AOwnerName) and
       SameText(D.Name, AName) and
       (D.IsInterfaceSection = AIsIntf) then
    begin
      ADecl := D;
      Result := True;
      Exit;
    end;
  end;
end;

function TLspSemanticTests.FindDeclAnySection(AFacts: TToolingFacts; AKind: TToolingDeclKind;
  const AOwnerName, AName: string; out ADecl: TToolingDecl): Boolean;
var
  I: Int;
  D: TToolingDecl;
begin
  Result := False;
  for I := 0 to AFacts.Decls.Count - 1 do
  begin
    D := AFacts.Decls.Get(I);
    if (D.Kind = AKind) and
       SameText(D.OwnerName, AOwnerName) and
       SameText(D.Name, AName) then
    begin
      ADecl := D;
      Result := True;
      Exit;
    end;
  end;
end;

procedure TLspSemanticTests.TestToolingFacts_CompleteUnitAndKeyStability;
const
  UnitSrc =
    'unit DemoUnit;' + #10 +
    'interface' + #10 +
    'const' + #10 +
    '  MaxCount = 10;' + #10 +
    'type' + #10 +
    '  TColor = (cRed, cGreen, cBlue);' + #10 +
    '  TPoint = record' + #10 +
    '    X, Y: Int;' + #10 +
    '  end;' + #10 +
    '  TMyInt = Int;' + #10 +
    '  IGreeter = interface' + #10 +
    '    function Greet(const AName: string): string;' + #10 +
    '  end;' + #10 +
    '  TBase = class' + #10 +
    '  private' + #10 +
    '    FId: Int;' + #10 +
    '  public' + #10 +
    '    constructor Create(AId: Int);' + #10 +
    '    function Speak(): string; virtual;' + #10 +
    '    property Id: Int read FId;' + #10 +
    '  end;' + #10 +
    '  TDerived = class(TBase, IGreeter)' + #10 +
    '  private' + #10 +
    '    FTag: string;' + #10 +
    '  public' + #10 +
    '    constructor Create(AId: Int; const ATag: string);' + #10 +
    '    function Speak(): string; override;' + #10 +
    '    function Greet(const AName: string): string;' + #10 +
    '    function Calc(A: Int): Int; overload;' + #10 +
    '    function Calc(const A: string): Int; overload;' + #10 +
    '    property Tag: string read FTag write FTag;' + #10 +
    '  end;' + #10 +
    'var' + #10 +
    '  GlobalCounter: Int;' + #10 +
    'threadvar' + #10 +
    '  ThreadSlot: Int;' + #10 +
    'function TopAdd(A, B: Int): Int;' + #10 +
    'implementation' + #10 +
    'procedure HelperStep(AVal: Int);' + #10 +
    'begin' + #10 +
    '  GlobalCounter := AVal;' + #10 +
    'end;' + #10 +
    'constructor TBase.Create(AId: Int);' + #10 +
    'begin' + #10 +
    '  FId := AId;' + #10 +
    'end;' + #10 +
    'function TBase.Speak(): string;' + #10 +
    'begin' + #10 +
    '  Result := ''base'';' + #10 +
    'end;' + #10 +
    'constructor TDerived.Create(AId: Int; const ATag: string);' + #10 +
    'begin' + #10 +
    '  FId := AId;' + #10 +
    '  FTag := ATag;' + #10 +
    'end;' + #10 +
    'function TDerived.Speak(): string;' + #10 +
    'begin' + #10 +
    '  Result := FTag;' + #10 +
    'end;' + #10 +
    'function TDerived.Greet(const AName: string): string;' + #10 +
    'var' + #10 +
    '  Total: Int;' + #10 +
    'begin' + #10 +
    '  Total := TopAdd(FId, MaxCount) + Self.Calc(1) + Self.Calc(AName);' + #10 +
    '  HelperStep(Total);' + #10 +
    '  Result := Self.Speak();' + #10 +
    'end;' + #10 +
    'function TDerived.Calc(A: Int): Int;' + #10 +
    'begin' + #10 +
    '  Result := A + 1;' + #10 +
    'end;' + #10 +
    'function TDerived.Calc(const A: string): Int;' + #10 +
    'begin' + #10 +
    '  Result := Length(A);' + #10 +
    'end;' + #10 +
    'function TopAdd(A, B: Int): Int;' + #10 +
    'var' + #10 +
    '  Sum: Int;' + #10 +
    'begin' + #10 +
    '  Sum := A + B;' + #10 +
    '  HelperStep(Sum);' + #10 +
    '  Result := Sum;' + #10 +
    'end;' + #10 +
    'end.';
var
  U1, U2: TUnit;
  Sem1, Sem2: TSemanticAnalyser;
  Facts1, Facts2: TToolingFacts;
  D, D2, IntfDecl, ImplDecl: TToolingDecl;
  BaseDecl, DerivedDecl, GreeterDecl: TToolingDecl;
  TopAddIntf, TopAddImpl, HelperDecl, GreetIntf, GreetImpl: TToolingDecl;
  CalcIntKey, CalcStrKey: string;
  CalcIntfCount: Int;
  I: Int;
  Rel: TToolingTypeRel;
  Edge: TToolingCallEdge;
  Ref: TToolingRef;
  FoundBaseRel, FoundIntfRel: Boolean;
  FoundTopAddToHelper, FoundGreetToTopAdd, FoundGreetToSpeakVirt: Boolean;
  FoundTopAddCallRef, FoundGlobalWriteRef, FoundSumWriteRef: Boolean;
begin
  U1 := ParseUnitSrc(UnitSrc, 'DemoUnit.pas');
  Sem1 := TSemanticAnalyser.Create();
  Facts1 := TToolingFacts.Create();
  Sem1.ToolingFacts := Facts1;
  Sem1.ToolingFileName := 'DemoUnit.pas';

  U2 := ParseUnitSrc(#10#10#10#10#10 + UnitSrc, 'DemoUnit.pas');
  Sem2 := TSemanticAnalyser.Create();
  Facts2 := TToolingFacts.Create();
  Sem2.ToolingFacts := Facts2;
  Sem2.ToolingFileName := 'DemoUnit.pas';
  try
    Sem1.AnalyseTooling(nil, U1);
    AssertEquals('No semantic diagnostics on valid unit', 0, Facts1.Diagnostics.Count);

    { Verify declarations across all kinds }
    AssertTrue('tdkUnit present', FindDecl(Facts1, tdkUnit, '', 'DemoUnit', True, D));
    AssertTrue('tdkConst MaxCount present', FindDecl(Facts1, tdkConst, '', 'MaxCount', True, D));
    AssertTrue('tdkEnum TColor present', FindDecl(Facts1, tdkEnum, '', 'TColor', True, D));
    AssertTrue('tdkEnumMember cRed present', FindDecl(Facts1, tdkEnumMember, 'TColor', 'cRed', True, D));
    AssertEquals('cRed TypeName', 'TColor', D.TypeName);
    AssertTrue('tdkRecord TPoint present', FindDecl(Facts1, tdkRecord, '', 'TPoint', True, D));
    AssertTrue('tdkField TPoint.X present', FindDecl(Facts1, tdkField, 'TPoint', 'X', True, D));
    AssertTrue('tdkField TPoint.Y present', FindDecl(Facts1, tdkField, 'TPoint', 'Y', True, D));
    AssertTrue('tdkType alias TMyInt present', FindDecl(Facts1, tdkType, '', 'TMyInt', True, D));
    AssertEquals('TMyInt TypeName', 'Int', D.TypeName);

    AssertTrue('tdkInterface IGreeter present', FindDecl(Facts1, tdkInterface, '', 'IGreeter', True, GreeterDecl));
    AssertTrue('tdkClass TBase present', FindDecl(Facts1, tdkClass, '', 'TBase', True, BaseDecl));
    AssertTrue('tdkClass TDerived present', FindDecl(Facts1, tdkClass, '', 'TDerived', True, DerivedDecl));
    AssertTrue('tdkField TBase.FId present', FindDecl(Facts1, tdkField, 'TBase', 'FId', True, D));
    AssertEquals('FId visibility private', Ord(mvPrivate), Ord(D.Visibility));
    AssertTrue('tdkProperty TBase.Id present', FindDecl(Facts1, tdkProperty, 'TBase', 'Id', True, D));
    AssertTrue('tdkProperty TDerived.Tag present', FindDecl(Facts1, tdkProperty, 'TDerived', 'Tag', True, D));
    AssertTrue('tdkConstructor TDerived.Create present', FindDecl(Facts1, tdkConstructor, 'TDerived', 'Create', True, D));
    AssertTrue('tdkMethod TBase.Speak virtual', FindDecl(Facts1, tdkMethod, 'TBase', 'Speak', True, D));
    AssertTrue('TBase.Speak IsVirtual', D.IsVirtual);
    AssertTrue('tdkMethod TDerived.Speak override', FindDecl(Facts1, tdkMethod, 'TDerived', 'Speak', True, D));
    AssertTrue('TDerived.Speak IsOverride', D.IsOverride);

    AssertTrue('tdkGlobalVar GlobalCounter', FindDecl(Facts1, tdkGlobalVar, '', 'GlobalCounter', True, D));
    AssertTrue('tdkThreadVar ThreadSlot', FindDecl(Facts1, tdkThreadVar, '', 'ThreadSlot', True, D));
    AssertTrue('tdkProcedure HelperStep impl-only', FindDecl(Facts1, tdkProcedure, '', 'HelperStep', False, HelperDecl));
    AssertTrue('tdkParam TopAdd.A', FindDecl(Facts1, tdkParam, 'TopAdd', 'A', True, D));
    AssertTrue('tdkLocalVar TopAdd.Sum', FindDecl(Facts1, tdkLocalVar, 'TopAdd', 'Sum', False, D));
    AssertEquals('Sum TypeName', 'Int64', D.TypeName);

    { Verify overloaded methods have distinct DeclKeys and separate intf<->impl links }
    CalcIntKey := '';
    CalcStrKey := '';
    CalcIntfCount := 0;
    for I := 0 to Facts1.Decls.Count - 1 do
    begin
      D := Facts1.Decls.Get(I);
      if (D.Kind = tdkMethod) and SameText(D.OwnerName, 'TDerived') and
         SameText(D.Name, 'Calc') and D.IsInterfaceSection then
      begin
        Inc(CalcIntfCount);
        AssertTrue('Overload Calc has ImplDeclKey', D.ImplDeclKey <> '');
        if Pos('int64', LowerCase(D.DeclKey)) >= 0 then
          CalcIntKey := D.DeclKey
        else if Pos('string', LowerCase(D.DeclKey)) >= 0 then
          CalcStrKey := D.DeclKey;
      end;
    end;
    AssertEquals('Two overloaded TDerived.Calc interface decls', 2, CalcIntfCount);
    AssertTrue('Calc(Int) key found', CalcIntKey <> '');
    AssertTrue('Calc(string) key found', CalcStrKey <> '');
    AssertTrue('Overload Calc keys are distinct', CalcIntKey <> CalcStrKey);

    { Verify IntfDeclKey <-> ImplDeclKey links for standalone routine and class method }
    AssertTrue('TopAdd interface decl found', FindDecl(Facts1, tdkFunction, '', 'TopAdd', True, TopAddIntf));
    AssertTrue('TopAdd impl decl found', FindDecl(Facts1, tdkFunction, '', 'TopAdd', False, TopAddImpl));
    AssertEquals('TopAdd.ImplDeclKey links to impl', TopAddImpl.DeclKey, TopAddIntf.ImplDeclKey);
    AssertEquals('TopAddImpl.IntfDeclKey links to intf', TopAddIntf.DeclKey, TopAddImpl.IntfDeclKey);

    AssertTrue('TDerived.Greet intf decl found', FindDecl(Facts1, tdkMethod, 'TDerived', 'Greet', True, GreetIntf));
    AssertTrue('TDerived.Greet impl decl found', FindDecl(Facts1, tdkMethod, 'TDerived', 'Greet', False, GreetImpl));
    AssertEquals('Greet.ImplDeclKey links to impl', GreetImpl.DeclKey, GreetIntf.ImplDeclKey);
    AssertEquals('GreetImpl.IntfDeclKey links to intf', GreetIntf.DeclKey, GreetImpl.IntfDeclKey);

    { Verify FindDeclByKey works }
    AssertTrue('TryGetDecl finds TopAddIntf', Facts1.TryGetDecl(TopAddIntf.DeclKey, IntfDecl));
    AssertTrue('TryGetDecl finds TopAddImpl', Facts1.TryGetDecl(TopAddImpl.DeclKey, ImplDecl));
    AssertEquals('TryGetDecl ImplDeclKey roundtrip', ImplDecl.DeclKey, IntfDecl.ImplDeclKey);

    { Verify TypeRels: TDerived -> TBase (class) and TDerived -> IGreeter (interface) }
    FoundBaseRel := False;
    FoundIntfRel := False;
    for I := 0 to Facts1.TypeRels.Count - 1 do
    begin
      Rel := Facts1.TypeRels.Get(I);
      if SameText(Rel.SubName, 'TDerived') and SameText(Rel.SuperName, 'TBase') and
         (not Rel.IsInterfaceImpl) then
      begin
        AssertEquals('SubTypeKey matches TDerived', DerivedDecl.DeclKey, Rel.SubTypeKey);
        AssertEquals('SuperTypeKey matches TBase', BaseDecl.DeclKey, Rel.SuperTypeKey);
        FoundBaseRel := True;
      end;
      if SameText(Rel.SubName, 'TDerived') and SameText(Rel.SuperName, 'IGreeter') and
         Rel.IsInterfaceImpl then
      begin
        AssertEquals('SubTypeKey matches TDerived (intf)', DerivedDecl.DeclKey, Rel.SubTypeKey);
        AssertEquals('SuperTypeKey matches IGreeter', GreeterDecl.DeclKey, Rel.SuperTypeKey);
        FoundIntfRel := True;
      end;
    end;
    AssertTrue('TypeRel TDerived -> TBase (IsInterfaceImpl=False) found', FoundBaseRel);
    AssertTrue('TypeRel TDerived -> IGreeter (IsInterfaceImpl=True) found', FoundIntfRel);

    { Verify CallEdges }
    FoundTopAddToHelper := False;
    FoundGreetToTopAdd := False;
    FoundGreetToSpeakVirt := False;
    for I := 0 to Facts1.CallEdges.Count - 1 do
    begin
      Edge := Facts1.CallEdges.Get(I);
      if (Edge.CallerDeclKey = TopAddImpl.DeclKey) and (Edge.CalleeDeclKey = HelperDecl.DeclKey) then
        FoundTopAddToHelper := True;
      if (Edge.CallerDeclKey = GreetIntf.DeclKey) and (Edge.CalleeDeclKey = TopAddIntf.DeclKey) then
        FoundGreetToTopAdd := True;
      if (Edge.CallerDeclKey = GreetIntf.DeclKey) and
         (Pos('|speak', LowerCase(Edge.CalleeDeclKey)) >= 0) and Edge.IsVirtual then
        FoundGreetToSpeakVirt := True;
    end;
    AssertTrue('CallEdge TopAdd -> HelperStep found', FoundTopAddToHelper);
    AssertTrue('CallEdge TDerived.Greet -> TopAdd found', FoundGreetToTopAdd);
    AssertTrue('CallEdge TDerived.Greet -> Speak (virtual) found', FoundGreetToSpeakVirt);

    { Verify bound Refs with ExprTypeName and trkWrite }
    FoundTopAddCallRef := False;
    FoundGlobalWriteRef := False;
    FoundSumWriteRef := False;
    for I := 0 to Facts1.Refs.Count - 1 do
    begin
      Ref := Facts1.Refs.Get(I);
      if SameText(Ref.Name, 'TopAdd') and (Ref.Kind = trkCall) and
         SameText(Ref.ExprTypeName, 'Int64') and
         (Ref.TargetDeclKey = TopAddIntf.DeclKey) then
        FoundTopAddCallRef := True;
      if SameText(Ref.Name, 'GlobalCounter') and (Ref.Kind = trkWrite) and
         SameText(Ref.ExprTypeName, 'Int64') then
        FoundGlobalWriteRef := True;
      if SameText(Ref.Name, 'Sum') and (Ref.Kind = trkWrite) and
         SameText(Ref.ExprTypeName, 'Int64') then
        FoundSumWriteRef := True;
    end;
    AssertTrue('Call ref for TopAdd with ExprTypeName=Int64 found', FoundTopAddCallRef);
    AssertTrue('Write ref for GlobalCounter with ExprTypeName=Int64 found', FoundGlobalWriteRef);
    AssertTrue('Write ref for local Sum with ExprTypeName=Int64 found', FoundSumWriteRef);

    { Verify DeclKey stability when shifting source down by 5 blank lines }
    Sem2.AnalyseTooling(nil, U2);
    AssertEquals('No diagnostics after line shift', 0, Facts2.Diagnostics.Count);
    AssertEquals('Same decl count after line shift', Facts1.Decls.Count, Facts2.Decls.Count);
    for I := 0 to Facts1.Decls.Count - 1 do
    begin
      D := Facts1.Decls.Get(I);
      D2 := Facts2.Decls.Get(I);
      AssertEquals('DeclKey stable across line shift for ' + D.Name, D.DeclKey, D2.DeclKey);
      AssertEquals('Line shifted by +5 for ' + D.Name, D.Line + 5, D2.Line);
    end;
  finally
    Facts2.Free();
    Sem2.Free();
    U2.Free();
    Facts1.Free();
    Sem1.Free();
    U1.Free();
  end;
end;

procedure TLspSemanticTests.TestToolingFacts_MultiRoutineErrorResilience;
const
  UnitSrc =
    'unit ResilientUnit;' + #10 +
    'interface' + #10 +
    'procedure RoutineOne();' + #10 +
    'procedure RoutineTwo();' + #10 +
    'implementation' + #10 +
    'procedure Helper();' + #10 +
    'begin' + #10 +
    'end;' + #10 +
    'procedure RoutineOne();' + #10 +
    'var' + #10 +
    '  X: Int;' + #10 +
    'begin' + #10 +
    '  X := ''bad_type'';' + #10 +
    'end;' + #10 +
    'procedure RoutineTwo();' + #10 +
    'var' + #10 +
    '  Y: Int;' + #10 +
    'begin' + #10 +
    '  Y := 42;' + #10 +
    '  Helper();' + #10 +
    'end;' + #10 +
    'end.';
var
  U: TUnit;
  Sem: TSemanticAnalyser;
  Facts: TToolingFacts;
  D, HelperDecl, R2Impl: TToolingDecl;
  I: Int;
  Ref: TToolingRef;
  Edge: TToolingCallEdge;
  FoundYWrite, FoundHelperCall: Boolean;
begin
  U := ParseUnitSrc(UnitSrc, 'ResilientUnit.pas');
  Sem := TSemanticAnalyser.Create();
  Facts := TToolingFacts.Create();
  Sem.ToolingFacts := Facts;
  Sem.ToolingFileName := 'ResilientUnit.pas';
  try
    Sem.AnalyseTooling(nil, U);
    AssertTrue('Diagnostic recorded for RoutineOne error', Facts.Diagnostics.Count > 0);
    AssertEquals('First diagnostic is error', Ord(tdsError), Ord(Facts.Diagnostics.Get(0).Severity));

    AssertTrue('RoutineTwo impl collected', FindDecl(Facts, tdkProcedure, '', 'RoutineTwo', False, R2Impl));
    AssertTrue('RoutineTwo local Y collected', FindDecl(Facts, tdkLocalVar, 'RoutineTwo', 'Y', False, D));
    AssertTrue('Helper collected', FindDecl(Facts, tdkProcedure, '', 'Helper', False, HelperDecl));

    FoundYWrite := False;
    for I := 0 to Facts.Refs.Count - 1 do
    begin
      Ref := Facts.Refs.Get(I);
      if SameText(Ref.Name, 'Y') and (Ref.Kind = trkWrite) and SameText(Ref.ExprTypeName, 'Int64') then
        FoundYWrite := True;
    end;
    AssertTrue('RoutineTwo write ref Y with ExprTypeName=Int64 collected', FoundYWrite);

    FoundHelperCall := False;
    for I := 0 to Facts.CallEdges.Count - 1 do
    begin
      Edge := Facts.CallEdges.Get(I);
      if (Edge.CallerDeclKey = R2Impl.DeclKey) and (Edge.CalleeDeclKey = HelperDecl.DeclKey) then
        FoundHelperCall := True;
    end;
    AssertTrue('RoutineTwo -> Helper call edge collected despite RoutineOne error', FoundHelperCall);
  finally
    Facts.Free();
    Sem.Free();
    U.Free();
  end;
end;

procedure TLspSemanticTests.TestToolingFacts_MissingUnitHint;
const
  SecretLibSrc =
    'unit SecretLib;' + #10 +
    'interface' + #10 +
    'type' + #10 +
    '  TSecretData = record' + #10 +
    '    Val: Int;' + #10 +
    '  end;' + #10 +
    'implementation' + #10 +
    'end.';
  ConsumerSrc =
    'unit ConsumerUnit;' + #10 +
    'interface' + #10 +
    'procedure UseSecret();' + #10 +
    'implementation' + #10 +
    'procedure UseSecret();' + #10 +
    'var' + #10 +
    '  Item: TSecretData;' + #10 +
    'begin' + #10 +
    'end;' + #10 +
    'end.';
var
  SecretU, ConsumerU: TUnit;
  Sem: TSemanticAnalyser;
  Facts: TToolingFacts;
  I: Int;
  Diag: TToolingDiagnostic;
  FoundHint: Boolean;
begin
  SecretU := ParseUnitSrc(SecretLibSrc, 'SecretLib.pas');
  ConsumerU := ParseUnitSrc(ConsumerSrc, 'ConsumerUnit.pas');
  Sem := TSemanticAnalyser.Create();
  Facts := TToolingFacts.Create();
  try
    { Load SecretLib into the analyser's symbol table without tooling sink active }
    Sem.AnalyseUnitForExport(SecretU);

    { Now analyse ConsumerUnit (which does not list SecretLib in uses) in tooling mode }
    Sem.ToolingFacts := Facts;
    Sem.ToolingFileName := 'ConsumerUnit.pas';
    Sem.AnalyseTooling(nil, ConsumerU);

    AssertTrue('Diagnostics captured for missing unit symbol', Facts.Diagnostics.Count > 0);
    FoundHint := False;
    for I := 0 to Facts.Diagnostics.Count - 1 do
    begin
      Diag := Facts.Diagnostics.Get(I);
      if SameText(Diag.MissingSymbolName, 'TSecretData') and
         SameText(Diag.MissingUnitHint, 'SecretLib') then
        FoundHint := True;
    end;
    AssertTrue('Diagnostic carries MissingSymbolName=TSecretData and MissingUnitHint=SecretLib', FoundHint);
  finally
    Facts.Free();
    Sem.Free();
    ConsumerU.Free();
    SecretU.Free();
  end;
end;

procedure TLspSemanticTests.TestToolingFacts_ProgramStatementErrorRecovery;
const
  ProgSrc =
    'program ErrProg;' + #10 +
    'var' + #10 +
    '  X: Int;' + #10 +
    'begin' + #10 +
    '  X := ''invalid'';' + #10 +
    '  X := 42;' + #10 +
    'end.';
var
  Prog: TProgram;
  Sem: TSemanticAnalyser;
  Facts: TToolingFacts;
  D: TToolingDecl;
  I: Int;
  Ref: TToolingRef;
  FoundGoodWrite: Boolean;
begin
  Prog := ParseProgSrc(ProgSrc, 'ErrProg.pas');
  Sem := TSemanticAnalyser.Create();
  Facts := TToolingFacts.Create();
  Sem.ToolingFacts := Facts;
  Sem.ToolingFileName := 'ErrProg.pas';
  try
    Sem.AnalyseTooling(Prog, nil);
    AssertTrue('Diagnostic recorded for invalid assignment', Facts.Diagnostics.Count > 0);
    AssertEquals('Severity is error', Ord(tdsError), Ord(Facts.Diagnostics.Get(0).Severity));
    AssertTrue('tdkProgram collected', FindDeclAnySection(Facts, tdkProgram, '', 'ErrProg', D));
    AssertTrue('tdkGlobalVar X collected', FindDeclAnySection(Facts, tdkGlobalVar, '', 'X', D));

    FoundGoodWrite := False;
    for I := 0 to Facts.Refs.Count - 1 do
    begin
      Ref := Facts.Refs.Get(I);
      if SameText(Ref.Name, 'X') and (Ref.Kind = trkWrite) and
         (Ref.Line = 6) and SameText(Ref.ExprTypeName, 'Int64') then
        FoundGoodWrite := True;
    end;
    AssertTrue('Second statement X := 42 still analysed and typed', FoundGoodWrite);
  finally
    Facts.Free();
    Sem.Free();
    Prog.Free();
  end;
end;

procedure TLspSemanticTests.TestToolingFacts_GenericXrefNormalization;
const
  UnitSrc =
    'unit GenericDemo;' + #10 +
    'interface' + #10 +
    'type' + #10 +
    '  TBox<T> = class' + #10 +
    '    FVal: T;' + #10 +
    '    function GetVal(): T;' + #10 +
    '  end;' + #10 +
    'function ReadBox(): Int;' + #10 +
    'implementation' + #10 +
    'function TBox<T>.GetVal(): T;' + #10 +
    'begin' + #10 +
    '  Result := Self.FVal;' + #10 +
    'end;' + #10 +
    'function ReadBox(): Int;' + #10 +
    'var' + #10 +
    '  B: TBox<Int>;' + #10 +
    'begin' + #10 +
    '  B := TBox<Int>.Create();' + #10 +
    '  Result := B.GetVal();' + #10 +
    'end;' + #10 +
    'end.';
var
  U: TUnit;
  Sem: TSemanticAnalyser;
  Facts: TToolingFacts;
  I: Int;
  Ref: TToolingRef;
  FoundNormRef: Boolean;
begin
  U := ParseUnitSrc(UnitSrc, 'GenericDemo.pas');
  Sem := TSemanticAnalyser.Create();
  Facts := TToolingFacts.Create();
  Sem.ToolingFacts := Facts;
  Sem.ToolingFileName := 'GenericDemo.pas';
  try
    Sem.AnalyseTooling(nil, U);
    AssertEquals('No diagnostics on generic demo unit', 0, Facts.Diagnostics.Count);
    FoundNormRef := False;
    for I := 0 to Facts.Refs.Count - 1 do
    begin
      Ref := Facts.Refs.Get(I);
      if SameText(Ref.Name, 'GetVal') and
         SameText(Ref.TargetQualified, 'TBox.GetVal') and
         SameText(Ref.ExprTypeName, 'Int64') then
        FoundNormRef := True;
    end;
    AssertTrue('Generic method ref normalized to TBox.GetVal with ExprTypeName=Int64', FoundNormRef);
  finally
    Facts.Free();
    Sem.Free();
    U.Free();
  end;
end;

initialization
  RegisterTest(TLspSemanticTests);

end.
