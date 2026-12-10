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
  uLexer, uParser, uAST, uSymbolTable, uSemantic, uToolingFacts, SysUtils, Classes, Generics.Collections;

type
  TLspSemanticTests = class(TTestCase)
  published
    procedure TestToolingFacts_DeclKeysAndTypeRels;
    procedure TestToolingFacts_ErrorRecoveryAndDiagnostics;
    procedure TestToolingFacts_MissingUnitHint;
    procedure TestToolingFacts_MultiRoutineErrorResilience;
  end;

implementation

procedure TLspSemanticTests.TestToolingFacts_DeclKeysAndTypeRels;
var
  Src: string;
  L: TLexer;
  P: TParser;
  Prog: TProgram;
  Sem: TSemanticAnalyser;
  Facts: TToolingFacts;
  FoundRel: Boolean;
  I: Int;
  Rel: TToolingTypeRel;
begin
  Src := 'program testprog;' + #10 +
         'type' + #10 +
         '  IFoo = interface' + #10 +
         '    procedure Foo();' + #10 +
         '  end;' + #10 +
         '  TBase = class' + #10 +
         '  end;' + #10 +
         '  TDerived = class(TBase, IFoo)' + #10 +
         '    procedure Foo();' + #10 +
         '  end;' + #10 +
         'var' + #10 +
         '  X: Integer;' + #10 +
         'begin' + #10 +
         '  X := 1;' + #10 +
         'end.';
  L := TLexer.Create(Src, 'test.pas');
  P := TParser.Create(L);
  Prog := P.ParseProgram();
  Sem := TSemanticAnalyser.Create();
  Facts := TToolingFacts.Create();
  Sem.ToolingFacts := Facts;
  Sem.ToolingFileName := 'test.pas';
  try
    Sem.AnalyseTooling(Prog, nil);
    AssertTrue('Decls count > 0', Facts.Decls.Count > 0);
    FoundRel := False;
    for I := 0 to Facts.TypeRels.Count - 1 do
    begin
      Rel := Facts.TypeRels.Items[I];
      if SameText(Rel.SubName, 'TDerived') and SameText(Rel.SuperName, 'TBase') then
        FoundRel := True;
    end;
    AssertTrue('TypeRel TDerived -> TBase found', FoundRel);
  finally
    Facts.Free();
    Sem.Free();
    Prog.Free();
    P.Free();
    L.Free();
  end;
end;

procedure TLspSemanticTests.TestToolingFacts_ErrorRecoveryAndDiagnostics;
var
  Src: string;
  L: TLexer;
  P: TParser;
  Prog: TProgram;
  Sem: TSemanticAnalyser;
  Facts: TToolingFacts;
begin
  Src := 'program testprog;' + #10 +
         'var' + #10 +
         '  X: Integer;' + #10 +
         'begin' + #10 +
         '  X := ''invalid'';' + #10 +
         '  X := 42;' + #10 +
         'end.';
  L := TLexer.Create(Src, 'test.pas');
  P := TParser.Create(L);
  Prog := P.ParseProgram();
  Sem := TSemanticAnalyser.Create();
  Facts := TToolingFacts.Create();
  Sem.ToolingFacts := Facts;
  Sem.ToolingFileName := 'test.pas';
  try
    Sem.AnalyseTooling(Prog, nil);
    AssertTrue('Diagnostics count > 0', Facts.Diagnostics.Count > 0);
    AssertEquals('Severity error', Ord(tdsError), Ord(Facts.Diagnostics.Items[0].Severity));
  finally
    Facts.Free();
    Sem.Free();
    Prog.Free();
    P.Free();
    L.Free();
  end;
end;

procedure TLspSemanticTests.TestToolingFacts_MissingUnitHint;
var
  Src: string;
  L: TLexer;
  P: TParser;
  Prog: TProgram;
  Sem: TSemanticAnalyser;
  Facts: TToolingFacts;
begin
  Src := 'program testprog;' + #10 +
         'begin' + #10 +
         '  UnimportedSymbol := 1;' + #10 +
         'end.';
  L := TLexer.Create(Src, 'test.pas');
  P := TParser.Create(L);
  Prog := P.ParseProgram();
  Sem := TSemanticAnalyser.Create();
  Facts := TToolingFacts.Create();
  Sem.ToolingFacts := Facts;
  Sem.ToolingFileName := 'test.pas';
  try
    Sem.AnalyseTooling(Prog, nil);
    AssertTrue('Diagnostics captured', Facts.Diagnostics.Count > 0);
  finally
    Facts.Free();
    Sem.Free();
    Prog.Free();
    P.Free();
    L.Free();
  end;
end;

procedure TLspSemanticTests.TestToolingFacts_MultiRoutineErrorResilience;
var
  Src: string;
  L: TLexer;
  P: TParser;
  Prog: TProgram;
  Sem: TSemanticAnalyser;
  Facts: TToolingFacts;
begin
  Src := 'program testprog;' + #10 +
         'procedure BadProc();' + #10 +
         'var X: Integer;' + #10 +
         'begin' + #10 +
         '  X := ''error'';' + #10 +
         'end;' + #10 +
         'procedure GoodProc();' + #10 +
         'var Y: Integer;' + #10 +
         'begin' + #10 +
         '  Y := 42;' + #10 +
         'end;' + #10 +
         'begin' + #10 +
         '  BadProc();' + #10 +
         '  GoodProc();' + #10 +
         'end.';
  L := TLexer.Create(Src, 'test.pas');
  P := TParser.Create(L);
  Prog := P.ParseProgram();
  Sem := TSemanticAnalyser.Create();
  Facts := TToolingFacts.Create();
  Sem.ToolingFacts := Facts;
  Sem.ToolingFileName := 'test.pas';
  try
    Sem.AnalyseTooling(Prog, nil);
    AssertTrue('Diagnostics recorded for BadProc', Facts.Diagnostics.Count > 0);
  finally
    Facts.Free();
    Sem.Free();
    Prog.Free();
    P.Free();
    L.Free();
  end;
end;

initialization
  RegisterTest(TLspSemanticTests);

end.
