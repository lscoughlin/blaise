{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit uToolingFacts;

interface

uses
  SysUtils, Classes, contnrs, Generics.Collections, uSymbolTable, uAST;

type
  TToolingDiagSeverity = (tdsError, tdsWarning, tdsInfo, tdsHint);

  TToolingRelatedSpan = record
    UnitName: string;
    FileName: string;
    Message: string;
    Line: Int;
    Col: Int;
  end;

  TToolingDiagnostic = record
    Code: string;
    Message: string;
    UnitName: string;
    FileName: string;
    MissingUnitHint: string;
    MissingSymbolName: string;
    Severity: TToolingDiagSeverity;
    Line: Int;
    Col: Int;
    Related: array of TToolingRelatedSpan;
  end;

  TToolingDeclKind = (
    tdkUnit, tdkProgram, tdkType, tdkClass, tdkRecord, tdkInterface,
    tdkEnum, tdkEnumMember, tdkField, tdkProperty, tdkMethod,
    tdkConstructor, tdkDestructor, tdkOperator, tdkProcedure, tdkFunction,
    tdkParam, tdkLocalVar, tdkGlobalVar, tdkThreadVar, tdkConst
  );

  TToolingDecl = record
    DeclKey: string;
    UnitName: string;
    FileName: string;
    OwnerName: string;
    Name: string;
    Signature: string;
    TypeName: string;
    GenericOriginUnit: string;
    GenericOriginKey: string;
    Kind: TToolingDeclKind;
    Visibility: TMemberVisibility;
    IsInterfaceSection: Boolean;
    IsStatic: Boolean;
    IsVirtual: Boolean;
    IsOverride: Boolean;
    IsExternal: Boolean;
    Line: Int;
    Col: Int;
    ImplDeclKey: string;
    IntfDeclKey: string;
  end;
  PToolingDecl = ^TToolingDecl;

  TToolingRefKind = (
    trkRead, trkWrite, trkCall, trkTypeRef, trkMemberAccess,
    trkUnitRef, trkUnresolved, trkAmbiguous
  );

  TToolingRef = record
    UnitName: string;
    FileName: string;
    Name: string;
    TargetDeclKey: string;
    TargetUnit: string;
    TargetQualified: string;
    ExprTypeName: string;
    ChosenOverloadKey: string;
    Kind: TToolingRefKind;
    Line: Int;
    Col: Int;
    IsVirtualCall: Boolean;
  end;

  TToolingTypeRel = record
    SubTypeKey: string;
    SuperTypeKey: string;
    SubName: string;
    SuperName: string;
    UnitName: string;
    IsInterfaceImpl: Boolean;
  end;

  TToolingCallEdge = record
    CallerDeclKey: string;
    CalleeDeclKey: string;
    UnitName: string;
    Line: Int;
    Col: Int;
    IsVirtual: Boolean;
  end;

  TToolingScope = record
    UnitName: string;
    OwnerDeclKey: string;
    StartLine: Int;
    StartCol: Int;
    EndLine: Int;
    EndCol: Int;
    VisibleDecls: array of string;
  end;

  TToolingFacts = class
  private
    FDeclIndexMap: TDictionary<string, Int>;
    FRefIndexMap: TDictionary<string, Int>;
  public
    Diagnostics: TList<TToolingDiagnostic>;
    Decls: TList<TToolingDecl>;
    Refs: TList<TToolingRef>;
    TypeRels: TList<TToolingTypeRel>;
    CallEdges: TList<TToolingCallEdge>;
    Scopes: TList<TToolingScope>;

    constructor Create;
    destructor Destroy; override;

    function MakeDeclKey(const AUnitName, AOwnerName, AKindStr, AName, ASig: string): string;
    procedure AddDiagnostic(const ADiag: TToolingDiagnostic);
    procedure AddDecl(const ADecl: TToolingDecl);
    procedure AddRef(const ARef: TToolingRef);
    procedure AddOrMergeRef(const ARef: TToolingRef);
    procedure AddTypeRel(const ARel: TToolingTypeRel);
    procedure AddCallEdge(const AEdge: TToolingCallEdge);
    procedure AddScope(const AScope: TToolingScope);
    procedure LinkIntfImpl(const AIntfKey, AImplKey: string);
    function FindDeclIndexByKey(const ADeclKey: string): Int;
    function FindDeclByKey(const ADeclKey: string): PToolingDecl;
    function TryGetDecl(const ADeclKey: string; out ADecl: TToolingDecl): Boolean;
    procedure Clear;
  end;

procedure ResetToolingDiagnostic(var ADiag: TToolingDiagnostic);
procedure ResetToolingDecl(var ADecl: TToolingDecl);
procedure ResetToolingRef(var ARef: TToolingRef);
procedure ResetToolingTypeRel(var ARel: TToolingTypeRel);
procedure ResetToolingCallEdge(var AEdge: TToolingCallEdge);

{ Walk an analysed unit or program AST to populate declarations, type
  relations, intf<->impl links, call edges, and resolved expression refs
  into AFacts.  Safe to call even after partial semantic analysis errors. }
procedure CollectASTToolingFacts(AFacts: TToolingFacts; ATable: TSymbolTable;
  AUnit: TUnit; AProg: TProgram; const AUnitName, AFileName: string);

implementation

procedure ResetToolingDiagnostic(var ADiag: TToolingDiagnostic);
begin
  ADiag.Code := '';
  ADiag.Message := '';
  ADiag.UnitName := '';
  ADiag.FileName := '';
  ADiag.MissingUnitHint := '';
  ADiag.MissingSymbolName := '';
  ADiag.Severity := tdsError;
  ADiag.Line := 0;
  ADiag.Col := 0;
  SetLength(ADiag.Related, 0);
end;

procedure ResetToolingDecl(var ADecl: TToolingDecl);
begin
  ADecl.DeclKey := '';
  ADecl.UnitName := '';
  ADecl.FileName := '';
  ADecl.OwnerName := '';
  ADecl.Name := '';
  ADecl.Signature := '';
  ADecl.TypeName := '';
  ADecl.GenericOriginUnit := '';
  ADecl.GenericOriginKey := '';
  ADecl.Kind := tdkType;
  ADecl.Visibility := mvPublic;
  ADecl.IsInterfaceSection := False;
  ADecl.IsStatic := False;
  ADecl.IsVirtual := False;
  ADecl.IsOverride := False;
  ADecl.IsExternal := False;
  ADecl.Line := 0;
  ADecl.Col := 0;
  ADecl.ImplDeclKey := '';
  ADecl.IntfDeclKey := '';
end;

procedure ResetToolingRef(var ARef: TToolingRef);
begin
  ARef.UnitName := '';
  ARef.FileName := '';
  ARef.Name := '';
  ARef.TargetDeclKey := '';
  ARef.TargetUnit := '';
  ARef.TargetQualified := '';
  ARef.ExprTypeName := '';
  ARef.ChosenOverloadKey := '';
  ARef.Kind := trkRead;
  ARef.Line := 0;
  ARef.Col := 0;
  ARef.IsVirtualCall := False;
end;

procedure ResetToolingTypeRel(var ARel: TToolingTypeRel);
begin
  ARel.SubTypeKey := '';
  ARel.SuperTypeKey := '';
  ARel.SubName := '';
  ARel.SuperName := '';
  ARel.UnitName := '';
  ARel.IsInterfaceImpl := False;
end;

procedure ResetToolingCallEdge(var AEdge: TToolingCallEdge);
begin
  AEdge.CallerDeclKey := '';
  AEdge.CalleeDeclKey := '';
  AEdge.UnitName := '';
  AEdge.Line := 0;
  AEdge.Col := 0;
  AEdge.IsVirtual := False;
end;

function MakeRefMapKey(ALine, ACol: Int; const AName: string): string;
begin
  Result := IntToStr(ALine) + ':' + IntToStr(ACol) + ':' + LowerCase(AName);
end;

{ TToolingFacts }

constructor TToolingFacts.Create;
begin
  inherited Create();
  Diagnostics := TList<TToolingDiagnostic>.Create();
  Decls := TList<TToolingDecl>.Create();
  Refs := TList<TToolingRef>.Create();
  TypeRels := TList<TToolingTypeRel>.Create();
  CallEdges := TList<TToolingCallEdge>.Create();
  Scopes := TList<TToolingScope>.Create();
  FDeclIndexMap := TDictionary<string, Int>.Create();
  FRefIndexMap := TDictionary<string, Int>.Create();
end;

destructor TToolingFacts.Destroy;
begin
  Diagnostics.Free();
  Decls.Free();
  Refs.Free();
  TypeRels.Free();
  CallEdges.Free();
  Scopes.Free();
  FDeclIndexMap.Free();
  FRefIndexMap.Free();
  inherited Destroy();
end;

function TToolingFacts.MakeDeclKey(const AUnitName, AOwnerName, AKindStr, AName, ASig: string): string;
begin
  Result := LowerCase(AUnitName) + '|' + LowerCase(AOwnerName) + '|' +
            LowerCase(AKindStr) + '|' + LowerCase(AName);
  if ASig <> '' then
    Result := Result + '|' + LowerCase(ASig);
end;

procedure TToolingFacts.AddDiagnostic(const ADiag: TToolingDiagnostic);
begin
  Diagnostics.Add(ADiag);
end;

procedure TToolingFacts.AddDecl(const ADecl: TToolingDecl);
var
  Idx: Int;
begin
  Idx := Decls.Count;
  Decls.Add(ADecl);
  FDeclIndexMap[LowerCase(ADecl.DeclKey)] := Idx;
end;

procedure TToolingFacts.AddRef(const ARef: TToolingRef);
var
  Idx: Int;
  Key: string;
begin
  Idx := Refs.Count;
  Refs.Add(ARef);
  if (ARef.Line > 0) and (ARef.Name <> '') then
  begin
    Key := MakeRefMapKey(ARef.Line, ARef.Col, ARef.Name);
    if not FRefIndexMap.ContainsKey(Key) then
      FRefIndexMap[Key] := Idx;
  end;
end;

procedure TToolingFacts.AddOrMergeRef(const ARef: TToolingRef);
var
  Idx: Int;
  Key: string;
  Cur: TToolingRef;
begin
  if (ARef.Line > 0) and (ARef.Name <> '') then
  begin
    Key := MakeRefMapKey(ARef.Line, ARef.Col, ARef.Name);
    if FRefIndexMap.TryGetValue(Key, Idx) and (Idx >= 0) and (Idx < Refs.Count) then
    begin
      Cur := Refs.Get(Idx);
      if (ARef.ExprTypeName <> '') and (Cur.ExprTypeName = '') then
        Cur.ExprTypeName := ARef.ExprTypeName;
      if (ARef.TargetDeclKey <> '') and (Cur.TargetDeclKey = '') then
        Cur.TargetDeclKey := ARef.TargetDeclKey;
      if (ARef.ChosenOverloadKey <> '') and (Cur.ChosenOverloadKey = '') then
        Cur.ChosenOverloadKey := ARef.ChosenOverloadKey;
      if (ARef.TargetUnit <> '') and (Cur.TargetUnit = '') then
        Cur.TargetUnit := ARef.TargetUnit;
      if (ARef.TargetQualified <> '') and (Cur.TargetQualified = '') then
        Cur.TargetQualified := ARef.TargetQualified;
      if ARef.IsVirtualCall then
        Cur.IsVirtualCall := True;
      if (Cur.Kind = trkRead) and (ARef.Kind <> trkRead) then
        Cur.Kind := ARef.Kind;
      Refs.SetItem(Idx, Cur);
      Exit;
    end;
  end;
  AddRef(ARef);
end;

procedure TToolingFacts.AddTypeRel(const ARel: TToolingTypeRel);
begin
  TypeRels.Add(ARel);
end;

procedure TToolingFacts.AddCallEdge(const AEdge: TToolingCallEdge);
begin
  CallEdges.Add(AEdge);
end;

procedure TToolingFacts.AddScope(const AScope: TToolingScope);
begin
  Scopes.Add(AScope);
end;

function TToolingFacts.FindDeclIndexByKey(const ADeclKey: string): Int;
var
  Idx: Int;
begin
  Result := -1;
  if FDeclIndexMap.TryGetValue(LowerCase(ADeclKey), Idx) and
     (Idx >= 0) and (Idx < Decls.Count) then
    Result := Idx;
end;

procedure TToolingFacts.LinkIntfImpl(const AIntfKey, AImplKey: string);
var
  Idx: Int;
  D: TToolingDecl;
begin
  Idx := FindDeclIndexByKey(AIntfKey);
  if Idx >= 0 then
  begin
    D := Decls.Get(Idx);
    D.ImplDeclKey := AImplKey;
    Decls.SetItem(Idx, D);
  end;
  Idx := FindDeclIndexByKey(AImplKey);
  if Idx >= 0 then
  begin
    D := Decls.Get(Idx);
    D.IntfDeclKey := AIntfKey;
    Decls.SetItem(Idx, D);
  end;
end;

function TToolingFacts.FindDeclByKey(const ADeclKey: string): PToolingDecl;
var
  Idx: Int;
begin
  Result := nil;
  Idx := FindDeclIndexByKey(ADeclKey);
  if (Idx >= 0) and (Decls.FData <> nil) then
    Result := Pointer(Decls.FData) + Idx * SizeOf(TToolingDecl);
end;

function TToolingFacts.TryGetDecl(const ADeclKey: string; out ADecl: TToolingDecl): Boolean;
var
  Idx: Int;
begin
  Result := False;
  Idx := FindDeclIndexByKey(ADeclKey);
  if Idx >= 0 then
  begin
    ADecl := Decls.Get(Idx);
    Result := True;
  end;
end;

procedure TToolingFacts.Clear;
begin
  Diagnostics.Clear();
  Decls.Clear();
  Refs.Clear();
  TypeRels.Clear();
  CallEdges.Clear();
  Scopes.Clear();
  FDeclIndexMap.Clear();
  FRefIndexMap.Clear();
end;

{ ------------------------------------------------------------------ }
{  AST Fact Collector                                                 }
{ ------------------------------------------------------------------ }

type
  TToolingFactCollector = class
  private
    FFacts: TToolingFacts;
    FTable: TSymbolTable;
    FUnitName: string;
    FFileName: string;
    FCurCallerKey: string;
    FCurLocalOwner: string;
    FCurLocalSig: string;

    function IsSyntheticName(const AName: string): Boolean;
    function ResolveTypeName(ATypeDesc: TTypeDesc; const AFallback: string): string;
    function NormalizeSigType(ATypeDesc: TTypeDesc; const ARawName: string;
      AIsOpenArray: Boolean): string;
    function MethodParamSig(ADecl: TMethodDecl): string;
    function FormatMethodSignature(ADecl: TMethodDecl; AIsMember: Boolean): string;
    function FormatProcTypeSignature(ADef: TProceduralTypeDef): string;
    procedure MethodKindAndStr(ADecl: TMethodDecl; AIsMember: Boolean;
      out AKind: TToolingDeclKind; out AKindStr: string);
    function ResolveTypeUnit(const ATypeName: string): string;
    function CalleeDeclKeyForMethod(ADecl: TMethodDecl): string;
    function IsVirtualCall(ADecl: TMethodDecl;
      AIsStaticCall, AIsConstructorCall, AIsInterfaceCall: Boolean): Boolean;
    function ConstTypeName(ACD: TConstDecl): string;
    function ResolveLocalOrParamKey(const AName: string): string;
    function HasNonForwardTypeDecl(ATypeDecls: TObjectList; const AName: string): Boolean;

    procedure CollectConstDecls(AConsts: TObjectList; const AOwnerName: string;
      AIsIntf, AIsTypeMember: Boolean);
    procedure CollectVarDecls(AVars: TObjectList; const AOwnerName, AOwnerSig: string;
      AIsGlobal, AIsIntf: Boolean);
    procedure CollectFieldDecls(AFields: TObjectList; const AOwnerName: string;
      AIsIntf: Boolean);
    procedure CollectPropertyDecls(AProps: TObjectList; const AOwnerName: string;
      AIsIntf: Boolean);
    procedure CollectParams(AParams: TObjectList; const ARoutineOwner, AParamSig: string;
      AIsIntf: Boolean; AFallbackLine, AFallbackCol: Int);
    procedure CollectTypeMembersClass(ACT: TClassTypeDef; const ATypeDeclKey, AQualOwner: string;
      AIsIntf: Boolean);
    procedure CollectTypeMembersRecord(ART: TRecordTypeDef; const AQualOwner: string;
      AIsIntf: Boolean);
    procedure CollectTypeMembersInterface(AIT: TInterfaceTypeDef;
      const ATypeDeclKey, AQualOwner: string; AIsIntf: Boolean);
    procedure CollectTypeDecls(ATypeDecls: TObjectList; const AOwnerName: string;
      AIsIntf: Boolean);
    procedure CollectMemberMethodDecl(AMDecl: TMethodDecl; const AOwnerName: string;
      AIsIntf: Boolean);
    procedure CollectProcDecls(AProcs: TObjectList; const AEnclosingOwner: string;
      AIsIntf: Boolean);
    procedure CollectRoutineBody(ABody: TBlock; const ACallerKey, ALocalOwner, ALocalSig: string);
    procedure CollectBlockTop(ABlock: TBlock; AIsIntf: Boolean; const AModuleKey: string);

    procedure WalkStmtList(AStmts: TObjectList);
    procedure WalkStmt(AStmt: TASTStmt);
    procedure WalkExpr(AExpr: TASTExpr);
  public
    constructor Create(AFacts: TToolingFacts; ATable: TSymbolTable;
      const AUnitName, AFileName: string);
    procedure CollectUnit(AUnit: TUnit);
    procedure CollectProgram(AProg: TProgram);
  end;

constructor TToolingFactCollector.Create(AFacts: TToolingFacts; ATable: TSymbolTable;
  const AUnitName, AFileName: string);
begin
  inherited Create();
  FFacts := AFacts;
  FTable := ATable;
  FUnitName := AUnitName;
  FFileName := AFileName;
  FCurCallerKey := '';
  FCurLocalOwner := '';
  FCurLocalSig := '';
end;

function TToolingFactCollector.IsSyntheticName(const AName: string): Boolean;
begin
  Result := (Length(AName) >= 2) and (Copy(AName, 0, 2) = '__');
end;

function TToolingFactCollector.ResolveTypeName(ATypeDesc: TTypeDesc;
  const AFallback: string): string;
begin
  if (ATypeDesc <> nil) and (ATypeDesc.Name <> '') then
    Result := ATypeDesc.Name
  else
    Result := AFallback;
end;

function TToolingFactCollector.NormalizeSigType(ATypeDesc: TTypeDesc;
  const ARawName: string; AIsOpenArray: Boolean): string;
var
  S: string;
begin
  if (ATypeDesc <> nil) and (ATypeDesc.Name <> '') then
  begin
    Result := LowerCase(ATypeDesc.Name);
    Exit;
  end;
  S := LowerCase(Trim(ARawName));
  if S = 'int' then
    S := 'int64'
  else if S = 'uint' then
    S := 'uint64'
  else if S = 'float' then
    S := 'float64'
  else if S = 'uint8' then
    S := 'byte';
  if AIsOpenArray then
    Result := 'array of ' + S
  else
    Result := S;
end;

function TToolingFactCollector.MethodParamSig(ADecl: TMethodDecl): string;
var
  I: Int;
  Par: TMethodParam;
  Part: string;
begin
  Result := '';
  if (ADecl = nil) or (ADecl.Params = nil) then
    Exit;
  for I := 0 to ADecl.Params.Count - 1 do
  begin
    Par := TMethodParam(ADecl.Params.Items[I]);
    Part := NormalizeSigType(Par.ResolvedType, Par.TypeName, Par.IsOpenArray);
    if Par.IsVarParam then
      Part := 'var ' + Part;
    if I > 0 then
      Result := Result + ',';
    Result := Result + Part;
  end;
end;

function TToolingFactCollector.FormatMethodSignature(ADecl: TMethodDecl;
  AIsMember: Boolean): string;
var
  I: Int;
  Par: TMethodParam;
  Prefix, ParamStr, ModeStr, TypeStr, RetStr: string;
begin
  if ADecl = nil then
  begin
    Result := '';
    Exit;
  end;
  if ADecl.IsOperator then
    Prefix := 'class operator '
  else if ADecl.IsConstructor then
    Prefix := 'constructor '
  else if AIsMember and SameText(ADecl.Name, 'Destroy') and
          (not ADecl.IsStatic) and (ADecl.ReturnTypeName = '') then
    Prefix := 'destructor '
  else if (ADecl.ReturnTypeName <> '') or (ADecl.ResolvedReturnType <> nil) then
  begin
    if ADecl.IsStatic then
      Prefix := 'static function '
    else
      Prefix := 'function ';
  end
  else
  begin
    if ADecl.IsStatic then
      Prefix := 'static procedure '
    else
      Prefix := 'procedure ';
  end;

  ParamStr := '';
  if ADecl.Params <> nil then
    for I := 0 to ADecl.Params.Count - 1 do
    begin
      Par := TMethodParam(ADecl.Params.Items[I]);
      if Par.IsOutParam then
        ModeStr := 'out '
      else if Par.IsVarParam then
        ModeStr := 'var '
      else if Par.IsConstParam then
        ModeStr := 'const '
      else
        ModeStr := '';
      TypeStr := ResolveTypeName(Par.ResolvedType, Par.TypeName);
      if Par.IsOpenArray and (Par.ResolvedType = nil) then
        TypeStr := 'array of ' + TypeStr;
      if I > 0 then
        ParamStr := ParamStr + '; ';
      ParamStr := ParamStr + ModeStr + Par.ParamName + ': ' + TypeStr;
    end;

  Result := Prefix + ADecl.Name + '(' + ParamStr + ')';
  RetStr := ResolveTypeName(ADecl.ResolvedReturnType, ADecl.ReturnTypeName);
  if RetStr <> '' then
    Result := Result + ': ' + RetStr;
end;

function TToolingFactCollector.FormatProcTypeSignature(ADef: TProceduralTypeDef): string;
var
  I: Int;
  Par: TMethodParam;
  Prefix, ParamStr, ModeStr, TypeStr: string;
begin
  Prefix := '';
  if ADef.IsReference then
    Prefix := 'reference to ';
  if ADef.IsFunction then
    Prefix := Prefix + 'function'
  else
    Prefix := Prefix + 'procedure';
  ParamStr := '';
  if ADef.Params <> nil then
    for I := 0 to ADef.Params.Count - 1 do
    begin
      Par := TMethodParam(ADef.Params.Items[I]);
      if Par.IsOutParam then
        ModeStr := 'out '
      else if Par.IsVarParam then
        ModeStr := 'var '
      else if Par.IsConstParam then
        ModeStr := 'const '
      else
        ModeStr := '';
      TypeStr := ResolveTypeName(Par.ResolvedType, Par.TypeName);
      if I > 0 then
        ParamStr := ParamStr + '; ';
      ParamStr := ParamStr + ModeStr + Par.ParamName + ': ' + TypeStr;
    end;
  Result := Prefix + '(' + ParamStr + ')';
  if ADef.IsFunction and (ADef.ReturnTypeName <> '') then
    Result := Result + ': ' + ADef.ReturnTypeName;
  if ADef.IsMethodPtr then
    Result := Result + ' of object';
end;

procedure TToolingFactCollector.MethodKindAndStr(ADecl: TMethodDecl; AIsMember: Boolean;
  out AKind: TToolingDeclKind; out AKindStr: string);
begin
  if ADecl.IsOperator then
  begin
    AKind := tdkOperator;
    AKindStr := 'operator';
  end
  else if ADecl.IsConstructor then
  begin
    AKind := tdkConstructor;
    AKindStr := 'constructor';
  end
  else if AIsMember and SameText(ADecl.Name, 'Destroy') and
          (not ADecl.IsStatic) and (ADecl.ReturnTypeName = '') then
  begin
    AKind := tdkDestructor;
    AKindStr := 'destructor';
  end
  else if AIsMember then
  begin
    AKind := tdkMethod;
    AKindStr := 'method';
  end
  else if (ADecl.ReturnTypeName <> '') or (ADecl.ResolvedReturnType <> nil) then
  begin
    AKind := tdkFunction;
    AKindStr := 'function';
  end
  else
  begin
    AKind := tdkProcedure;
    AKindStr := 'procedure';
  end;
end;

function TToolingFactCollector.ResolveTypeUnit(const ATypeName: string): string;
var
  TD: TTypeDesc;
  Sym: TSymbol;
begin
  Result := FUnitName;
  if ATypeName = '' then
    Exit;
  if FTable <> nil then
  begin
    TD := FTable.FindType(ATypeName);
    if TD <> nil then
    begin
      if TD.OwningUnit <> '' then
      begin
        Result := TD.OwningUnit;
        Exit;
      end;
      Sym := FTable.Lookup(ATypeName);
      if (Sym <> nil) and (Sym.OwningUnit <> '') then
      begin
        Result := Sym.OwningUnit;
        Exit;
      end;
      if SameText(ATypeName, 'TObject') or SameText(ATypeName, 'TCustomAttribute') then
      begin
        Result := 'System';
        Exit;
      end;
    end;
  end;
end;

function TToolingFactCollector.CalleeDeclKeyForMethod(ADecl: TMethodDecl): string;
var
  TargetUnit, KindStr, Sig: string;
  Kind: TToolingDeclKind;
begin
  if ADecl = nil then
  begin
    Result := '';
    Exit;
  end;
  TargetUnit := ADecl.OwningUnit;
  if TargetUnit = '' then
  begin
    if ADecl.OwnerTypeName <> '' then
      TargetUnit := ResolveTypeUnit(ADecl.OwnerTypeName)
    else
      TargetUnit := FUnitName;
  end;
  MethodKindAndStr(ADecl, ADecl.OwnerTypeName <> '', Kind, KindStr);
  Sig := MethodParamSig(ADecl);
  Result := FFacts.MakeDeclKey(TargetUnit, ADecl.OwnerTypeName, KindStr, ADecl.Name, Sig);
end;

function TToolingFactCollector.IsVirtualCall(ADecl: TMethodDecl;
  AIsStaticCall, AIsConstructorCall, AIsInterfaceCall: Boolean): Boolean;
begin
  if AIsInterfaceCall then
  begin
    Result := True;
    Exit;
  end;
  if AIsStaticCall or AIsConstructorCall or (ADecl = nil) then
  begin
    Result := False;
    Exit;
  end;
  Result := (ADecl.VTableSlot >= 0) or ADecl.IsVirtual or ADecl.IsOverride or ADecl.IsAbstract;
end;

function TToolingFactCollector.ConstTypeName(ACD: TConstDecl): string;
begin
  if ACD.TypeName <> '' then
    Result := ACD.TypeName
  else if ACD.IsString then
    Result := 'string'
  else if ACD.IsFloat then
    Result := 'Float64'
  else if ACD.IsArrayConst then
    Result := 'array'
  else if ACD.IsSet then
    Result := 'set'
  else
    Result := 'Int64';
end;

function TToolingFactCollector.ResolveLocalOrParamKey(const AName: string): string;
var
  Key: string;
begin
  Result := '';
  if (FCurLocalOwner = '') or (AName = '') then
    Exit;
  Key := FFacts.MakeDeclKey(FUnitName, FCurLocalOwner, 'local', AName, FCurLocalSig);
  if FFacts.FindDeclIndexByKey(Key) >= 0 then
  begin
    Result := Key;
    Exit;
  end;
  Key := FFacts.MakeDeclKey(FUnitName, FCurLocalOwner, 'param', AName, FCurLocalSig);
  if FFacts.FindDeclIndexByKey(Key) >= 0 then
    Result := Key;
end;

function TToolingFactCollector.HasNonForwardTypeDecl(ATypeDecls: TObjectList;
  const AName: string): Boolean;
var
  I: Int;
  TD: TTypeDecl;
begin
  Result := False;
  if ATypeDecls = nil then
    Exit;
  for I := 0 to ATypeDecls.Count - 1 do
  begin
    TD := TTypeDecl(ATypeDecls.Items[I]);
    if not SameText(TD.Name, AName) then
      Continue;
    if (TD.Def is TClassTypeDef) and TClassTypeDef(TD.Def).IsForward then
      Continue;
    if (TD.Def is TInterfaceTypeDef) and TInterfaceTypeDef(TD.Def).IsForward then
      Continue;
    Result := True;
    Exit;
  end;
end;

procedure TToolingFactCollector.CollectConstDecls(AConsts: TObjectList;
  const AOwnerName: string; AIsIntf, AIsTypeMember: Boolean);
var
  I: Int;
  CD: TConstDecl;
  Decl: TToolingDecl;
begin
  if AConsts = nil then
    Exit;
  for I := 0 to AConsts.Count - 1 do
  begin
    CD := TConstDecl(AConsts.Items[I]);
    ResetToolingDecl(Decl);
    Decl.DeclKey := FFacts.MakeDeclKey(FUnitName, AOwnerName, 'const', CD.Name, '');
    Decl.UnitName := FUnitName;
    Decl.FileName := FFileName;
    Decl.OwnerName := AOwnerName;
    Decl.Name := CD.Name;
    Decl.TypeName := ConstTypeName(CD);
    Decl.Kind := tdkConst;
    Decl.Visibility := CD.Visibility;
    Decl.IsInterfaceSection := AIsIntf;
    Decl.IsStatic := AIsTypeMember;
    Decl.Line := CD.Line;
    Decl.Col := CD.Col;
    FFacts.AddDecl(Decl);
  end;
end;

procedure TToolingFactCollector.CollectVarDecls(AVars: TObjectList;
  const AOwnerName, AOwnerSig: string; AIsGlobal, AIsIntf: Boolean);
var
  I, J: Int;
  VD: TVarDecl;
  VName, KindStr, TypeStr: string;
  Decl: TToolingDecl;
begin
  if AVars = nil then
    Exit;
  for I := 0 to AVars.Count - 1 do
  begin
    VD := TVarDecl(AVars.Items[I]);
    TypeStr := ResolveTypeName(VD.ResolvedType, VD.TypeName);
    for J := 0 to VD.Names.Count - 1 do
    begin
      VName := VD.Names.Strings[J];
      if IsSyntheticName(VName) then
        Continue;
      ResetToolingDecl(Decl);
      if VD.IsThreadVar then
      begin
        Decl.Kind := tdkThreadVar;
        KindStr := 'threadvar';
      end
      else if AIsGlobal then
      begin
        Decl.Kind := tdkGlobalVar;
        KindStr := 'var';
      end
      else
      begin
        Decl.Kind := tdkLocalVar;
        KindStr := 'local';
      end;
      Decl.DeclKey := FFacts.MakeDeclKey(FUnitName, AOwnerName, KindStr, VName, AOwnerSig);
      Decl.UnitName := FUnitName;
      Decl.FileName := FFileName;
      Decl.OwnerName := AOwnerName;
      Decl.Name := VName;
      Decl.TypeName := TypeStr;
      Decl.Visibility := mvPublic;
      Decl.IsInterfaceSection := AIsIntf;
      Decl.Line := VD.Line;
      Decl.Col := VD.Col;
      FFacts.AddDecl(Decl);
    end;
  end;
end;

procedure TToolingFactCollector.CollectFieldDecls(AFields: TObjectList;
  const AOwnerName: string; AIsIntf: Boolean);
var
  I, J: Int;
  FD: TFieldDecl;
  FName, TypeStr: string;
  Decl: TToolingDecl;
begin
  if AFields = nil then
    Exit;
  for I := 0 to AFields.Count - 1 do
  begin
    FD := TFieldDecl(AFields.Items[I]);
    TypeStr := ResolveTypeName(FD.ResolvedType, FD.TypeName);
    for J := 0 to FD.Names.Count - 1 do
    begin
      FName := FD.Names.Strings[J];
      ResetToolingDecl(Decl);
      Decl.DeclKey := FFacts.MakeDeclKey(FUnitName, AOwnerName, 'field', FName, '');
      Decl.UnitName := FUnitName;
      Decl.FileName := FFileName;
      Decl.OwnerName := AOwnerName;
      Decl.Name := FName;
      Decl.TypeName := TypeStr;
      Decl.Kind := tdkField;
      Decl.Visibility := FD.Visibility;
      Decl.IsInterfaceSection := AIsIntf;
      Decl.IsStatic := FD.IsClassVar;
      Decl.Line := FD.Line;
      Decl.Col := FD.Col;
      FFacts.AddDecl(Decl);
    end;
  end;
end;

procedure TToolingFactCollector.CollectPropertyDecls(AProps: TObjectList;
  const AOwnerName: string; AIsIntf: Boolean);
var
  I: Int;
  PD: TPropertyDecl;
  Decl: TToolingDecl;
begin
  if AProps = nil then
    Exit;
  for I := 0 to AProps.Count - 1 do
  begin
    PD := TPropertyDecl(AProps.Items[I]);
    ResetToolingDecl(Decl);
    Decl.DeclKey := FFacts.MakeDeclKey(FUnitName, AOwnerName, 'property', PD.Name, '');
    Decl.UnitName := FUnitName;
    Decl.FileName := FFileName;
    Decl.OwnerName := AOwnerName;
    Decl.Name := PD.Name;
    Decl.TypeName := PD.TypeName;
    if PD.IndexParamName <> '' then
      Decl.Signature := 'property ' + PD.Name + '[' + PD.IndexParamName + ': ' +
                        PD.IndexTypeName + ']: ' + PD.TypeName
    else
      Decl.Signature := 'property ' + PD.Name + ': ' + PD.TypeName;
    Decl.Kind := tdkProperty;
    Decl.Visibility := PD.Visibility;
    Decl.IsInterfaceSection := AIsIntf;
    Decl.IsStatic := PD.IsStatic;
    Decl.Line := PD.Line;
    Decl.Col := PD.Col;
    FFacts.AddDecl(Decl);
  end;
end;

procedure TToolingFactCollector.CollectParams(AParams: TObjectList;
  const ARoutineOwner, AParamSig: string; AIsIntf: Boolean;
  AFallbackLine, AFallbackCol: Int);
var
  I: Int;
  Par: TMethodParam;
  TypeStr: string;
  Decl: TToolingDecl;
begin
  if AParams = nil then
    Exit;
  for I := 0 to AParams.Count - 1 do
  begin
    Par := TMethodParam(AParams.Items[I]);
    if IsSyntheticName(Par.ParamName) then
      Continue;
    TypeStr := ResolveTypeName(Par.ResolvedType, Par.TypeName);
    if Par.IsOpenArray and (Par.ResolvedType = nil) then
      TypeStr := 'array of ' + TypeStr;
    ResetToolingDecl(Decl);
    Decl.DeclKey := FFacts.MakeDeclKey(FUnitName, ARoutineOwner, 'param', Par.ParamName, AParamSig);
    Decl.UnitName := FUnitName;
    Decl.FileName := FFileName;
    Decl.OwnerName := ARoutineOwner;
    Decl.Name := Par.ParamName;
    Decl.TypeName := TypeStr;
    Decl.Kind := tdkParam;
    Decl.Visibility := mvPublic;
    Decl.IsInterfaceSection := AIsIntf;
    if Par.Line > 0 then
    begin
      Decl.Line := Par.Line;
      Decl.Col := Par.Col;
    end
    else
    begin
      Decl.Line := AFallbackLine;
      Decl.Col := AFallbackCol;
    end;
    FFacts.AddDecl(Decl);
  end;
end;

procedure TToolingFactCollector.CollectMemberMethodDecl(AMDecl: TMethodDecl;
  const AOwnerName: string; AIsIntf: Boolean);
var
  Kind: TToolingDeclKind;
  KindStr, Sig, DeclKey, RoutineOwner: string;
  Decl: TToolingDecl;
begin
  if (AMDecl = nil) or AMDecl.IsAnonThunk or IsSyntheticName(AMDecl.Name) then
    Exit;
  MethodKindAndStr(AMDecl, True, Kind, KindStr);
  Sig := MethodParamSig(AMDecl);
  DeclKey := FFacts.MakeDeclKey(FUnitName, AOwnerName, KindStr, AMDecl.Name, Sig);
  ResetToolingDecl(Decl);
  Decl.DeclKey := DeclKey;
  Decl.UnitName := FUnitName;
  Decl.FileName := FFileName;
  Decl.OwnerName := AOwnerName;
  Decl.Name := AMDecl.Name;
  Decl.Signature := FormatMethodSignature(AMDecl, True);
  Decl.TypeName := ResolveTypeName(AMDecl.ResolvedReturnType, AMDecl.ReturnTypeName);
  Decl.Kind := Kind;
  Decl.Visibility := AMDecl.Visibility;
  Decl.IsInterfaceSection := AIsIntf;
  Decl.IsStatic := AMDecl.IsStatic;
  Decl.IsVirtual := AMDecl.IsVirtual or AMDecl.IsAbstract;
  Decl.IsOverride := AMDecl.IsOverride;
  Decl.IsExternal := AMDecl.IsExternal;
  Decl.Line := AMDecl.Line;
  Decl.Col := AMDecl.Col;
  FFacts.AddDecl(Decl);

  RoutineOwner := AOwnerName + '.' + AMDecl.Name;
  CollectParams(AMDecl.Params, RoutineOwner, Sig, AIsIntf, AMDecl.Line, AMDecl.Col);
  if AMDecl.Body <> nil then
    CollectRoutineBody(AMDecl.Body, DeclKey, RoutineOwner, Sig);
end;

procedure TToolingFactCollector.CollectTypeMembersClass(ACT: TClassTypeDef;
  const ATypeDeclKey, AQualOwner: string; AIsIntf: Boolean);
var
  I: Int;
  IntfName, SuperUnit: string;
  Rel: TToolingTypeRel;
begin
  if ACT = nil then
    Exit;
  if ACT.ParentName <> '' then
  begin
    SuperUnit := ResolveTypeUnit(ACT.ParentName);
    ResetToolingTypeRel(Rel);
    Rel.SubTypeKey := ATypeDeclKey;
    Rel.SuperTypeKey := FFacts.MakeDeclKey(SuperUnit, '', 'type', ACT.ParentName, '');
    Rel.SubName := AQualOwner;
    Rel.SuperName := ACT.ParentName;
    Rel.UnitName := FUnitName;
    Rel.IsInterfaceImpl := False;
    FFacts.AddTypeRel(Rel);
  end;
  if ACT.ImplementsNames <> nil then
    for I := 0 to ACT.ImplementsNames.Count - 1 do
    begin
      IntfName := ACT.ImplementsNames.Strings[I];
      SuperUnit := ResolveTypeUnit(IntfName);
      ResetToolingTypeRel(Rel);
      Rel.SubTypeKey := ATypeDeclKey;
      Rel.SuperTypeKey := FFacts.MakeDeclKey(SuperUnit, '', 'type', IntfName, '');
      Rel.SubName := AQualOwner;
      Rel.SuperName := IntfName;
      Rel.UnitName := FUnitName;
      Rel.IsInterfaceImpl := True;
      FFacts.AddTypeRel(Rel);
    end;
  CollectTypeDecls(ACT.NestedTypeDecls, AQualOwner, AIsIntf);
  CollectConstDecls(ACT.ConstDecls, AQualOwner, AIsIntf, True);
  CollectFieldDecls(ACT.Fields, AQualOwner, AIsIntf);
  CollectPropertyDecls(ACT.Properties, AQualOwner, AIsIntf);
  if ACT.Methods <> nil then
    for I := 0 to ACT.Methods.Count - 1 do
      CollectMemberMethodDecl(TMethodDecl(ACT.Methods.Items[I]), AQualOwner, AIsIntf);
end;

procedure TToolingFactCollector.CollectTypeMembersRecord(ART: TRecordTypeDef;
  const AQualOwner: string; AIsIntf: Boolean);
var
  I: Int;
begin
  if ART = nil then
    Exit;
  CollectTypeDecls(ART.NestedTypeDecls, AQualOwner, AIsIntf);
  CollectConstDecls(ART.ConstDecls, AQualOwner, AIsIntf, True);
  CollectFieldDecls(ART.Fields, AQualOwner, AIsIntf);
  CollectPropertyDecls(ART.Properties, AQualOwner, AIsIntf);
  if ART.Methods <> nil then
    for I := 0 to ART.Methods.Count - 1 do
      CollectMemberMethodDecl(TMethodDecl(ART.Methods.Items[I]), AQualOwner, AIsIntf);
end;

procedure TToolingFactCollector.CollectTypeMembersInterface(AIT: TInterfaceTypeDef;
  const ATypeDeclKey, AQualOwner: string; AIsIntf: Boolean);
var
  I: Int;
  SuperUnit: string;
  Rel: TToolingTypeRel;
begin
  if AIT = nil then
    Exit;
  if AIT.ParentName <> '' then
  begin
    SuperUnit := ResolveTypeUnit(AIT.ParentName);
    ResetToolingTypeRel(Rel);
    Rel.SubTypeKey := ATypeDeclKey;
    Rel.SuperTypeKey := FFacts.MakeDeclKey(SuperUnit, '', 'type', AIT.ParentName, '');
    Rel.SubName := AQualOwner;
    Rel.SuperName := AIT.ParentName;
    Rel.UnitName := FUnitName;
    Rel.IsInterfaceImpl := False;
    FFacts.AddTypeRel(Rel);
  end;
  CollectPropertyDecls(AIT.Properties, AQualOwner, AIsIntf);
  if AIT.Methods <> nil then
    for I := 0 to AIT.Methods.Count - 1 do
      CollectMemberMethodDecl(TMethodDecl(AIT.Methods.Items[I]), AQualOwner, AIsIntf);
end;

procedure TToolingFactCollector.CollectTypeDecls(ATypeDecls: TObjectList;
  const AOwnerName: string; AIsIntf: Boolean);
var
  I, J: Int;
  TD: TTypeDecl;
  Decl, MDecl: TToolingDecl;
  QualOwner, EnumMember: string;
  ET: TEnumTypeDef;
begin
  if ATypeDecls = nil then
    Exit;
  for I := 0 to ATypeDecls.Count - 1 do
  begin
    TD := TTypeDecl(ATypeDecls.Items[I]);
    if ((TD.Def is TClassTypeDef) and TClassTypeDef(TD.Def).IsForward) or
       ((TD.Def is TInterfaceTypeDef) and TInterfaceTypeDef(TD.Def).IsForward) then
    begin
      if HasNonForwardTypeDecl(ATypeDecls, TD.Name) then
        Continue;
    end;

    ResetToolingDecl(Decl);
    Decl.DeclKey := FFacts.MakeDeclKey(FUnitName, AOwnerName, 'type', TD.Name, '');
    Decl.UnitName := FUnitName;
    Decl.FileName := FFileName;
    Decl.OwnerName := AOwnerName;
    Decl.Name := TD.Name;
    Decl.Visibility := TD.Visibility;
    Decl.IsInterfaceSection := AIsIntf;
    Decl.Line := TD.Line;
    Decl.Col := TD.Col;

    if (TD.Def is TClassTypeDef) or (TD.Def is TGenericTypeDef) then
      Decl.Kind := tdkClass
    else if (TD.Def is TRecordTypeDef) or (TD.Def is TGenericRecordDef) then
      Decl.Kind := tdkRecord
    else if (TD.Def is TInterfaceTypeDef) or (TD.Def is TGenericInterfaceDef) then
      Decl.Kind := tdkInterface
    else if TD.Def is TEnumTypeDef then
      Decl.Kind := tdkEnum
    else
    begin
      Decl.Kind := tdkType;
      if TD.Def is TTypeAliasDef then
        Decl.TypeName := TTypeAliasDef(TD.Def).TypeName
      else if TD.Def is TSetTypeDef then
        Decl.TypeName := 'set of ' + TSetTypeDef(TD.Def).BaseTypeName
      else if TD.Def is TProceduralTypeDef then
      begin
        Decl.TypeName := TProceduralTypeDef(TD.Def).ReturnTypeName;
        Decl.Signature := FormatProcTypeSignature(TProceduralTypeDef(TD.Def));
      end;
    end;

    FFacts.AddDecl(Decl);

    if AOwnerName <> '' then
      QualOwner := AOwnerName + '.' + TD.Name
    else
      QualOwner := TD.Name;

    if TD.Def is TClassTypeDef then
      CollectTypeMembersClass(TClassTypeDef(TD.Def), Decl.DeclKey, QualOwner, AIsIntf)
    else if TD.Def is TGenericTypeDef then
      CollectTypeMembersClass(TGenericTypeDef(TD.Def).ClassDef, Decl.DeclKey, QualOwner, AIsIntf)
    else if TD.Def is TRecordTypeDef then
      CollectTypeMembersRecord(TRecordTypeDef(TD.Def), QualOwner, AIsIntf)
    else if TD.Def is TGenericRecordDef then
      CollectTypeMembersRecord(TGenericRecordDef(TD.Def).RecordDef, QualOwner, AIsIntf)
    else if TD.Def is TInterfaceTypeDef then
      CollectTypeMembersInterface(TInterfaceTypeDef(TD.Def), Decl.DeclKey, QualOwner, AIsIntf)
    else if TD.Def is TGenericInterfaceDef then
      CollectTypeMembersInterface(TGenericInterfaceDef(TD.Def).IntfDef, Decl.DeclKey, QualOwner, AIsIntf)
    else if TD.Def is TEnumTypeDef then
    begin
      ET := TEnumTypeDef(TD.Def);
      if ET.Members <> nil then
        for J := 0 to ET.Members.Count - 1 do
        begin
          EnumMember := ET.Members.Strings[J];
          ResetToolingDecl(MDecl);
          MDecl.DeclKey := FFacts.MakeDeclKey(FUnitName, QualOwner, 'enummember', EnumMember, '');
          MDecl.UnitName := FUnitName;
          MDecl.FileName := FFileName;
          MDecl.OwnerName := QualOwner;
          MDecl.Name := EnumMember;
          MDecl.TypeName := QualOwner;
          MDecl.Kind := tdkEnumMember;
          MDecl.Visibility := TD.Visibility;
          MDecl.IsInterfaceSection := AIsIntf;
          MDecl.Line := TD.Line;
          MDecl.Col := TD.Col;
          FFacts.AddDecl(MDecl);
        end;
    end;
  end;
end;

procedure TToolingFactCollector.CollectProcDecls(AProcs: TObjectList;
  const AEnclosingOwner: string; AIsIntf: Boolean);
var
  I: Int;
  MD: TMethodDecl;
  Kind: TToolingDeclKind;
  KindStr, Sig, BaseKey, ImplKey, RoutineOwner: string;
  Decl, Existing: TToolingDecl;
  HasExisting: Boolean;
begin
  if AProcs = nil then
    Exit;
  for I := 0 to AProcs.Count - 1 do
  begin
    MD := TMethodDecl(AProcs.Items[I]);
    if MD = nil then
      Continue;
    if MD.IsUnitSection then
    begin
      if MD.Body <> nil then
        WalkStmtList(MD.Body.Stmts);
      Continue;
    end;
    if MD.IsAnonThunk or IsSyntheticName(MD.Name) then
      Continue;

    if MD.OwnerTypeName <> '' then
    begin
      { Out-of-line method implementation: ClassName.MethodName }
      MethodKindAndStr(MD, True, Kind, KindStr);
      Sig := MethodParamSig(MD);
      BaseKey := FFacts.MakeDeclKey(FUnitName, MD.OwnerTypeName, KindStr, MD.Name, Sig);
      ImplKey := FFacts.MakeDeclKey(FUnitName, MD.OwnerTypeName, KindStr + ':impl', MD.Name, Sig);
      HasExisting := FFacts.TryGetDecl(BaseKey, Existing);

      ResetToolingDecl(Decl);
      Decl.DeclKey := ImplKey;
      Decl.UnitName := FUnitName;
      Decl.FileName := FFileName;
      Decl.OwnerName := MD.OwnerTypeName;
      Decl.Name := MD.Name;
      Decl.Signature := FormatMethodSignature(MD, True);
      Decl.TypeName := ResolveTypeName(MD.ResolvedReturnType, MD.ReturnTypeName);
      Decl.Kind := Kind;
      Decl.IsInterfaceSection := False;
      Decl.IsStatic := MD.IsStatic;
      Decl.IsVirtual := MD.IsVirtual or MD.IsAbstract;
      Decl.IsOverride := MD.IsOverride;
      Decl.IsExternal := MD.IsExternal;
      Decl.Line := MD.Line;
      Decl.Col := MD.Col;
      if HasExisting then
      begin
        Decl.Visibility := Existing.Visibility;
        if not Decl.IsStatic then Decl.IsStatic := Existing.IsStatic;
        if not Decl.IsVirtual then Decl.IsVirtual := Existing.IsVirtual;
        if not Decl.IsOverride then Decl.IsOverride := Existing.IsOverride;
      end;
      FFacts.AddDecl(Decl);
      if HasExisting then
        FFacts.LinkIntfImpl(BaseKey, ImplKey);

      { Normally LinkClassMethodImpls transferred MD.Body to the in-class
        TMethodDecl so MD.Body is nil here; if an earlier error skipped
        linking, walk MD.Body now so locals/calls are still collected. }
      if MD.Body <> nil then
      begin
        RoutineOwner := MD.OwnerTypeName + '.' + MD.Name;
        if not HasExisting then
          CollectParams(MD.Params, RoutineOwner, Sig, False, MD.Line, MD.Col);
        if HasExisting then
          CollectRoutineBody(MD.Body, BaseKey, RoutineOwner, Sig)
        else
          CollectRoutineBody(MD.Body, ImplKey, RoutineOwner, Sig);
      end;
    end
    else
    begin
      { Standalone procedure/function (or nested routine) }
      MethodKindAndStr(MD, False, Kind, KindStr);
      Sig := MethodParamSig(MD);
      BaseKey := FFacts.MakeDeclKey(FUnitName, AEnclosingOwner, KindStr, MD.Name, Sig);
      if AEnclosingOwner <> '' then
        RoutineOwner := AEnclosingOwner + '.' + MD.Name
      else
        RoutineOwner := MD.Name;

      if (not AIsIntf) and (AEnclosingOwner = '') and
         (FFacts.FindDeclIndexByKey(BaseKey) >= 0) then
      begin
        { Implementation body matching an interface forward declaration }
        ImplKey := FFacts.MakeDeclKey(FUnitName, '', KindStr + ':impl', MD.Name, Sig);
        ResetToolingDecl(Decl);
        Decl.DeclKey := ImplKey;
        Decl.UnitName := FUnitName;
        Decl.FileName := FFileName;
        Decl.OwnerName := '';
        Decl.Name := MD.Name;
        Decl.Signature := FormatMethodSignature(MD, False);
        Decl.TypeName := ResolveTypeName(MD.ResolvedReturnType, MD.ReturnTypeName);
        Decl.Kind := Kind;
        Decl.Visibility := mvPublic;
        Decl.IsInterfaceSection := False;
        Decl.IsExternal := MD.IsExternal;
        Decl.Line := MD.Line;
        Decl.Col := MD.Col;
        FFacts.AddDecl(Decl);
        FFacts.LinkIntfImpl(BaseKey, ImplKey);
        if MD.Body <> nil then
          CollectRoutineBody(MD.Body, ImplKey, RoutineOwner, Sig);
      end
      else
      begin
        ResetToolingDecl(Decl);
        Decl.DeclKey := BaseKey;
        Decl.UnitName := FUnitName;
        Decl.FileName := FFileName;
        Decl.OwnerName := AEnclosingOwner;
        Decl.Name := MD.Name;
        Decl.Signature := FormatMethodSignature(MD, False);
        Decl.TypeName := ResolveTypeName(MD.ResolvedReturnType, MD.ReturnTypeName);
        Decl.Kind := Kind;
        Decl.Visibility := mvPublic;
        Decl.IsInterfaceSection := AIsIntf;
        Decl.IsExternal := MD.IsExternal;
        Decl.Line := MD.Line;
        Decl.Col := MD.Col;
        FFacts.AddDecl(Decl);
        CollectParams(MD.Params, RoutineOwner, Sig, AIsIntf, MD.Line, MD.Col);
        if MD.Body <> nil then
          CollectRoutineBody(MD.Body, BaseKey, RoutineOwner, Sig);
      end;
    end;
  end;
end;

procedure TToolingFactCollector.CollectRoutineBody(ABody: TBlock;
  const ACallerKey, ALocalOwner, ALocalSig: string);
var
  SavedCaller, SavedOwner, SavedSig: string;
begin
  if ABody = nil then
    Exit;
  SavedCaller := FCurCallerKey;
  SavedOwner := FCurLocalOwner;
  SavedSig := FCurLocalSig;
  FCurCallerKey := ACallerKey;
  FCurLocalOwner := ALocalOwner;
  FCurLocalSig := ALocalSig;
  try
    CollectTypeDecls(ABody.TypeDecls, ALocalOwner, False);
    CollectConstDecls(ABody.ConstDecls, ALocalOwner, False, False);
    CollectVarDecls(ABody.Decls, ALocalOwner, ALocalSig, False, False);
    CollectProcDecls(ABody.ProcDecls, ALocalOwner, False);
    WalkStmtList(ABody.Stmts);
  finally
    FCurCallerKey := SavedCaller;
    FCurLocalOwner := SavedOwner;
    FCurLocalSig := SavedSig;
  end;
end;

procedure TToolingFactCollector.CollectBlockTop(ABlock: TBlock; AIsIntf: Boolean;
  const AModuleKey: string);
var
  SavedCaller, SavedOwner, SavedSig: string;
begin
  if ABlock = nil then
    Exit;
  CollectConstDecls(ABlock.ConstDecls, '', AIsIntf, False);
  CollectTypeDecls(ABlock.TypeDecls, '', AIsIntf);
  CollectVarDecls(ABlock.Decls, '', '', True, AIsIntf);
  CollectProcDecls(ABlock.ProcDecls, '', AIsIntf);
  if (ABlock.Stmts <> nil) and (ABlock.Stmts.Count > 0) then
  begin
    SavedCaller := FCurCallerKey;
    SavedOwner := FCurLocalOwner;
    SavedSig := FCurLocalSig;
    FCurCallerKey := AModuleKey;
    FCurLocalOwner := '';
    FCurLocalSig := '';
    try
      WalkStmtList(ABlock.Stmts);
    finally
      FCurCallerKey := SavedCaller;
      FCurLocalOwner := SavedOwner;
      FCurLocalSig := SavedSig;
    end;
  end;
end;

procedure TToolingFactCollector.WalkStmtList(AStmts: TObjectList);
var
  I: Int;
begin
  if AStmts = nil then
    Exit;
  for I := 0 to AStmts.Count - 1 do
    WalkStmt(TASTStmt(AStmts.Items[I]));
end;

procedure TToolingFactCollector.WalkStmt(AStmt: TASTStmt);
var
  I, J: Int;
  Assign: TAssignment;
  FA: TFieldAssignment;
  SA: TStaticSubscriptAssign;
  PW: TPointerWriteStmt;
  VDS: TVarDeclStmt;
  PC: TProcCall;
  MC: TMethodCallStmt;
  ICS: TInheritedCallStmt;
  IfS: TIfStmt;
  WhS: TWhileStmt;
  RpS: TRepeatStmt;
  ForS: TForStmt;
  ForInS: TForInStmt;
  TF: TTryFinallyStmt;
  TE: TTryExceptStmt;
  H: TExceptHandlerClause;
  CS: TCaseStmt;
  Br: TCaseBranch;
  Ref: TToolingRef;
  Edge: TToolingCallEdge;
  MD: TMethodDecl;
  FI: TFieldInfo;
  PI: TPropertyInfo;
  IntfDesc: TInterfaceTypeDesc;
  TargetUnit, CalleeKey: string;
  IsVirt: Boolean;
begin
  if AStmt = nil then
    Exit;

  if AStmt is TCompoundStmt then
    WalkStmtList(TCompoundStmt(AStmt).Stmts)
  else if AStmt is TAssignment then
  begin
    Assign := TAssignment(AStmt);
    if (not Assign.IsSynthetic) and (Assign.Name <> '') then
    begin
      ResetToolingRef(Ref);
      Ref.UnitName := FUnitName;
      Ref.FileName := FFileName;
      Ref.Name := Assign.Name;
      Ref.Kind := trkWrite;
      Ref.Line := Assign.Line;
      Ref.Col := Assign.Col;
      Ref.ExprTypeName := ResolveTypeName(Assign.ResolvedLhsType, '');
      if Assign.ImplicitSelfField is TFieldInfo then
      begin
        FI := TFieldInfo(Assign.ImplicitSelfField);
        TargetUnit := FI.DeclaringUnit;
        if TargetUnit = '' then TargetUnit := FUnitName;
        Ref.TargetUnit := TargetUnit;
        Ref.TargetQualified := FI.DeclaringType + '.' + FI.Name;
        Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, FI.DeclaringType, 'field', FI.Name, '');
      end
      else if Assign.IsThreadVar then
      begin
        TargetUnit := Assign.ResolvedOwnerUnit;
        if TargetUnit = '' then TargetUnit := FUnitName;
        Ref.TargetUnit := TargetUnit;
        Ref.TargetQualified := Assign.Name;
        Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, '', 'threadvar', Assign.Name, '');
      end
      else if Assign.IsGlobal then
      begin
        TargetUnit := Assign.ResolvedOwnerUnit;
        if TargetUnit = '' then TargetUnit := FUnitName;
        Ref.TargetUnit := TargetUnit;
        Ref.TargetQualified := Assign.Name;
        Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, '', 'var', Assign.Name, '');
      end
      else
      begin
        Ref.TargetUnit := FUnitName;
        Ref.TargetQualified := Assign.Name;
        Ref.TargetDeclKey := ResolveLocalOrParamKey(Assign.Name);
      end;
      FFacts.AddOrMergeRef(Ref);
    end;
    if Assign.Expr <> nil then
      WalkExpr(Assign.Expr);
  end
  else if AStmt is TFieldAssignment then
  begin
    FA := TFieldAssignment(AStmt);
    if FA.ObjExpr <> nil then
      WalkExpr(FA.ObjExpr);
    if FA.PropIndexExpr <> nil then
      WalkExpr(FA.PropIndexExpr);
    if FA.FieldName <> '' then
    begin
      ResetToolingRef(Ref);
      Ref.UnitName := FUnitName;
      Ref.FileName := FFileName;
      Ref.Name := FA.FieldName;
      Ref.Kind := trkWrite;
      if FA.MemberLine > 0 then
      begin
        Ref.Line := FA.MemberLine;
        Ref.Col := FA.MemberCol;
      end
      else
      begin
        Ref.Line := FA.Line;
        Ref.Col := FA.Col;
      end;
      if FA.PropWriteInfo <> nil then
      begin
        PI := FA.PropWriteInfo;
        TargetUnit := PI.DeclaringUnit;
        if TargetUnit = '' then TargetUnit := FUnitName;
        Ref.TargetUnit := TargetUnit;
        Ref.TargetQualified := PI.DeclaringType + '.' + PI.Name;
        Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, PI.DeclaringType, 'property', PI.Name, '');
        Ref.ExprTypeName := ResolveTypeName(PI.TypeDesc, '');
      end
      else if FA.FieldInfo <> nil then
      begin
        FI := FA.FieldInfo;
        TargetUnit := FI.DeclaringUnit;
        if TargetUnit = '' then TargetUnit := FUnitName;
        Ref.TargetUnit := TargetUnit;
        Ref.TargetQualified := FI.DeclaringType + '.' + FI.Name;
        Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, FI.DeclaringType, 'field', FI.Name, '');
        Ref.ExprTypeName := ResolveTypeName(FI.TypeDesc, '');
      end
      else if FA.RecordName <> '' then
        Ref.TargetQualified := FA.RecordName + '.' + FA.FieldName;
      FFacts.AddOrMergeRef(Ref);
    end;
    if FA.Expr <> nil then
      WalkExpr(FA.Expr);
  end
  else if AStmt is TStaticSubscriptAssign then
  begin
    SA := TStaticSubscriptAssign(AStmt);
    if (SA.BaseExpr = nil) and (SA.ArrayName <> '') then
    begin
      ResetToolingRef(Ref);
      Ref.UnitName := FUnitName;
      Ref.FileName := FFileName;
      Ref.Name := SA.ArrayName;
      Ref.Kind := trkWrite;
      Ref.Line := SA.Line;
      Ref.Col := SA.Col;
      Ref.ExprTypeName := ResolveTypeName(SA.ResolvedArrayType, '');
      if SA.IsGlobal then
        Ref.TargetDeclKey := FFacts.MakeDeclKey(FUnitName, '', 'var', SA.ArrayName, '')
      else
        Ref.TargetDeclKey := ResolveLocalOrParamKey(SA.ArrayName);
      FFacts.AddOrMergeRef(Ref);
    end;
    WalkExpr(SA.BaseExpr);
    WalkExpr(SA.IndexExpr);
    WalkExpr(SA.ValueExpr);
  end
  else if AStmt is TPointerWriteStmt then
  begin
    PW := TPointerWriteStmt(AStmt);
    WalkExpr(PW.PtrExpr);
    WalkExpr(PW.ValExpr);
  end
  else if AStmt is TVarDeclStmt then
  begin
    VDS := TVarDeclStmt(AStmt);
    WalkExpr(VDS.InitExpr);
  end
  else if AStmt is TExprCallStmt then
    WalkExpr(TExprCallStmt(AStmt).Call)
  else if AStmt is TProcCall then
  begin
    PC := TProcCall(AStmt);
    if PC.Args <> nil then
      for I := 0 to PC.Args.Count - 1 do
        WalkExpr(TASTExpr(PC.Args.Items[I]));
    if PC.ResolvedDecl is TMethodDecl then
    begin
      MD := TMethodDecl(PC.ResolvedDecl);
      CalleeKey := CalleeDeclKeyForMethod(MD);
      IsVirt := IsVirtualCall(MD, MD.IsStatic, MD.IsConstructor, False);
      ResetToolingCallEdge(Edge);
      Edge.CallerDeclKey := FCurCallerKey;
      Edge.CalleeDeclKey := CalleeKey;
      Edge.UnitName := FUnitName;
      Edge.Line := PC.Line;
      Edge.Col := PC.Col;
      Edge.IsVirtual := IsVirt;
      FFacts.AddCallEdge(Edge);

      ResetToolingRef(Ref);
      Ref.UnitName := FUnitName;
      Ref.FileName := FFileName;
      Ref.Name := PC.Name;
      Ref.Kind := trkCall;
      Ref.Line := PC.Line;
      Ref.Col := PC.Col;
      Ref.TargetDeclKey := CalleeKey;
      Ref.ChosenOverloadKey := CalleeKey;
      Ref.TargetUnit := MD.OwningUnit;
      if Ref.TargetUnit = '' then Ref.TargetUnit := FUnitName;
      if MD.OwnerTypeName <> '' then
        Ref.TargetQualified := MD.OwnerTypeName + '.' + MD.Name
      else
        Ref.TargetQualified := MD.Name;
      Ref.ExprTypeName := ResolveTypeName(MD.ResolvedReturnType, MD.ReturnTypeName);
      Ref.IsVirtualCall := IsVirt;
      FFacts.AddOrMergeRef(Ref);
    end
    else if PC.LoweredCall <> nil then
      WalkStmt(PC.LoweredCall);
  end
  else if AStmt is TMethodCallStmt then
  begin
    MC := TMethodCallStmt(AStmt);
    WalkExpr(MC.ObjExpr);
    if MC.Args <> nil then
      for I := 0 to MC.Args.Count - 1 do
        WalkExpr(TASTExpr(MC.Args.Items[I]));
    if MC.ResolvedMethod is TMethodDecl then
    begin
      MD := TMethodDecl(MC.ResolvedMethod);
      CalleeKey := CalleeDeclKeyForMethod(MD);
      IsVirt := IsVirtualCall(MD, MC.IsStaticCall, MC.IsConstructorCall,
        (MC.ResolvedClassType <> nil) and (MC.ResolvedClassType.Kind = tyInterface));
      ResetToolingCallEdge(Edge);
      Edge.CallerDeclKey := FCurCallerKey;
      Edge.CalleeDeclKey := CalleeKey;
      Edge.UnitName := FUnitName;
      Edge.Line := MC.Line;
      Edge.Col := MC.Col;
      Edge.IsVirtual := IsVirt;
      FFacts.AddCallEdge(Edge);

      ResetToolingRef(Ref);
      Ref.UnitName := FUnitName;
      Ref.FileName := FFileName;
      Ref.Name := MC.Name;
      Ref.Kind := trkCall;
      if MC.MemberLine > 0 then
      begin
        Ref.Line := MC.MemberLine;
        Ref.Col := MC.MemberCol;
      end
      else
      begin
        Ref.Line := MC.Line;
        Ref.Col := MC.Col;
      end;
      Ref.TargetDeclKey := CalleeKey;
      Ref.ChosenOverloadKey := CalleeKey;
      Ref.TargetUnit := MD.OwningUnit;
      if Ref.TargetUnit = '' then Ref.TargetUnit := ResolveTypeUnit(MD.OwnerTypeName);
      Ref.TargetQualified := MD.OwnerTypeName + '.' + MD.Name;
      Ref.ExprTypeName := ResolveTypeName(MC.ResolvedReturnTypeDesc, MD.ReturnTypeName);
      Ref.IsVirtualCall := IsVirt;
      FFacts.AddOrMergeRef(Ref);
    end
    else if (MC.ResolvedClassType <> nil) and (MC.ResolvedClassType.Kind = tyInterface) then
    begin
      IntfDesc := TInterfaceTypeDesc(MC.ResolvedClassType);
      TargetUnit := IntfDesc.OwningUnit;
      if TargetUnit = '' then TargetUnit := FUnitName;
      CalleeKey := FFacts.MakeDeclKey(TargetUnit, IntfDesc.Name, 'method', MC.Name, '');
      ResetToolingCallEdge(Edge);
      Edge.CallerDeclKey := FCurCallerKey;
      Edge.CalleeDeclKey := CalleeKey;
      Edge.UnitName := FUnitName;
      Edge.Line := MC.Line;
      Edge.Col := MC.Col;
      Edge.IsVirtual := True;
      FFacts.AddCallEdge(Edge);

      ResetToolingRef(Ref);
      Ref.UnitName := FUnitName;
      Ref.FileName := FFileName;
      Ref.Name := MC.Name;
      Ref.Kind := trkCall;
      if MC.MemberLine > 0 then
      begin
        Ref.Line := MC.MemberLine;
        Ref.Col := MC.MemberCol;
      end
      else
      begin
        Ref.Line := MC.Line;
        Ref.Col := MC.Col;
      end;
      Ref.TargetDeclKey := CalleeKey;
      Ref.ChosenOverloadKey := CalleeKey;
      Ref.TargetUnit := TargetUnit;
      Ref.TargetQualified := IntfDesc.Name + '.' + MC.Name;
      Ref.ExprTypeName := ResolveTypeName(MC.ResolvedReturnTypeDesc, '');
      Ref.IsVirtualCall := True;
      FFacts.AddOrMergeRef(Ref);
    end
    else if MC.LoweredCall <> nil then
      WalkStmt(MC.LoweredCall);
  end
  else if AStmt is TInheritedCallStmt then
  begin
    ICS := TInheritedCallStmt(AStmt);
    if ICS.Args <> nil then
      for I := 0 to ICS.Args.Count - 1 do
        WalkExpr(TASTExpr(ICS.Args.Items[I]));
    if ICS.ResolvedMethod is TMethodDecl then
    begin
      MD := TMethodDecl(ICS.ResolvedMethod);
      CalleeKey := CalleeDeclKeyForMethod(MD);
      ResetToolingCallEdge(Edge);
      Edge.CallerDeclKey := FCurCallerKey;
      Edge.CalleeDeclKey := CalleeKey;
      Edge.UnitName := FUnitName;
      Edge.Line := ICS.Line;
      Edge.Col := ICS.Col;
      Edge.IsVirtual := False;
      FFacts.AddCallEdge(Edge);

      ResetToolingRef(Ref);
      Ref.UnitName := FUnitName;
      Ref.FileName := FFileName;
      Ref.Name := ICS.Name;
      Ref.Kind := trkCall;
      Ref.Line := ICS.Line;
      Ref.Col := ICS.Col;
      Ref.TargetDeclKey := CalleeKey;
      Ref.ChosenOverloadKey := CalleeKey;
      Ref.TargetQualified := MD.OwnerTypeName + '.' + MD.Name;
      Ref.ExprTypeName := ResolveTypeName(MD.ResolvedReturnType, MD.ReturnTypeName);
      Ref.IsVirtualCall := False;
      FFacts.AddOrMergeRef(Ref);
    end;
  end
  else if AStmt is TIfStmt then
  begin
    IfS := TIfStmt(AStmt);
    WalkExpr(IfS.Condition);
    WalkStmt(IfS.ThenStmt);
    WalkStmt(IfS.ElseStmt);
  end
  else if AStmt is TWhileStmt then
  begin
    WhS := TWhileStmt(AStmt);
    WalkExpr(WhS.Condition);
    WalkStmt(WhS.Body);
  end
  else if AStmt is TRepeatStmt then
  begin
    RpS := TRepeatStmt(AStmt);
    WalkStmt(RpS.Body);
    WalkExpr(RpS.Condition);
  end
  else if AStmt is TForStmt then
  begin
    ForS := TForStmt(AStmt);
    if ForS.VarName <> '' then
    begin
      ResetToolingRef(Ref);
      Ref.UnitName := FUnitName;
      Ref.FileName := FFileName;
      Ref.Name := ForS.VarName;
      Ref.Kind := trkWrite;
      Ref.Line := ForS.Line;
      Ref.Col := ForS.Col;
      Ref.ExprTypeName := ResolveTypeName(ForS.VarType, '');
      if ForS.IsGlobal then
        Ref.TargetDeclKey := FFacts.MakeDeclKey(FUnitName, '', 'var', ForS.VarName, '')
      else
        Ref.TargetDeclKey := ResolveLocalOrParamKey(ForS.VarName);
      FFacts.AddOrMergeRef(Ref);
    end;
    WalkExpr(ForS.StartExpr);
    WalkExpr(ForS.EndExpr);
    WalkStmt(ForS.Body);
  end
  else if AStmt is TForInStmt then
  begin
    ForInS := TForInStmt(AStmt);
    WalkExpr(ForInS.CollExpr);
    WalkStmt(ForInS.WalkBody());
  end
  else if AStmt is TTryFinallyStmt then
  begin
    TF := TTryFinallyStmt(AStmt);
    WalkStmt(TF.TryBody);
    WalkStmt(TF.FinallyBody);
  end
  else if AStmt is TTryExceptStmt then
  begin
    TE := TTryExceptStmt(AStmt);
    WalkStmt(TE.TryBody);
    if TE.Handlers <> nil then
      for I := 0 to TE.Handlers.Count - 1 do
      begin
        H := TExceptHandlerClause(TE.Handlers.Items[I]);
        WalkStmt(H.Body);
      end;
    WalkStmt(TE.ElseBody);
    WalkStmt(TE.ExceptBody);
  end
  else if AStmt is TRaiseStmt then
    WalkExpr(TRaiseStmt(AStmt).Expr)
  else if AStmt is TExitStmt then
  begin
    if TExitStmt(AStmt).Value <> nil then
      WalkExpr(TExitStmt(AStmt).Value)
    else
      WalkStmt(TExitStmt(AStmt).ResultAssign);
  end
  else if AStmt is TCaseStmt then
  begin
    CS := TCaseStmt(AStmt);
    WalkExpr(CS.Selector);
    if CS.Branches <> nil then
      for I := 0 to CS.Branches.Count - 1 do
      begin
        Br := TCaseBranch(CS.Branches.Items[I]);
        if Br.Values <> nil then
          for J := 0 to Br.Values.Count - 1 do
            WalkExpr(TASTExpr(Br.Values.Items[J]));
        WalkStmt(Br.Stmt);
      end;
    WalkStmt(CS.ElseStmt);
  end;
end;

procedure TToolingFactCollector.WalkExpr(AExpr: TASTExpr);
var
  I: Int;
  IE: TIdentExpr;
  FA: TFieldAccessExpr;
  FC: TFuncCallExpr;
  MC: TMethodCallExpr;
  ICE: TInheritedCallExpr;
  IFC: TIndirectFuncCallExpr;
  BE: TBinaryExpr;
  NE: TNegExpr;
  ALE: TArrayLiteralExpr;
  SRE: TSetRangeExpr;
  IsE: TIsExpr;
  AsE: TAsExpr;
  SupE: TSupportsExpr;
  Anon: TAnonMethodExpr;
  Ref: TToolingRef;
  Edge: TToolingCallEdge;
  MD: TMethodDecl;
  FI: TFieldInfo;
  IntfDesc: TInterfaceTypeDesc;
  TargetUnit, CalleeKey: string;
  IsVirt: Boolean;
begin
  if AExpr = nil then
    Exit;

  if AExpr is TIdentExpr then
  begin
    IE := TIdentExpr(AExpr);
    if (IE.Name = '') or IsSyntheticName(IE.Name) then
      Exit;
    ResetToolingRef(Ref);
    Ref.UnitName := FUnitName;
    Ref.FileName := FFileName;
    Ref.Name := IE.Name;
    Ref.Line := IE.Line;
    Ref.Col := IE.Col;
    Ref.ExprTypeName := ResolveTypeName(IE.ResolvedType, '');
    if IE.IsImplicitSelfMethod and (IE.ImplicitMethodDecl is TMethodDecl) then
    begin
      MD := TMethodDecl(IE.ImplicitMethodDecl);
      CalleeKey := CalleeDeclKeyForMethod(MD);
      IsVirt := IsVirtualCall(MD, MD.IsStatic, MD.IsConstructor, False);
      Ref.Kind := trkCall;
      Ref.TargetDeclKey := CalleeKey;
      Ref.ChosenOverloadKey := CalleeKey;
      Ref.TargetUnit := MD.OwningUnit;
      if Ref.TargetUnit = '' then Ref.TargetUnit := ResolveTypeUnit(MD.OwnerTypeName);
      Ref.TargetQualified := MD.OwnerTypeName + '.' + MD.Name;
      Ref.IsVirtualCall := IsVirt;

      ResetToolingCallEdge(Edge);
      Edge.CallerDeclKey := FCurCallerKey;
      Edge.CalleeDeclKey := CalleeKey;
      Edge.UnitName := FUnitName;
      Edge.Line := IE.Line;
      Edge.Col := IE.Col;
      Edge.IsVirtual := IsVirt;
      FFacts.AddCallEdge(Edge);
    end
    else if IE.IsImplicitSelf and (IE.ImplicitFieldInfo is TFieldInfo) then
    begin
      FI := TFieldInfo(IE.ImplicitFieldInfo);
      TargetUnit := FI.DeclaringUnit;
      if TargetUnit = '' then TargetUnit := FUnitName;
      Ref.Kind := trkMemberAccess;
      Ref.TargetUnit := TargetUnit;
      Ref.TargetQualified := FI.DeclaringType + '.' + FI.Name;
      Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, FI.DeclaringType, 'field', FI.Name, '');
    end
    else if IE.IsMetaclassRef then
    begin
      TargetUnit := ResolveTypeUnit(IE.Name);
      Ref.Kind := trkTypeRef;
      Ref.TargetUnit := TargetUnit;
      Ref.TargetQualified := IE.Name;
      Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, '', 'type', IE.Name, '');
    end
    else if IE.IsConstant then
    begin
      TargetUnit := IE.QualifierUnit;
      if TargetUnit = '' then TargetUnit := FUnitName;
      Ref.Kind := trkRead;
      Ref.TargetUnit := TargetUnit;
      Ref.TargetQualified := IE.Name;
      Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, '', 'const', IE.Name, '');
    end
    else if IE.IsThreadVar then
    begin
      TargetUnit := IE.ResolvedOwnerUnit;
      if TargetUnit = '' then TargetUnit := FUnitName;
      Ref.Kind := trkRead;
      Ref.TargetUnit := TargetUnit;
      Ref.TargetQualified := IE.Name;
      Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, '', 'threadvar', IE.Name, '');
    end
    else if IE.IsGlobal then
    begin
      TargetUnit := IE.ResolvedOwnerUnit;
      if TargetUnit = '' then TargetUnit := FUnitName;
      Ref.Kind := trkRead;
      Ref.TargetUnit := TargetUnit;
      Ref.TargetQualified := IE.Name;
      Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, '', 'var', IE.Name, '');
    end
    else
    begin
      Ref.Kind := trkRead;
      Ref.TargetUnit := FUnitName;
      Ref.TargetQualified := IE.Name;
      Ref.TargetDeclKey := ResolveLocalOrParamKey(IE.Name);
    end;
    FFacts.AddOrMergeRef(Ref);
  end
  else if AExpr is TFieldAccessExpr then
  begin
    FA := TFieldAccessExpr(AExpr);
    WalkExpr(FA.Base);
    WalkExpr(FA.PropIndexExpr);
    if FA.FieldName <> '' then
    begin
      ResetToolingRef(Ref);
      Ref.UnitName := FUnitName;
      Ref.FileName := FFileName;
      Ref.Name := FA.FieldName;
      if FA.MemberLine > 0 then
      begin
        Ref.Line := FA.MemberLine;
        Ref.Col := FA.MemberCol;
      end
      else
      begin
        Ref.Line := FA.Line;
        Ref.Col := FA.Col;
      end;
      Ref.ExprTypeName := ResolveTypeName(FA.ResolvedType, '');
      if FA.IsMethodCall and (FA.ResolvedMethod is TMethodDecl) then
      begin
        MD := TMethodDecl(FA.ResolvedMethod);
        CalleeKey := CalleeDeclKeyForMethod(MD);
        IsVirt := IsVirtualCall(MD, MD.IsStatic, FA.IsConstructorCall, FA.IsInterfaceCall);
        Ref.Kind := trkCall;
        Ref.TargetDeclKey := CalleeKey;
        Ref.ChosenOverloadKey := CalleeKey;
        Ref.TargetUnit := MD.OwningUnit;
        if Ref.TargetUnit = '' then Ref.TargetUnit := ResolveTypeUnit(MD.OwnerTypeName);
        Ref.TargetQualified := MD.OwnerTypeName + '.' + MD.Name;
        Ref.IsVirtualCall := IsVirt;

        ResetToolingCallEdge(Edge);
        Edge.CallerDeclKey := FCurCallerKey;
        Edge.CalleeDeclKey := CalleeKey;
        Edge.UnitName := FUnitName;
        Edge.Line := Ref.Line;
        Edge.Col := Ref.Col;
        Edge.IsVirtual := IsVirt;
        FFacts.AddCallEdge(Edge);
      end
      else if FA.PropRead <> nil then
      begin
        TargetUnit := FA.PropRead.DeclaringUnit;
        if TargetUnit = '' then TargetUnit := FUnitName;
        Ref.Kind := trkMemberAccess;
        Ref.TargetUnit := TargetUnit;
        Ref.TargetQualified := FA.PropRead.DeclaringType + '.' + FA.PropRead.Name;
        Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, FA.PropRead.DeclaringType,
          'property', FA.PropRead.Name, '');
      end
      else if FA.FieldInfo <> nil then
      begin
        FI := FA.FieldInfo;
        TargetUnit := FI.DeclaringUnit;
        if TargetUnit = '' then TargetUnit := FUnitName;
        Ref.Kind := trkMemberAccess;
        Ref.TargetUnit := TargetUnit;
        Ref.TargetQualified := FI.DeclaringType + '.' + FI.Name;
        Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, FI.DeclaringType, 'field', FI.Name, '');
      end
      else if FA.IsConstant then
      begin
        TargetUnit := FA.QualifierUnit;
        if TargetUnit = '' then TargetUnit := ResolveTypeUnit(FA.RecordName);
        Ref.Kind := trkMemberAccess;
        Ref.TargetUnit := TargetUnit;
        Ref.TargetQualified := FA.RecordName + '.' + FA.FieldName;
        Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, FA.RecordName, 'const', FA.FieldName, '');
      end
      else
      begin
        Ref.Kind := trkMemberAccess;
        if FA.RecordName <> '' then
          Ref.TargetQualified := FA.RecordName + '.' + FA.FieldName
        else
          Ref.TargetQualified := FA.FieldName;
      end;
      FFacts.AddOrMergeRef(Ref);
    end;
  end
  else if AExpr is TFuncCallExpr then
  begin
    FC := TFuncCallExpr(AExpr);
    if FC.Args <> nil then
      for I := 0 to FC.Args.Count - 1 do
        WalkExpr(TASTExpr(FC.Args.Items[I]));
    if FC.ResolvedDecl is TMethodDecl then
    begin
      MD := TMethodDecl(FC.ResolvedDecl);
      CalleeKey := CalleeDeclKeyForMethod(MD);
      IsVirt := IsVirtualCall(MD, MD.IsStatic, MD.IsConstructor, False);
      ResetToolingCallEdge(Edge);
      Edge.CallerDeclKey := FCurCallerKey;
      Edge.CalleeDeclKey := CalleeKey;
      Edge.UnitName := FUnitName;
      Edge.Line := FC.Line;
      Edge.Col := FC.Col;
      Edge.IsVirtual := IsVirt;
      FFacts.AddCallEdge(Edge);

      ResetToolingRef(Ref);
      Ref.UnitName := FUnitName;
      Ref.FileName := FFileName;
      Ref.Name := FC.Name;
      Ref.Kind := trkCall;
      Ref.Line := FC.Line;
      Ref.Col := FC.Col;
      Ref.TargetDeclKey := CalleeKey;
      Ref.ChosenOverloadKey := CalleeKey;
      Ref.TargetUnit := MD.OwningUnit;
      if Ref.TargetUnit = '' then Ref.TargetUnit := FUnitName;
      if MD.OwnerTypeName <> '' then
        Ref.TargetQualified := MD.OwnerTypeName + '.' + MD.Name
      else
        Ref.TargetQualified := MD.Name;
      Ref.ExprTypeName := ResolveTypeName(FC.ResolvedType, MD.ReturnTypeName);
      Ref.IsVirtualCall := IsVirt;
      FFacts.AddOrMergeRef(Ref);
    end
    else if FC.IsTypeCast then
    begin
      TargetUnit := ResolveTypeUnit(FC.Name);
      ResetToolingRef(Ref);
      Ref.UnitName := FUnitName;
      Ref.FileName := FFileName;
      Ref.Name := FC.Name;
      Ref.Kind := trkTypeRef;
      Ref.Line := FC.Line;
      Ref.Col := FC.Col;
      Ref.TargetUnit := TargetUnit;
      Ref.TargetQualified := FC.Name;
      Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, '', 'type', FC.Name, '');
      Ref.ExprTypeName := ResolveTypeName(FC.ResolvedType, FC.Name);
      FFacts.AddOrMergeRef(Ref);
    end
    else if FC.LoweredCall <> nil then
      WalkExpr(FC.LoweredCall);
  end
  else if AExpr is TMethodCallExpr then
  begin
    MC := TMethodCallExpr(AExpr);
    WalkExpr(MC.ObjExpr);
    if MC.Args <> nil then
      for I := 0 to MC.Args.Count - 1 do
        WalkExpr(TASTExpr(MC.Args.Items[I]));
    if MC.ResolvedMethod is TMethodDecl then
    begin
      MD := TMethodDecl(MC.ResolvedMethod);
      CalleeKey := CalleeDeclKeyForMethod(MD);
      IsVirt := IsVirtualCall(MD, MC.IsStaticCall, MC.IsConstructorCall,
        (MC.ResolvedClassType <> nil) and (MC.ResolvedClassType.Kind = tyInterface));
      ResetToolingCallEdge(Edge);
      Edge.CallerDeclKey := FCurCallerKey;
      Edge.CalleeDeclKey := CalleeKey;
      Edge.UnitName := FUnitName;
      Edge.Line := MC.Line;
      Edge.Col := MC.Col;
      Edge.IsVirtual := IsVirt;
      FFacts.AddCallEdge(Edge);

      ResetToolingRef(Ref);
      Ref.UnitName := FUnitName;
      Ref.FileName := FFileName;
      Ref.Name := MC.Name;
      Ref.Kind := trkCall;
      if MC.MemberLine > 0 then
      begin
        Ref.Line := MC.MemberLine;
        Ref.Col := MC.MemberCol;
      end
      else
      begin
        Ref.Line := MC.Line;
        Ref.Col := MC.Col;
      end;
      Ref.TargetDeclKey := CalleeKey;
      Ref.ChosenOverloadKey := CalleeKey;
      Ref.TargetUnit := MD.OwningUnit;
      if Ref.TargetUnit = '' then Ref.TargetUnit := ResolveTypeUnit(MD.OwnerTypeName);
      Ref.TargetQualified := MD.OwnerTypeName + '.' + MD.Name;
      Ref.ExprTypeName := ResolveTypeName(MC.ResolvedType, MD.ReturnTypeName);
      Ref.IsVirtualCall := IsVirt;
      FFacts.AddOrMergeRef(Ref);
    end
    else if (MC.ResolvedClassType <> nil) and (MC.ResolvedClassType.Kind = tyInterface) then
    begin
      IntfDesc := TInterfaceTypeDesc(MC.ResolvedClassType);
      TargetUnit := IntfDesc.OwningUnit;
      if TargetUnit = '' then TargetUnit := FUnitName;
      CalleeKey := FFacts.MakeDeclKey(TargetUnit, IntfDesc.Name, 'method', MC.Name, '');
      ResetToolingCallEdge(Edge);
      Edge.CallerDeclKey := FCurCallerKey;
      Edge.CalleeDeclKey := CalleeKey;
      Edge.UnitName := FUnitName;
      Edge.Line := MC.Line;
      Edge.Col := MC.Col;
      Edge.IsVirtual := True;
      FFacts.AddCallEdge(Edge);

      ResetToolingRef(Ref);
      Ref.UnitName := FUnitName;
      Ref.FileName := FFileName;
      Ref.Name := MC.Name;
      Ref.Kind := trkCall;
      if MC.MemberLine > 0 then
      begin
        Ref.Line := MC.MemberLine;
        Ref.Col := MC.MemberCol;
      end
      else
      begin
        Ref.Line := MC.Line;
        Ref.Col := MC.Col;
      end;
      Ref.TargetDeclKey := CalleeKey;
      Ref.ChosenOverloadKey := CalleeKey;
      Ref.TargetUnit := TargetUnit;
      Ref.TargetQualified := IntfDesc.Name + '.' + MC.Name;
      Ref.ExprTypeName := ResolveTypeName(MC.ResolvedType, '');
      Ref.IsVirtualCall := True;
      FFacts.AddOrMergeRef(Ref);
    end
    else if MC.LoweredCall <> nil then
      WalkExpr(MC.LoweredCall);
  end
  else if AExpr is TInheritedCallExpr then
  begin
    ICE := TInheritedCallExpr(AExpr);
    if ICE.Args <> nil then
      for I := 0 to ICE.Args.Count - 1 do
        WalkExpr(TASTExpr(ICE.Args.Items[I]));
    if ICE.ResolvedMethod is TMethodDecl then
    begin
      MD := TMethodDecl(ICE.ResolvedMethod);
      CalleeKey := CalleeDeclKeyForMethod(MD);
      ResetToolingCallEdge(Edge);
      Edge.CallerDeclKey := FCurCallerKey;
      Edge.CalleeDeclKey := CalleeKey;
      Edge.UnitName := FUnitName;
      Edge.Line := ICE.Line;
      Edge.Col := ICE.Col;
      Edge.IsVirtual := False;
      FFacts.AddCallEdge(Edge);

      ResetToolingRef(Ref);
      Ref.UnitName := FUnitName;
      Ref.FileName := FFileName;
      Ref.Name := ICE.Name;
      Ref.Kind := trkCall;
      Ref.Line := ICE.Line;
      Ref.Col := ICE.Col;
      Ref.TargetDeclKey := CalleeKey;
      Ref.ChosenOverloadKey := CalleeKey;
      Ref.TargetQualified := MD.OwnerTypeName + '.' + MD.Name;
      Ref.ExprTypeName := ResolveTypeName(ICE.ResolvedType, MD.ReturnTypeName);
      Ref.IsVirtualCall := False;
      FFacts.AddOrMergeRef(Ref);
    end;
  end
  else if AExpr is TIndirectFuncCallExpr then
  begin
    IFC := TIndirectFuncCallExpr(AExpr);
    WalkExpr(IFC.CalleeExpr);
    if IFC.Args <> nil then
      for I := 0 to IFC.Args.Count - 1 do
        WalkExpr(TASTExpr(IFC.Args.Items[I]));
  end
  else if AExpr is TBinaryExpr then
  begin
    BE := TBinaryExpr(AExpr);
    if BE.LoweredCall <> nil then
      WalkExpr(BE.LoweredCall)
    else
    begin
      WalkExpr(BE.Left);
      WalkExpr(BE.Right);
    end;
  end
  else if AExpr is TNotExpr then
    WalkExpr(TNotExpr(AExpr).Expr)
  else if AExpr is TNegExpr then
  begin
    NE := TNegExpr(AExpr);
    if NE.LoweredCall <> nil then
      WalkExpr(NE.LoweredCall)
    else
      WalkExpr(NE.Expr);
  end
  else if AExpr is TStringSubscriptExpr then
  begin
    WalkExpr(TStringSubscriptExpr(AExpr).StrExpr);
    WalkExpr(TStringSubscriptExpr(AExpr).IndexExpr);
  end
  else if AExpr is TArrayLiteralExpr then
  begin
    ALE := TArrayLiteralExpr(AExpr);
    if ALE.Elements <> nil then
      for I := 0 to ALE.Elements.Count - 1 do
        WalkExpr(TASTExpr(ALE.Elements.Items[I]));
  end
  else if AExpr is TSetRangeExpr then
  begin
    SRE := TSetRangeExpr(AExpr);
    WalkExpr(SRE.LowExpr);
    WalkExpr(SRE.HighExpr);
  end
  else if AExpr is TDerefExpr then
    WalkExpr(TDerefExpr(AExpr).Expr)
  else if AExpr is TAddrOfExpr then
    WalkExpr(TAddrOfExpr(AExpr).Expr)
  else if AExpr is TIsExpr then
  begin
    IsE := TIsExpr(AExpr);
    WalkExpr(IsE.Obj);
    TargetUnit := ResolveTypeUnit(IsE.TypeName);
    ResetToolingRef(Ref);
    Ref.UnitName := FUnitName;
    Ref.FileName := FFileName;
    Ref.Name := IsE.TypeName;
    Ref.Kind := trkTypeRef;
    Ref.Line := IsE.Line;
    Ref.Col := IsE.Col;
    Ref.TargetUnit := TargetUnit;
    Ref.TargetQualified := IsE.TypeName;
    Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, '', 'type', IsE.TypeName, '');
    Ref.ExprTypeName := ResolveTypeName(IsE.ResolvedTargetType, IsE.TypeName);
    FFacts.AddOrMergeRef(Ref);
  end
  else if AExpr is TAsExpr then
  begin
    AsE := TAsExpr(AExpr);
    WalkExpr(AsE.Obj);
    TargetUnit := ResolveTypeUnit(AsE.TypeName);
    ResetToolingRef(Ref);
    Ref.UnitName := FUnitName;
    Ref.FileName := FFileName;
    Ref.Name := AsE.TypeName;
    Ref.Kind := trkTypeRef;
    Ref.Line := AsE.Line;
    Ref.Col := AsE.Col;
    Ref.TargetUnit := TargetUnit;
    Ref.TargetQualified := AsE.TypeName;
    Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, '', 'type', AsE.TypeName, '');
    Ref.ExprTypeName := ResolveTypeName(AsE.ResolvedType, AsE.TypeName);
    FFacts.AddOrMergeRef(Ref);
  end
  else if AExpr is TSupportsExpr then
  begin
    SupE := TSupportsExpr(AExpr);
    WalkExpr(SupE.Obj);
    TargetUnit := ResolveTypeUnit(SupE.IntfTypeName);
    ResetToolingRef(Ref);
    Ref.UnitName := FUnitName;
    Ref.FileName := FFileName;
    Ref.Name := SupE.IntfTypeName;
    Ref.Kind := trkTypeRef;
    Ref.Line := SupE.Line;
    Ref.Col := SupE.Col;
    Ref.TargetUnit := TargetUnit;
    Ref.TargetQualified := SupE.IntfTypeName;
    Ref.TargetDeclKey := FFacts.MakeDeclKey(TargetUnit, '', 'type', SupE.IntfTypeName, '');
    Ref.ExprTypeName := ResolveTypeName(SupE.ResolvedIntfType, SupE.IntfTypeName);
    FFacts.AddOrMergeRef(Ref);
  end
  else if AExpr is TAnonMethodExpr then
  begin
    Anon := TAnonMethodExpr(AExpr);
    if (Anon.Decl <> nil) and (Anon.Decl.Body <> nil) then
      WalkStmtList(Anon.Decl.Body.Stmts);
    WalkExpr(Anon.ArrowExpr);
  end;
end;

procedure TToolingFactCollector.CollectUnit(AUnit: TUnit);
var
  Decl: TToolingDecl;
  UnitKey: string;
begin
  if AUnit = nil then
    Exit;
  UnitKey := FFacts.MakeDeclKey(FUnitName, '', 'unit', FUnitName, '');
  ResetToolingDecl(Decl);
  Decl.DeclKey := UnitKey;
  Decl.UnitName := FUnitName;
  Decl.FileName := FFileName;
  Decl.Name := FUnitName;
  Decl.Kind := tdkUnit;
  Decl.IsInterfaceSection := True;
  Decl.Line := AUnit.Line;
  Decl.Col := AUnit.Col;
  FFacts.AddDecl(Decl);

  CollectBlockTop(AUnit.IntfBlock, True, UnitKey);
  CollectBlockTop(AUnit.ImplBlock, False, UnitKey);

  FCurCallerKey := UnitKey;
  FCurLocalOwner := '';
  FCurLocalSig := '';
  WalkStmtList(AUnit.InitStmts);
  WalkStmtList(AUnit.FinalStmts);
end;

procedure TToolingFactCollector.CollectProgram(AProg: TProgram);
var
  Decl: TToolingDecl;
  ProgKey: string;
begin
  if AProg = nil then
    Exit;
  ProgKey := FFacts.MakeDeclKey(FUnitName, '', 'program', FUnitName, '');
  ResetToolingDecl(Decl);
  Decl.DeclKey := ProgKey;
  Decl.UnitName := FUnitName;
  Decl.FileName := FFileName;
  Decl.Name := FUnitName;
  Decl.Kind := tdkProgram;
  Decl.IsInterfaceSection := False;
  Decl.Line := AProg.Line;
  Decl.Col := AProg.Col;
  FFacts.AddDecl(Decl);

  CollectBlockTop(AProg.Block, False, ProgKey);
end;

procedure CollectASTToolingFacts(AFacts: TToolingFacts; ATable: TSymbolTable;
  AUnit: TUnit; AProg: TProgram; const AUnitName, AFileName: string);
var
  Collector: TToolingFactCollector;
  UnitName, FileName: string;
begin
  if AFacts = nil then
    Exit;
  UnitName := AUnitName;
  FileName := AFileName;
  if AUnit <> nil then
  begin
    if AUnit.Name <> '' then
      UnitName := AUnit.Name;
    if (FileName = '') and (AUnit.SourceFile <> '') then
      FileName := AUnit.SourceFile;
  end
  else if AProg <> nil then
  begin
    if AProg.Name <> '' then
      UnitName := AProg.Name;
  end;

  Collector := TToolingFactCollector.Create(AFacts, ATable, UnitName, FileName);
  try
    if AUnit <> nil then
      Collector.CollectUnit(AUnit)
    else if AProg <> nil then
      Collector.CollectProgram(AProg);
  finally
    Collector.Free();
  end;
end;

end.
