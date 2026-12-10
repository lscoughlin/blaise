{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit cp.test.nativetls;

{ Tests for the [NativeTLS] attribute on a threadvar declaration.

  OWNER: card A1 (step 1: the compiler accepts, validates and carries the
  attribute; no backend read it then).  Card A3: the x86-64 backend reads it.

  Pinned here:
    * the attribute parses on a threadvar (program and unit scope);
    * semantic analysis sets TVarDecl.IsNativeTLS and TSymbol.IsNativeTLS;
    * the flag survives write/read of the unit interface (.bif) and import;
    * [NativeTLS] on anything other than a threadvar is a semantic error;
    * the assembly for a marked threadvar differs from the unmarked one since
      card A3 (x86-64) and card A4 (arm64): the unmarked one is fibre-local. }

interface

uses
  Classes, contnrs, blaise.testing,
  uAST, uLexer, uParser, uSemantic, uSymbolTable,
  uUnitInterface, uSemanticExport, uSemanticImport, uUnitInterfaceIO,
  cp.test.harness;

type
  TNativeTlsTests = class(TTestCase)
  published
    procedure TestParse_AttributeOnThreadVar;
    procedure TestSemantic_FlagReachesDecl;
    procedure TestSemantic_UnmarkedThreadVarNotFlagged;
    procedure TestInterface_RoundTripKeepsFlag;
    procedure TestInterface_ImplementationThreadVarAccepted;
    procedure TestError_OnPlainGlobalVar;
    procedure TestError_OnPlainLocalVar;
    procedure TestError_OnPlainUnitVar;
    procedure TestError_OnClassField;
    procedure TestCodegen_MarkedDiffersFromUnmarked_X86;
    procedure TestCodegen_MarkedDiffersFromUnmarked_Arm64;
  end;

implementation

const
  PROG_MARKED =
    'program P;' + #10 +
    'threadvar' + #10 +
    '  [NativeTLS] G: Int;' + #10 +
    'begin' + #10 +
    '  G := 5;' + #10 +
    'end.' + #10;
  PROG_PLAIN =
    'program P;' + #10 +
    'threadvar' + #10 +
    '  G: Int;' + #10 +
    'begin' + #10 +
    '  G := 5;' + #10 +
    'end.' + #10;

function FirstVarDecl(AProg: TProgram): TVarDecl;
begin
  Result := TVarDecl(AProg.Block.Decls.Items[0]);
end;

{ Parse, analyse and export a unit's interface (as cp.test.unitinterface's
  ParseAnalyseAndExport does). }
function ParseAnalyseAndExportUnit(const ASrc: string): TUnitInterface;
var
  Lex:    TLexer;
  Parser: TParser;
  U:      TUnit;
  Sem:    TSemanticAnalyser;
begin
  Lex := TLexer.Create(ASrc, '<test>');
  try
    Parser := TParser.Create(Lex);
    try
      U := Parser.ParseUnit();
      try
        Sem := TSemanticAnalyser.Create();
        try
          Sem.AnalyseUnitForExport(U);
          Result := ExportUnitInterface(U, nil, Sem.GetSymbolTable());
        finally
          Sem.Free();
        end;
      finally
        U.Free();
      end;
    finally
      Parser.Free();
    end;
  finally
    Lex.Free();
  end;
end;

function ExportAndImport(const ASrc: string; ATab: TSymbolTable): TUnitInterface;
var
  Iface: TUnitInterface;
  Buf:   string;
begin
  Iface := nil;
  try
    Iface  := ParseAnalyseAndExportUnit(ASrc);
    Buf    := WriteUnitInterface(Iface);
    Result := ReadUnitInterface(Buf);
    ImportUnitInterface(Result, ATab);
  finally
    Iface.Free();
  end;
end;

procedure TNativeTlsTests.TestParse_AttributeOnThreadVar;
var
  Prog: TProgram;
  D:    TVarDecl;
begin
  Prog := ParseProgram(PROG_MARKED);
  try
    D := FirstVarDecl(Prog);
    AssertTrue('threadvar', D.IsThreadVar);
    AssertEquals('one attribute', 1, D.Attributes.Count);
    AssertEquals('attribute name', 'NativeTLS', D.Attributes.Strings[0]);
    AssertFalse('flag is set by semantic, not the parser', D.IsNativeTLS);
  finally
    Prog.Free();
  end;
end;

procedure TNativeTlsTests.TestSemantic_FlagReachesDecl;
var
  Prog: TProgram;
begin
  Prog := Analyse(PROG_MARKED);
  try
    AssertTrue('IsNativeTLS', FirstVarDecl(Prog).IsNativeTLS);
    AssertTrue('still a threadvar', FirstVarDecl(Prog).IsThreadVar);
  finally
    Prog.Free();
  end;
end;

procedure TNativeTlsTests.TestSemantic_UnmarkedThreadVarNotFlagged;
var
  Prog: TProgram;
begin
  Prog := Analyse(PROG_PLAIN);
  try
    AssertFalse('IsNativeTLS', FirstVarDecl(Prog).IsNativeTLS);
  finally
    Prog.Free();
  end;
end;

procedure TNativeTlsTests.TestInterface_RoundTripKeepsFlag;
const
  SRC =
    'unit U;' + #10 +
    'interface' + #10 +
    'threadvar' + #10 +
    '  [NativeTLS] Marked: Int;' + #10 +
    '  Plain: Int;' + #10 +
    'var Ordinary: Int;' + #10 +
    'implementation' + #10 +
    'end.' + #10;
var
  Tab:   TSymbolTable;
  Round: TUnitInterface;
  Sym:   TSymbol;
begin
  Tab   := TSymbolTable.Create();
  Round := nil;
  try
    Round := ExportAndImport(SRC, Tab);
    AssertTrue('Marked entry flag',
      TVarEntry(Round.Vars.Items[0]).IsNativeTLS);
    AssertFalse('Plain entry flag',
      TVarEntry(Round.Vars.Items[1]).IsNativeTLS);
    Sym := Tab.Lookup('Marked');
    AssertTrue('Marked defined', Sym <> nil);
    AssertTrue('Marked symbol is a threadvar', Sym.IsThreadVar);
    AssertTrue('Marked symbol IsNativeTLS', Sym.IsNativeTLS);
    Sym := Tab.Lookup('Plain');
    AssertTrue('Plain defined', Sym <> nil);
    AssertTrue('Plain symbol is a threadvar', Sym.IsThreadVar);
    AssertFalse('Plain symbol IsNativeTLS', Sym.IsNativeTLS);
    Sym := Tab.Lookup('Ordinary');
    AssertTrue('Ordinary defined', Sym <> nil);
    AssertFalse('Ordinary symbol IsNativeTLS', Sym.IsNativeTLS);
  finally
    Round.Free();
    Tab.Free();
  end;
end;

procedure TNativeTlsTests.TestInterface_ImplementationThreadVarAccepted;
const
  SRC =
    'unit U;' + #10 +
    'interface' + #10 +
    'procedure Touch;' + #10 +
    'implementation' + #10 +
    'threadvar' + #10 +
    '  [NativeTLS] Hidden: Int;' + #10 +
    'procedure Touch; begin Hidden := 1; end;' + #10 +
    'end.' + #10;
var
  Iface: TUnitInterface;
begin
  Iface := ParseAnalyseAndExportUnit(SRC);
  Iface.Free();
end;

procedure TNativeTlsTests.TestError_OnPlainGlobalVar;
begin
  AssertTrue('error raised',
    Pos('[NativeTLS] can only be applied to a threadvar',
      SemanticError(
        'program P;' + #10 +
        'var' + #10 +
        '  [NativeTLS] G: Int;' + #10 +
        'begin end.' + #10)) >= 0);
end;

procedure TNativeTlsTests.TestError_OnPlainLocalVar;
begin
  AssertTrue('error raised',
    Pos('[NativeTLS] can only be applied to a threadvar',
      SemanticError(
        'program P;' + #10 +
        'procedure Foo;' + #10 +
        'var' + #10 +
        '  [NativeTLS] L: Int;' + #10 +
        'begin end;' + #10 +
        'begin end.' + #10)) >= 0);
end;

procedure TNativeTlsTests.TestError_OnPlainUnitVar;
var
  Raised: Boolean;
  Iface:  TUnitInterface;
begin
  Raised := False;
  try
    Iface := ParseAnalyseAndExportUnit(
      'unit U;' + #10 +
      'interface' + #10 +
      'var [NativeTLS] V: Int;' + #10 +
      'implementation' + #10 +
      'end.' + #10);
    Iface.Free();
  except
    on E: ESemanticError do
      Raised := Pos('[NativeTLS]', E.Message) >= 0;
  end;
  AssertTrue('semantic error for a plain unit var', Raised);
end;

procedure TNativeTlsTests.TestError_OnClassField;
begin
  AssertTrue('error raised',
    Pos('[NativeTLS] can only be applied to a threadvar',
      SemanticError(
        'program P;' + #10 +
        'type' + #10 +
        '  TC = class' + #10 +
        '    [NativeTLS] F: Int;' + #10 +
        '  end;' + #10 +
        'begin end.' + #10)) >= 0);
end;

procedure TNativeTlsTests.TestCodegen_MarkedDiffersFromUnmarked_X86;
var
  Plain, Marked: string;
begin
  { x86-64 reads the attribute since card A3: an unmarked threadvar is
    fibre-local (through the active context), a marked one keeps the
    thread-pointer access.  arm64 does the same since card A4. }
  Plain := GenAsm(PROG_PLAIN, TargetX86_64);
  Marked := GenAsm(PROG_MARKED, TargetX86_64);
  AssertTrue('unmarked: through the active context',
    Pos('g_active_ctx', Plain) >= 0);
  AssertTrue('marked: thread pointer, no context', Pos('%fs:G@tpoff', Marked) >= 0);
  AssertTrue('marked: no active context', Pos('g_active_ctx', Marked) < 0);
end;

procedure TNativeTlsTests.TestCodegen_MarkedDiffersFromUnmarked_Arm64;
var
  Plain, Marked: string;
begin
  Plain := GenAsm(PROG_PLAIN, TargetArm64);
  Marked := GenAsm(PROG_MARKED, TargetArm64);
  AssertTrue('unmarked: through the active context',
    Pos('_tv_g_active_ctx', Plain) >= 0);
  AssertTrue('marked: the TLV descriptor call, no context',
    Pos('_tv_g_active_ctx', Marked) < 0);
  AssertTrue('marked: the variable''s own descriptor is called',
    Pos(#9'adrp x0, _tv_G@PAGE', Marked) >= 0);
end;

initialization
  RegisterTest(TNativeTlsTests);

end.
