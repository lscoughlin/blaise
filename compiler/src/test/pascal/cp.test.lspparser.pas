{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit cp.test.lspparser;

interface

uses
  blaise.testing,
  uParser, uLexer, uAST, SysUtils, Classes, Contnrs, Generics.Collections;

type
  TLspParserTests = class(TTestCase)
  published
    procedure TestToolingMode_ValidUnitAndProgram;
    procedure TestToolingMode_AcceptanceItem2_Recovery;
    procedure TestToolingMode_MalformedInput;
  end;

implementation

procedure TLspParserTests.TestToolingMode_ValidUnitAndProgram;
var
  Lexer: TLexer;
  Parser: TParser;
  Prog: TProgram;
  UnitObj: TUnit;
  ProgSrc, UnitSrc: string;
begin
  ProgSrc := 'program TestProg;'#10'begin'#10'end.';
  Lexer := TLexer.Create(ProgSrc, 'prog.pas');
  Parser := TParser.Create(Lexer);
  try
    Prog := Parser.ParseTooling();
    try
      AssertNotNull('Prog not nil', Prog);
      AssertEquals('Prog Name', 'TestProg', Prog.Name);
      AssertTrue('StartOffset set', Prog.StartOffset >= 0);
    finally
      Prog.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
  end;

  UnitSrc := 'unit TestUnit;'#10'interface'#10'implementation'#10'end.';
  Lexer := TLexer.Create(UnitSrc, 'unit.pas');
  Parser := TParser.Create(Lexer);
  try
    UnitObj := Parser.ParseUnitTooling();
    try
      AssertNotNull('Unit not nil', UnitObj);
      AssertEquals('Unit Name', 'TestUnit', UnitObj.Name);
      AssertTrue('Unit StartOffset set', UnitObj.StartOffset >= 0);
    finally
      UnitObj.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
  end;
end;

procedure TLspParserTests.TestToolingMode_AcceptanceItem2_Recovery;
var
  Lexer: TLexer;
  Parser: TParser;
  UnitObj: TUnit;
  Source: string;
  ProcCount: Int;
  Routine1: TMethodDecl;
  FoundErrorStmt: Boolean;
  I: Int;
begin
  Source := 'unit Foo;'#10 +
            'interface'#10 +
            'procedure RoutineOne;'#10 +
            'procedure RoutineTwo;'#10 +
            'implementation'#10 +
            'procedure RoutineOne;'#10 +
            'begin'#10 +
            '  Customer.'#10 +
            'end'#10 +
            'procedure RoutineTwo;'#10 +
            'begin'#10 +
            'end;'#10 +
            'end.';

  Lexer := TLexer.Create(Source, 'recovery.pas');
  Parser := TParser.Create(Lexer);
  try
    UnitObj := Parser.ParseUnitTooling();
    try
      AssertNotNull('Partial unit returned', UnitObj);
      AssertTrue('Diagnostics recorded', Parser.Diagnostics.Count > 0);
      ProcCount := UnitObj.ImplBlock.ProcDecls.Count;
      AssertTrue('Routines recovered (at least 2): got ' + IntToStr(ProcCount), ProcCount >= 2);

      Routine1 := TMethodDecl(UnitObj.ImplBlock.ProcDecls.Items[0]);
      FoundErrorStmt := False;
      for I := 0 to Routine1.Block.Stmts.Count - 1 do
      begin
        if Routine1.Block.Stmts.Items[I] is TErrorStmt then
        begin
          var ErrS := TErrorStmt(Routine1.Block.Stmts.Items[I]);
          if (ErrS.PartialExpr <> nil) and (ErrS.PartialExpr is TErrorExpr) and
             TErrorExpr(ErrS.PartialExpr).IsIncompleteMember then
            FoundErrorStmt := True;
        end;
      end;
      AssertTrue('RoutineOne contains TErrorExpr with IsIncompleteMember', FoundErrorStmt);
    finally
      UnitObj.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
  end;
end;

procedure TLspParserTests.TestToolingMode_MalformedInput;
var
  Lexer: TLexer;
  Parser: TParser;
  Prog: TProgram;
begin
  Lexer := TLexer.Create('program P; begin x :=', 'malformed.pas');
  Parser := TParser.Create(Lexer);
  try
    Prog := Parser.ParseTooling();
    try
      AssertNotNull('Clean termination on malformed input', Prog);
      AssertTrue('Diagnostics recorded for malformed', Parser.Diagnostics.Count > 0);
    finally
      Prog.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
  end;
end;

initialization
  RegisterTest(TLspParserTests);

end.
