{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit cp.test.lsplexer;

interface

uses
  blaise.testing,
  uLexer, uUnitLoader, uStrCompat, SysUtils, Classes, Contnrs;

type
  TMockSourceProvider = class(TObject, ISourceProvider)
  private
    FFiles: TStringList;
  public
    constructor Create;
    destructor Destroy; override;
    procedure AddFile(const APath, AContent: string);
    function SourceExists(const APath: string): Boolean;
    function ReadSource(const APath: string; out AContent: string): Boolean;
  end;

  TLspLexerTests = class(TTestCase)
  published
    procedure TestTokenByteSpans_AsciiAndUtf8;
    procedure TestToolingMode_TriviaCapture;
    procedure TestSourceProvider_Embed;
    procedure TestToolingMode_ErrorRecovery;
    procedure TestUnitLoader_SourceProviderOverlay;
  end;

implementation

constructor TMockSourceProvider.Create;
begin
  inherited Create();
  FFiles := TStringList.Create();
end;

destructor TMockSourceProvider.Destroy;
begin
  FFiles.Free();
  inherited Destroy();
end;

procedure TMockSourceProvider.AddFile(const APath, AContent: string);
begin
  FFiles.Values[APath] := AContent;
end;

function TMockSourceProvider.SourceExists(const APath: string): Boolean;
begin
  Result := FFiles.IndexOfName(APath) >= 0;
end;

function TMockSourceProvider.ReadSource(const APath: string; out AContent: string): Boolean;
var
  Idx: Int;
begin
  Idx := FFiles.IndexOfName(APath);
  if Idx >= 0 then
  begin
    AContent := FFiles.ValueFromIndex[Idx];
    Result := True;
  end
  else
  begin
    AContent := '';
    Result := False;
  end;
end;

procedure TLspLexerTests.TestTokenByteSpans_AsciiAndUtf8;
var
  Lexer: TLexer;
  Tok: TToken;
begin
  Lexer := TLexer.Create('''😀'' Foo', 'test.pas');
  Lexer.ToolingMode := True;
  try
    Tok := Lexer.Next();
    AssertEquals('String lit kind', Ord(tkStringLit), Ord(Tok.Kind));
    AssertEquals('ByteStart 0', 0, Tok.ByteStart);
    AssertEquals('ByteEnd', 6, Tok.ByteEnd);
    AssertEquals('RawText', '''😀''', Tok.RawText);

    Tok := Lexer.Next();
    AssertEquals('Ident kind', Ord(tkIdent), Ord(Tok.Kind));
    AssertEquals('Foo ByteStart', 7, Tok.ByteStart);
    AssertEquals('Foo ByteEnd', 10, Tok.ByteEnd);
    AssertEquals('Foo RawText', 'Foo', Tok.RawText);
  finally
    Lexer.Free();
  end;
end;

procedure TLspLexerTests.TestToolingMode_TriviaCapture;
var
  Lexer: TLexer;
begin
  Lexer := TLexer.Create('  {comment} {$DEFINE FOO} x', 'test.pas');
  Lexer.ToolingMode := True;
  try
    while Lexer.Next().Kind <> tkEOF do ;
    AssertTrue('Trivia captured', Lexer.Trivia.Count > 0);
  finally
    Lexer.Free();
  end;
end;

procedure TLspLexerTests.TestSourceProvider_Embed;
var
  Lexer: TLexer;
  Provider: TMockSourceProvider;
  Tok: TToken;
begin
  Provider := TMockSourceProvider.Create();
  Provider.AddFile('asset.bin', 'ABC');
  Lexer := TLexer.Create('const X = {$EMBED ''asset.bin''};', 'test.pas');
  Lexer.SourceProvider := Provider;
  Lexer.ToolingMode := True;
  try
    Tok := Lexer.Next(); { const }
    Tok := Lexer.Next(); { X }
    Tok := Lexer.Next(); { = }
    Tok := Lexer.Next(); { ( }
    AssertEquals('Embed int lit', '65', Lexer.Next().Value); { 'A' = 65 }
    AssertTrue('Embed origins recorded', Lexer.EmbedOrigins.Count > 0);
  finally
    Lexer.Free();
    Provider.Free();
  end;
end;

procedure TLspLexerTests.TestToolingMode_ErrorRecovery;
var
  Lexer: TLexer;
begin
  Lexer := TLexer.Create('const X = ''unterminated; y := 1;', 'test.pas');
  Lexer.ToolingMode := True;
  try
    while Lexer.Next().Kind <> tkEOF do ;
    AssertTrue('Diagnostics recorded for error', Lexer.Diagnostics.Count > 0);
  finally
    Lexer.Free();
  end;
end;

procedure TLspLexerTests.TestUnitLoader_SourceProviderOverlay;
var
  Loader: TUnitLoader;
  Provider: TMockSourceProvider;
  SearchPaths: TStringList;
  Units: TStringList;
  Loaded: TObjectList;
begin
  Provider := TMockSourceProvider.Create();
  Provider.AddFile('foo.pas', 'unit foo; interface implementation end.');
  SearchPaths := TStringList.Create();
  Loader := TUnitLoader.Create(SearchPaths, nil);
  Loader.SourceProvider := Provider;
  Units := TStringList.Create();
  Units.Add('foo');
  try
    Loaded := Loader.LoadAll(Units);
    try
      AssertEquals('Loaded 1 unit', 1, Loaded.Count);
    finally
      Loaded.Free();
    end;
  finally
    Loader.Free();
    Units.Free();
    SearchPaths.Free();
    Provider.Free();
  end;
end;

initialization
  RegisterTest(TLspLexerTests);

end.
