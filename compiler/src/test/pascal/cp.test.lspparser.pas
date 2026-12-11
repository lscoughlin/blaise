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
    procedure TestToolingMode_ExprIncompleteMember;
    procedure TestToolingMode_MalformedInput;
  end;

implementation

procedure TLspParserTests.TestToolingMode_ValidUnitAndProgram;
var
  Lexer:       TLexer;
  Parser:      TParser;
  BatchLexer:  TLexer;
  BatchParser: TParser;
  Prog:        TProgram;
  UnitObj:     TUnit;
  BatchUnit:   TUnit;
  ProgSrc:     string;
  UnitSrc:     string;
  TD:          TTypeDecl;
  CD:          TConstDecl;
  VD:          TVarDecl;
  MD:          TMethodDecl;
  ClsDef:      TClassTypeDef;
  FD:          TFieldDecl;
  PD:          TPropertyDecl;
  AssignStmt:  TAssignment;
  ProcCallS:   TProcCall;
  MCallS:      TMethodCallStmt;
  FldExpr:     TFieldAccessExpr;
  IdExpr:      TIdentExpr;
begin
  { 1. Valid program: verify exact byte spans on TProgram, TBlock, TVarDecl }
  ProgSrc := 'program TestProg;'#10 +
             'var'#10 +
             '  G: Integer;'#10 +
             'begin'#10 +
             '  G := 1;'#10 +
             'end.';
  Lexer := TLexer.Create(ProgSrc, 'prog.pas');
  Parser := TParser.Create(Lexer);
  try
    Prog := Parser.ParseTooling();
    try
      AssertNotNull('Prog not nil', Prog);
      AssertEquals('No diagnostics on valid program', 0, Parser.Diagnostics.Count);
      AssertEquals('Prog Name', 'TestProg', Prog.Name);
      AssertEquals('Prog StartOffset', 0, Prog.StartOffset);
      AssertEquals('Prog EndOffset', Length(ProgSrc), Prog.EndOffset);
      AssertEquals('Prog Name slice', 'TestProg',
        Copy(ProgSrc, Prog.NameStart, Prog.NameEnd - Prog.NameStart));
      AssertNotNull('Prog Block not nil', Prog.Block);
      AssertEquals('Prog Block slice ends at end', 'end',
        Copy(ProgSrc, Prog.Block.EndOffset - 3, 3));
      AssertEquals('Prog VarDecl count', 1, Prog.Block.Decls.Count);
      VD := TVarDecl(Prog.Block.Decls.Items[0]);
      AssertEquals('VarDecl slice', 'G: Integer;',
        Copy(ProgSrc, VD.StartOffset, VD.EndOffset - VD.StartOffset));
      AssertEquals('VarDecl Name slice', 'G',
        Copy(ProgSrc, VD.NameStart, VD.NameEnd - VD.NameStart));
    finally
      Prog.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
  end;

  { 2. Valid unit: compare batch ParseUnit vs tooling ParseUnitTooling and check spans }
  UnitSrc := 'unit TestUnit;'#10 +
             'interface'#10 +
             'const'#10 +
             '  MaxItems = 10;'#10 +
             'type'#10 +
             '  TCustomer = class'#10 +
             '  private'#10 +
             '    FId: Integer;'#10 +
             '  public'#10 +
             '    property Id: Integer read FId;'#10 +
             '    procedure Ping;'#10 +
             '  end;'#10 +
             'var'#10 +
             '  GlobalCount: Integer;'#10 +
             'procedure Helper(X: Integer);'#10 +
             'implementation'#10 +
             'procedure TCustomer.Ping;'#10 +
             'begin'#10 +
             '  Helper(GlobalCount);'#10 +
             'end;'#10 +
             'procedure Helper(X: Integer);'#10 +
             'var'#10 +
             '  C: TCustomer;'#10 +
             'begin'#10 +
             '  X := C.FId;'#10 +
             '  C.Ping();'#10 +
             'end;'#10 +
             'end.';

  BatchLexer := TLexer.Create(UnitSrc, 'unit_batch.pas');
  BatchParser := TParser.Create(BatchLexer);
  Lexer := TLexer.Create(UnitSrc, 'unit_tooling.pas');
  Parser := TParser.Create(Lexer);
  try
    BatchUnit := BatchParser.ParseUnit();
    UnitObj := Parser.ParseUnitTooling();
    try
      AssertNotNull('BatchUnit not nil', BatchUnit);
      AssertNotNull('Tooling Unit not nil', UnitObj);
      AssertEquals('No diagnostics on valid unit', 0, Parser.Diagnostics.Count);

      { Batch vs Tooling parity }
      AssertEquals('Unit Name parity', BatchUnit.Name, UnitObj.Name);
      AssertEquals('Intf TypeDecls parity',
        BatchUnit.IntfBlock.TypeDecls.Count, UnitObj.IntfBlock.TypeDecls.Count);
      AssertEquals('Intf ConstDecls parity',
        BatchUnit.IntfBlock.ConstDecls.Count, UnitObj.IntfBlock.ConstDecls.Count);
      AssertEquals('Intf VarDecls parity',
        BatchUnit.IntfBlock.Decls.Count, UnitObj.IntfBlock.Decls.Count);
      AssertEquals('Intf ProcDecls parity',
        BatchUnit.IntfBlock.ProcDecls.Count, UnitObj.IntfBlock.ProcDecls.Count);
      AssertEquals('Impl ProcDecls parity',
        BatchUnit.ImplBlock.ProcDecls.Count, UnitObj.ImplBlock.ProcDecls.Count);

      { Unit spans }
      AssertEquals('Unit StartOffset', 0, UnitObj.StartOffset);
      AssertEquals('Unit EndOffset', Length(UnitSrc), UnitObj.EndOffset);
      AssertEquals('Unit Name slice', 'TestUnit',
        Copy(UnitSrc, UnitObj.NameStart, UnitObj.NameEnd - UnitObj.NameStart));

      { ConstDecl spans }
      CD := TConstDecl(UnitObj.IntfBlock.ConstDecls.Items[0]);
      AssertEquals('ConstDecl slice', 'MaxItems = 10;',
        Copy(UnitSrc, CD.StartOffset, CD.EndOffset - CD.StartOffset));
      AssertEquals('ConstDecl Name slice', 'MaxItems',
        Copy(UnitSrc, CD.NameStart, CD.NameEnd - CD.NameStart));

      { TypeDecl + FieldDecl + PropertyDecl + Class MethodDecl spans }
      TD := TTypeDecl(UnitObj.IntfBlock.TypeDecls.Items[0]);
      AssertEquals('TypeDecl Name slice', 'TCustomer',
        Copy(UnitSrc, TD.NameStart, TD.NameEnd - TD.NameStart));
      AssertTrue('TypeDecl span starts at name', TD.StartOffset = TD.NameStart);
      AssertEquals('TypeDecl span ends with end;', 'end;',
        Copy(UnitSrc, TD.EndOffset - 4, 4));

      ClsDef := TClassTypeDef(TD.Def);
      FD := TFieldDecl(ClsDef.Fields.Items[0]);
      AssertEquals('FieldDecl slice', 'FId: Integer;',
        Copy(UnitSrc, FD.StartOffset, FD.EndOffset - FD.StartOffset));
      AssertEquals('FieldDecl Name slice', 'FId',
        Copy(UnitSrc, FD.NameStart, FD.NameEnd - FD.NameStart));

      PD := TPropertyDecl(ClsDef.Properties.Items[0]);
      AssertEquals('PropertyDecl slice', 'property Id: Integer read FId;',
        Copy(UnitSrc, PD.StartOffset, PD.EndOffset - PD.StartOffset));
      AssertEquals('PropertyDecl Name slice', 'Id',
        Copy(UnitSrc, PD.NameStart, PD.NameEnd - PD.NameStart));

      MD := TMethodDecl(ClsDef.Methods.Items[0]);
      AssertEquals('Class MethodDecl slice', 'procedure Ping;',
        Copy(UnitSrc, MD.StartOffset, MD.EndOffset - MD.StartOffset));
      AssertEquals('Class MethodDecl Name slice', 'Ping',
        Copy(UnitSrc, MD.NameStart, MD.NameEnd - MD.NameStart));

      { VarDecl spans }
      VD := TVarDecl(UnitObj.IntfBlock.Decls.Items[0]);
      AssertEquals('Unit VarDecl slice', 'GlobalCount: Integer;',
        Copy(UnitSrc, VD.StartOffset, VD.EndOffset - VD.StartOffset));
      AssertEquals('Unit VarDecl Name slice', 'GlobalCount',
        Copy(UnitSrc, VD.NameStart, VD.NameEnd - VD.NameStart));

      { Forward TMethodDecl spans }
      MD := TMethodDecl(UnitObj.IntfBlock.ProcDecls.Items[0]);
      AssertEquals('Forward MethodDecl slice', 'procedure Helper(X: Integer);',
        Copy(UnitSrc, MD.StartOffset, MD.EndOffset - MD.StartOffset));
      AssertEquals('Forward MethodDecl Name slice', 'Helper',
        Copy(UnitSrc, MD.NameStart, MD.NameEnd - MD.NameStart));

      { Implementation TMethodDecl + TProcCall + TIdentExpr spans }
      MD := TMethodDecl(UnitObj.ImplBlock.ProcDecls.Items[0]);
      AssertEquals('Impl qualified MethodDecl Name slice', 'Ping',
        Copy(UnitSrc, MD.NameStart, MD.NameEnd - MD.NameStart));
      AssertEquals('Impl MethodDecl starts at procedure', 'procedure',
        Copy(UnitSrc, MD.StartOffset, 9));
      AssertEquals('Impl MethodDecl ends at end;', 'end;',
        Copy(UnitSrc, MD.EndOffset - 4, 4));

      ProcCallS := TProcCall(MD.Body.Stmts.Items[0]);
      AssertEquals('TProcCall slice', 'Helper(GlobalCount)',
        Copy(UnitSrc, ProcCallS.StartOffset, ProcCallS.EndOffset - ProcCallS.StartOffset));
      AssertEquals('TProcCall Name slice', 'Helper',
        Copy(UnitSrc, ProcCallS.NameStart, ProcCallS.NameEnd - ProcCallS.NameStart));
      IdExpr := TIdentExpr(ProcCallS.Args.Items[0]);
      AssertEquals('TIdentExpr slice', 'GlobalCount',
        Copy(UnitSrc, IdExpr.StartOffset, IdExpr.EndOffset - IdExpr.StartOffset));
      AssertEquals('TIdentExpr Name slice', 'GlobalCount',
        Copy(UnitSrc, IdExpr.NameStart, IdExpr.NameEnd - IdExpr.NameStart));

      { TFieldAccessExpr + TMethodCallStmt spans }
      MD := TMethodDecl(UnitObj.ImplBlock.ProcDecls.Items[1]);
      AssignStmt := TAssignment(MD.Body.Stmts.Items[0]);
      FldExpr := TFieldAccessExpr(AssignStmt.Expr);
      AssertEquals('TFieldAccessExpr slice', 'C.FId',
        Copy(UnitSrc, FldExpr.StartOffset, FldExpr.EndOffset - FldExpr.StartOffset));
      AssertEquals('TFieldAccessExpr Name slice', 'FId',
        Copy(UnitSrc, FldExpr.NameStart, FldExpr.NameEnd - FldExpr.NameStart));

      MCallS := TMethodCallStmt(MD.Body.Stmts.Items[1]);
      AssertEquals('TMethodCallStmt slice', 'C.Ping()',
        Copy(UnitSrc, MCallS.StartOffset, MCallS.EndOffset - MCallS.StartOffset));
      AssertEquals('TMethodCallStmt Name slice', 'Ping',
        Copy(UnitSrc, MCallS.NameStart, MCallS.NameEnd - MCallS.NameStart));
    finally
      UnitObj.Free();
      BatchUnit.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
    BatchParser.Free();
    BatchLexer.Free();
  end;
end;

procedure TLspParserTests.TestToolingMode_AcceptanceItem2_Recovery;
var
  Lexer:          TLexer;
  Parser:         TParser;
  UnitObj:        TUnit;
  Source:         string;
  ProcCount:      Int;
  Routine1:       TMethodDecl;
  Routine2:       TMethodDecl;
  ErrS:           TErrorStmt;
  ErrE:           TErrorExpr;
  RecId:          TIdentExpr;
  FoundErrorStmt: Boolean;
  I:              Int;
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
      AssertEquals('Both routines recovered', 2, ProcCount);

      Routine1 := TMethodDecl(UnitObj.ImplBlock.ProcDecls.Items[0]);
      Routine2 := TMethodDecl(UnitObj.ImplBlock.ProcDecls.Items[1]);
      AssertEquals('First routine name', 'RoutineOne', Routine1.Name);
      AssertEquals('Second routine name', 'RoutineTwo', Routine2.Name);
      AssertNotNull('RoutineOne Body not nil', Routine1.Body);
      AssertNotNull('RoutineTwo Body not nil', Routine2.Body);

      FoundErrorStmt := False;
      for I := 0 to Routine1.Body.Stmts.Count - 1 do
      begin
        if Routine1.Body.Stmts.Items[I] is TErrorStmt then
        begin
          ErrS := TErrorStmt(Routine1.Body.Stmts.Items[I]);
          if (ErrS.PartialExpr <> nil) and (ErrS.PartialExpr is TErrorExpr) then
          begin
            ErrE := TErrorExpr(ErrS.PartialExpr);
            if ErrE.IsIncompleteMember then
            begin
              FoundErrorStmt := True;
              AssertNotNull('ReceiverExpr not nil', ErrE.ReceiverExpr);
              AssertTrue('ReceiverExpr is TIdentExpr', ErrE.ReceiverExpr is TIdentExpr);
              RecId := TIdentExpr(ErrE.ReceiverExpr);
              AssertEquals('ReceiverExpr Name', 'Customer', RecId.Name);
              AssertEquals('ReceiverExpr span slice', 'Customer',
                Copy(Source, RecId.StartOffset, RecId.EndOffset - RecId.StartOffset));
              AssertEquals('ErrExpr span slice', 'Customer.',
                Copy(Source, ErrE.StartOffset, ErrE.EndOffset - ErrE.StartOffset));
              AssertEquals('ErrStmt span slice', 'Customer.',
                Copy(Source, ErrS.StartOffset, ErrS.EndOffset - ErrS.StartOffset));
            end;
          end;
        end;
      end;
      AssertTrue('RoutineOne contains TErrorStmt with incomplete member Customer.', FoundErrorStmt);
    finally
      UnitObj.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
  end;
end;

procedure TLspParserTests.TestToolingMode_ExprIncompleteMember;
var
  Lexer:    TLexer;
  Parser:   TParser;
  Prog:     TProgram;
  Source:   string;
  Assign1:  TAssignment;
  Assign2:  TAssignment;
  Assign3:  TAssignment;
  ErrE:     TErrorExpr;
  RecId:    TIdentExpr;
  RecFld:   TFieldAccessExpr;
begin
  Source := 'program ExprRecovery;'#10 +
            'begin'#10 +
            '  X := Customer.'#10 +
            '  Y := 2;'#10 +
            '  Z := Customer.Addr.;'#10 +
            'end.';
  Lexer := TLexer.Create(Source, 'expr_recovery.pas');
  Parser := TParser.Create(Lexer);
  try
    Prog := Parser.ParseTooling();
    try
      AssertNotNull('Prog returned', Prog);
      AssertNotNull('Prog Block not nil', Prog.Block);
      AssertTrue('Diagnostics recorded', Parser.Diagnostics.Count > 0);
      AssertEquals('All 3 statements parsed', 3, Prog.Block.Stmts.Count);

      { 1. X := Customer. (missing member AND missing semicolon before Y := 2;) }
      AssertTrue('Stmt 0 is TAssignment', Prog.Block.Stmts.Items[0] is TAssignment);
      Assign1 := TAssignment(Prog.Block.Stmts.Items[0]);
      AssertEquals('Assign1 target', 'X', Assign1.Name);
      AssertTrue('Assign1 RHS is TErrorExpr', Assign1.Expr is TErrorExpr);
      ErrE := TErrorExpr(Assign1.Expr);
      AssertTrue('Assign1 IsIncompleteMember', ErrE.IsIncompleteMember);
      AssertTrue('Assign1 Receiver is TIdentExpr', ErrE.ReceiverExpr is TIdentExpr);
      RecId := TIdentExpr(ErrE.ReceiverExpr);
      AssertEquals('Assign1 Receiver Name', 'Customer', RecId.Name);
      AssertEquals('Assign1 ErrExpr span slice', 'Customer.',
        Copy(Source, ErrE.StartOffset, ErrE.EndOffset - ErrE.StartOffset));
      AssertEquals('Assign1 Receiver span slice', 'Customer',
        Copy(Source, RecId.StartOffset, RecId.EndOffset - RecId.StartOffset));

      { 2. Subsequent statement Y := 2; still parsed cleanly }
      AssertTrue('Stmt 1 is TAssignment', Prog.Block.Stmts.Items[1] is TAssignment);
      Assign2 := TAssignment(Prog.Block.Stmts.Items[1]);
      AssertEquals('Assign2 target', 'Y', Assign2.Name);

      { 3. Chained Z := Customer.Addr.; recovers in ParsePostfixChain }
      AssertTrue('Stmt 2 is TAssignment', Prog.Block.Stmts.Items[2] is TAssignment);
      Assign3 := TAssignment(Prog.Block.Stmts.Items[2]);
      AssertEquals('Assign3 target', 'Z', Assign3.Name);
      AssertTrue('Assign3 RHS is TErrorExpr', Assign3.Expr is TErrorExpr);
      ErrE := TErrorExpr(Assign3.Expr);
      AssertTrue('Assign3 IsIncompleteMember', ErrE.IsIncompleteMember);
      AssertTrue('Assign3 Receiver is TFieldAccessExpr', ErrE.ReceiverExpr is TFieldAccessExpr);
      RecFld := TFieldAccessExpr(ErrE.ReceiverExpr);
      AssertEquals('Assign3 Receiver FieldName', 'Addr', RecFld.FieldName);
      AssertEquals('Assign3 ErrExpr span slice', 'Customer.Addr.',
        Copy(Source, ErrE.StartOffset, ErrE.EndOffset - ErrE.StartOffset));
    finally
      Prog.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
  end;
end;

procedure TLspParserTests.TestToolingMode_MalformedInput;
var
  Lexer:   TLexer;
  Parser:  TParser;
  Prog:    TProgram;
  UnitObj: TUnit;
  TD:      TTypeDecl;
  ClsDef:  TClassTypeDef;
  ClsSrc:  string;
begin
  { 1. Empty source (program & unit) }
  Lexer := TLexer.Create('', 'empty_prog.pas');
  Parser := TParser.Create(Lexer);
  try
    Prog := Parser.ParseTooling();
    try
      AssertNotNull('Empty program returns non-nil', Prog);
      AssertTrue('Empty program records diagnostics', Parser.Diagnostics.Count > 0);
    finally
      Prog.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
  end;

  Lexer := TLexer.Create('', 'empty_unit.pas');
  Parser := TParser.Create(Lexer);
  try
    UnitObj := Parser.ParseUnitTooling();
    try
      AssertNotNull('Empty unit returns non-nil', UnitObj);
      AssertTrue('Empty unit records diagnostics', Parser.Diagnostics.Count > 0);
    finally
      UnitObj.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
  end;

  { 2. Truncated unit mid-declaration }
  Lexer := TLexer.Create('unit Foo; interface procedure', 'trunc_unit.pas');
  Parser := TParser.Create(Lexer);
  try
    UnitObj := Parser.ParseUnitTooling();
    try
      AssertNotNull('Truncated unit returns non-nil', UnitObj);
      AssertEquals('Truncated unit preserves Name', 'Foo', UnitObj.Name);
      AssertTrue('Truncated unit records diagnostics', Parser.Diagnostics.Count > 0);
    finally
      UnitObj.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
  end;

  { 3. Truncated program mid-assignment }
  Lexer := TLexer.Create('program P; begin x :=', 'malformed.pas');
  Parser := TParser.Create(Lexer);
  try
    Prog := Parser.ParseTooling();
    try
      AssertNotNull('Clean termination on malformed program', Prog);
      AssertEquals('Truncated program preserves Name', 'P', Prog.Name);
      AssertNotNull('Truncated program preserves Block', Prog.Block);
      AssertTrue('Diagnostics recorded for malformed program', Parser.Diagnostics.Count > 0);
    finally
      Prog.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
  end;

  { 4. Garbage tokens }
  Lexer := TLexer.Create('123 + := ;;; )(', 'garbage.pas');
  Lexer.ToolingMode := True;
  Parser := TParser.Create(Lexer);
  try
    Prog := Parser.ParseTooling();
    try
      AssertNotNull('Garbage program returns non-nil', Prog);
      AssertTrue('Garbage program records diagnostics', Parser.Diagnostics.Count > 0);
    finally
      Prog.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
  end;

  Lexer := TLexer.Create('123 + := ;;; )(', 'garbage_unit.pas');
  Lexer.ToolingMode := True;
  Parser := TParser.Create(Lexer);
  try
    UnitObj := Parser.ParseUnitTooling();
    try
      AssertNotNull('Garbage unit returns non-nil', UnitObj);
      AssertTrue('Garbage unit records diagnostics', Parser.Diagnostics.Count > 0);
    finally
      UnitObj.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
  end;

  { 5. Class body member recovery }
  ClsSrc := 'unit ClsRec;'#10 +
            'interface'#10 +
            'type'#10 +
            '  TBroken = class'#10 +
            '    FA: Integer;'#10 +
            '    := 42;'#10 +
            '    FB: string;'#10 +
            '  end;'#10 +
            'implementation'#10 +
            'end.';
  Lexer := TLexer.Create(ClsSrc, 'cls_rec.pas');
  Parser := TParser.Create(Lexer);
  try
    UnitObj := Parser.ParseUnitTooling();
    try
      AssertNotNull('Broken class unit returns non-nil', UnitObj);
      AssertTrue('Broken class records diagnostics', Parser.Diagnostics.Count > 0);
      AssertEquals('Broken class TypeDecl recovered', 1, UnitObj.IntfBlock.TypeDecls.Count);
      TD := TTypeDecl(UnitObj.IntfBlock.TypeDecls.Items[0]);
      ClsDef := TClassTypeDef(TD.Def);
      AssertEquals('Both valid class fields recovered around garbage', 2, ClsDef.Fields.Count);
    finally
      UnitObj.Free();
    end;
  finally
    Parser.Free();
    Lexer.Free();
  end;
end;

initialization
  RegisterTest(TLspParserTests);

end.
