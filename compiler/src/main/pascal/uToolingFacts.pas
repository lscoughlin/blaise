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
  SysUtils, Classes, Generics.Collections, uSymbolTable;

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
    procedure AddTypeRel(const ARel: TToolingTypeRel);
    procedure AddCallEdge(const AEdge: TToolingCallEdge);
    procedure AddScope(const AScope: TToolingScope);
    procedure LinkIntfImpl(const AIntfKey, AImplKey: string);
    function FindDeclByKey(const ADeclKey: string): PToolingDecl;
    procedure Clear;
  end;

implementation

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
  inherited Destroy();
end;

function TToolingFacts.MakeDeclKey(const AUnitName, AOwnerName, AKindStr, AName, ASig: string): string;
begin
  Result := LowerCase(AUnitName) + '|' + LowerCase(AOwnerName) + '|' + LowerCase(AKindStr) + '|' + LowerCase(AName);
  if ASig <> '' then
    Result := Result + '|' + ASig;
end;

procedure TToolingFacts.AddDiagnostic(const ADiag: TToolingDiagnostic);
begin
  Diagnostics.Add(ADiag);
end;

procedure TToolingFacts.AddDecl(const ADecl: TToolingDecl);
begin
  var Idx := Decls.Count;
  Decls.Add(ADecl);
  FDeclIndexMap[LowerCase(ADecl.DeclKey)] := Idx;
end;

procedure TToolingFacts.AddRef(const ARef: TToolingRef);
begin
  Refs.Add(ARef);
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

procedure TToolingFacts.LinkIntfImpl(const AIntfKey, AImplKey: string);
begin
  var PIntf := FindDeclByKey(AIntfKey);
  if PIntf <> nil then
    PIntf^.ImplDeclKey := AImplKey;
  var PImpl := FindDeclByKey(AImplKey);
  if PImpl <> nil then
    PImpl^.IntfDeclKey := AIntfKey;
end;

function TToolingFacts.FindDeclByKey(const ADeclKey: string): PToolingDecl;
begin
  Result := nil;
  var Idx: Int;
  if FDeclIndexMap.TryGetValue(LowerCase(ADeclKey), Idx) and (Idx >= 0) and (Idx < Decls.Count) then
  begin
    Result := @Decls.List^[Idx];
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
end;

end.
