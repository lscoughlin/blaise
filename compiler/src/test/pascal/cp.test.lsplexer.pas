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
  uLexer, uUnitLoader, uAST, uStrCompat, SysUtils, Classes, Contnrs, Generics.Collections;

type
  TMockSourceProvider = class(TObject, ISourceProvider)
  private
    FFiles: TDictionary<string, string>;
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
  FFiles := TDictionary<string, string>.Create();
end;

destructor TMockSourceProvider.Destroy;
begin
  FFiles.Free();
  inherited Destroy();
end;

procedure TMockSourceProvider.AddFile(const APath, AContent: string);
begin
  FFiles[APath] := AContent;
end;

function TMockSourceProvider.SourceExists(const APath: string): Boolean;
begin
  Result := FFiles.ContainsKey(APath);
end;

function TMockSourceProvider.ReadSource(const APath: string; out AContent: string): Boolean;
begin
  Result := FFiles.TryGetValue(APath, AContent);
end;

procedure TLspLexerTests.TestTokenByteSpans_AsciiAndUtf8;
var
  Lexer: TLexer;
  Tok:   TToken;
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

    Tok := Lexer.Next();
    AssertEquals('EOF kind', Ord(tkEOF), Ord(Tok.Kind));
    AssertEquals('EOF ByteStart', 10, Tok.ByteStart);
    AssertEquals('EOF ByteEnd', 10, Tok.ByteEnd);
  finally
    Lexer.Free();
  end;

  { Verify tkAsmBlock spans the entire 'asm ... end' range }
  Lexer := TLexer.Create('  asm nop end;', 'asm_test.pas');
  Lexer.ToolingMode := True;
  try
    Tok := Lexer.Next();
    AssertEquals('Asm kind', Ord(tkAsmBlock), Ord(Tok.Kind));
    AssertEquals('Asm ByteStart', 2, Tok.ByteStart);
    AssertEquals('Asm ByteEnd', 13, Tok.ByteEnd);
    AssertEquals('Asm RawText', 'asm nop end', Tok.RawText);
    AssertEquals('Asm Value', ' nop ', Tok.Value);

    Tok := Lexer.Next();
    AssertEquals('Semi kind', Ord(tkSemicolon), Ord(Tok.Kind));
    AssertEquals('Semi ByteStart', 13, Tok.ByteStart);
    AssertEquals('Semi ByteEnd', 14, Tok.ByteEnd);
  finally
    Lexer.Free();
  end;
end;

procedure TLspLexerTests.TestToolingMode_TriviaCapture;
var
  Lexer:           TLexer;
  Tok:             TToken;
  I:               Int;
  Tr:              TLexTrivia;
  HasWhitespace:   Boolean;
  HasLineEnding:   Boolean;
  HasComment:      Boolean;
  HasDirective:    Boolean;
  HasInactive:     Boolean;
  HasEndifDir:     Boolean;
  InactiveText:    string;
  SawX:            Boolean;
  SawDead:         Boolean;
begin
  HasWhitespace := False;
  HasLineEnding := False;
  HasComment    := False;
  HasDirective  := False;
  HasInactive   := False;
  HasEndifDir   := False;
  InactiveText  := '';
  SawX          := False;
  SawDead       := False;

  Lexer := TLexer.Create(
    '  {comment} {$DEFINE FOO}' + #10 +
    '{$IFDEF UNDEFINED_SYM} var dead: Int; {$ENDIF} x',
    'test.pas');
  Lexer.ToolingMode := True;
  try
    while True do
    begin
      Tok := Lexer.Next();
      if Tok.Kind = tkEOF then Break;
      if Tok.Value = 'x' then SawX := True;
      if Tok.Value = 'dead' then SawDead := True;
    end;

    AssertTrue('Active token x emitted', SawX);
    AssertFalse('Inactive token dead skipped', SawDead);
    AssertTrue('Trivia captured', Lexer.Trivia.Count > 0);

    for I := 0 to Lexer.Trivia.Count - 1 do
    begin
      Tr := Lexer.Trivia.Get(I);
      if Tr.Kind = ltkWhitespace then
        HasWhitespace := True
      else if Tr.Kind = ltkLineEnding then
        HasLineEnding := True
      else if Tr.Kind = ltkComment then
      begin
        if Tr.Text = '{comment}' then
          HasComment := True;
      end
      else if Tr.Kind = ltkDirective then
      begin
        if Tr.Text = '{$DEFINE FOO}' then
          HasDirective := True;
        if Tr.Text = '{$ENDIF}' then
          HasEndifDir := True;
      end
      else if Tr.Kind = ltkInactiveSource then
      begin
        HasInactive  := True;
        InactiveText := Tr.Text;
      end;
    end;

    AssertTrue('Whitespace trivia captured', HasWhitespace);
    AssertTrue('LineEnding trivia captured', HasLineEnding);
    AssertTrue('Comment trivia captured', HasComment);
    AssertTrue('Directive trivia captured', HasDirective);
    AssertTrue('Inactive source trivia captured', HasInactive);
    AssertTrue('Closing ENDIF directive trivia captured', HasEndifDir);
    AssertEquals('Inactive source text', ' var dead: Int; ', InactiveText);
  finally
    Lexer.Free();
  end;

  { Batch mode must not populate trivia }
  Lexer := TLexer.Create('  {comment} {$DEFINE FOO} x', 'batch.pas');
  try
    while Lexer.Next().Kind <> tkEOF do ;
    AssertEquals('Batch mode captures no trivia', 0, Lexer.Trivia.Count);
  finally
    Lexer.Free();
  end;
end;

procedure TLspLexerTests.TestSourceProvider_Embed;
var
  Lexer:    TLexer;
  Provider: TMockSourceProvider;
  Tok:      TToken;
  Orig:     TEmbedOrigin;
begin
  Provider := TMockSourceProvider.Create();
  Provider.AddFile('asset.bin', 'ABC');
  Provider.AddFile('hello.txt', 'Hello');
  Lexer := TLexer.Create(
    'const X = {$EMBED ''asset.bin''}; S = {$EMBEDSTR ''hello.txt''};',
    'test.pas');
  Lexer.SourceProvider := Provider;
  Lexer.ToolingMode := True;
  try
    Tok := Lexer.Next(); { const (idx 0) }
    AssertEquals('const kind', Ord(tkConst), Ord(Tok.Kind));
    Tok := Lexer.Next(); { X (idx 1) }
    Tok := Lexer.Next(); { = (idx 2) }

    // EMBED 'asset.bin' directive spans bytes 10..30 -> ( 65 , 66 , 67 )
    Tok := Lexer.Next(); { ( (idx 3) }
    AssertEquals('Embed LParen kind', Ord(tkLParen), Ord(Tok.Kind));
    AssertEquals('Embed LParen ByteStart', 10, Tok.ByteStart);
    AssertEquals('Embed LParen ByteEnd', 30, Tok.ByteEnd);

    Tok := Lexer.Next(); { 65 (idx 4) }
    AssertEquals('Embed byte 0', '65', Tok.Value);
    AssertEquals('Embed byte 0 ByteStart', 10, Tok.ByteStart);
    AssertEquals('Embed byte 0 ByteEnd', 30, Tok.ByteEnd);

    Tok := Lexer.Next(); { , (idx 5) }
    AssertEquals('Embed comma 0', Ord(tkComma), Ord(Tok.Kind));

    Tok := Lexer.Next(); { 66 (idx 6) }
    AssertEquals('Embed byte 1', '66', Tok.Value);

    Tok := Lexer.Next(); { , (idx 7) }
    Tok := Lexer.Next(); { 67 (idx 8) }
    AssertEquals('Embed byte 2', '67', Tok.Value);

    Tok := Lexer.Next(); { ) (idx 9) }
    AssertEquals('Embed RParen kind', Ord(tkRParen), Ord(Tok.Kind));
    AssertEquals('Embed RParen ByteStart', 10, Tok.ByteStart);
    AssertEquals('Embed RParen ByteEnd', 30, Tok.ByteEnd);

    Tok := Lexer.Next(); { ; (idx 10) }
    AssertEquals('Semi after embed', Ord(tkSemicolon), Ord(Tok.Kind));

    Tok := Lexer.Next(); { S (idx 11) }
    Tok := Lexer.Next(); { = (idx 12) }

    // EMBEDSTR 'hello.txt' directive spans bytes 36..59 -> 'Hello'
    Tok := Lexer.Next(); { 'Hello' (idx 13) }
    AssertEquals('EmbedStr kind', Ord(tkStringLit), Ord(Tok.Kind));
    AssertEquals('EmbedStr value', 'Hello', Tok.Value);
    AssertEquals('EmbedStr ByteStart', 36, Tok.ByteStart);
    AssertEquals('EmbedStr ByteEnd', 59, Tok.ByteEnd);

    Tok := Lexer.Next(); { ; (idx 14) }
    AssertEquals('Semi after embedstr', Ord(tkSemicolon), Ord(Tok.Kind));
    Tok := Lexer.Next(); { EOF }
    AssertEquals('EOF after embedstr', Ord(tkEOF), Ord(Tok.Kind));

    AssertEquals('Embed origins count', 2, Lexer.EmbedOrigins.Count);

    Orig := Lexer.EmbedOrigins.Get(0);
    AssertEquals('Origin 0 DirStart', 10, Orig.DirectiveByteStart);
    AssertEquals('Origin 0 DirEnd', 30, Orig.DirectiveByteEnd);
    AssertEquals('Origin 0 AssetPath', 'asset.bin', Orig.AssetPath);
    AssertFalse('Origin 0 IsStringEmbed', Orig.IsStringEmbed);
    AssertEquals('Origin 0 FirstTokenIndex', 3, Orig.FirstTokenIndex);
    AssertEquals('Origin 0 TokenCount', 7, Orig.TokenCount);

    Orig := Lexer.EmbedOrigins.Get(1);
    AssertEquals('Origin 1 DirStart', 36, Orig.DirectiveByteStart);
    AssertEquals('Origin 1 DirEnd', 59, Orig.DirectiveByteEnd);
    AssertEquals('Origin 1 AssetPath', 'hello.txt', Orig.AssetPath);
    AssertTrue('Origin 1 IsStringEmbed', Orig.IsStringEmbed);
    AssertEquals('Origin 1 FirstTokenIndex', 13, Orig.FirstTokenIndex);
    AssertEquals('Origin 1 TokenCount', 1, Orig.TokenCount);
  finally
    Lexer.Free();
    Provider.Free();
  end;
end;

procedure TLspLexerTests.TestToolingMode_ErrorRecovery;
var
  Lexer:      TLexer;
  Tok:        TToken;
  I:          Int;
  Diag:       TLexDiagnostic;
  SawY:       Boolean;
  SawC:       Boolean;
  HasLex001:  Boolean;
  HasLex002:  Boolean;
  HasLex003:  Boolean;
  HasLex004:  Boolean;
  HasLex005:  Boolean;
  HasLex006:  Boolean;
begin
  { 1. Unterminated string literal recovers across newline and reaches EOF }
  SawY := False;
  Lexer := TLexer.Create('const X = ''unterminated' + #10 + 'y := 1;', 'test.pas');
  Lexer.ToolingMode := True;
  try
    while True do
    begin
      Tok := Lexer.Next();
      if Tok.Kind = tkEOF then Break;
      if Tok.Value = 'y' then SawY := True;
    end;
    AssertTrue('Diagnostics recorded for unterminated string', Lexer.Diagnostics.Count > 0);
    Diag := Lexer.Diagnostics.Get(0);
    AssertEquals('Unterminated string code', 'LEX001', Diag.Code);
    AssertTrue('Recovered and lexed subsequent line', SawY);
  finally
    Lexer.Free();
  end;

  { 2. Missing embed, unsupported directive, invalid codepoint, bad symbol, unterminated comment }
  HasLex001 := False;
  HasLex002 := False;
  HasLex003 := False;
  HasLex004 := False;
  HasLex005 := False;
  HasLex006 := False;
  SawC := False;

  Lexer := TLexer.Create(
    'const A = {$EMBED ''missing.bin''}; {$INCLUDE ''inc.pas''} B = #$110000; ` C = ''oops' + #10 + '{ unclosed',
    'err.pas');
  Lexer.ToolingMode := True;
  try
    while True do
    begin
      Tok := Lexer.Next();
      if Tok.Kind = tkEOF then Break;
      if Tok.Value = 'C' then SawC := True;
    end;
    AssertTrue('Recovered and lexed C', SawC);
    for I := 0 to Lexer.Diagnostics.Count - 1 do
    begin
      Diag := Lexer.Diagnostics.Get(I);
      if Diag.Code = 'LEX001' then HasLex001 := True;
      if Diag.Code = 'LEX002' then HasLex002 := True;
      if Diag.Code = 'LEX003' then HasLex003 := True;
      if Diag.Code = 'LEX004' then HasLex004 := True;
      if Diag.Code = 'LEX005' then HasLex005 := True;
      if Diag.Code = 'LEX006' then HasLex006 := True;
    end;
    AssertTrue('LEX001 unterminated string recorded', HasLex001);
    AssertTrue('LEX002 unterminated comment recorded', HasLex002);
    AssertTrue('LEX003 invalid codepoint recorded', HasLex003);
    AssertTrue('LEX004 missing embed recorded', HasLex004);
    AssertTrue('LEX005 unexpected symbol recorded', HasLex005);
    AssertTrue('LEX006 unsupported directive recorded', HasLex006);
  finally
    Lexer.Free();
  end;
end;

procedure TLspLexerTests.TestUnitLoader_SourceProviderOverlay;
var
  Loader:      TUnitLoader;
  Provider:    TMockSourceProvider;
  SearchPaths: TStringList;
  Units:       TStringList;
  Loaded:      TObjectList;
  U:           TUnit;
begin
  { 1. Overlay located via search path '/mem' -> '/mem/foo.pas' }
  Provider := TMockSourceProvider.Create();
  Provider.AddFile('/mem/foo.pas', 'unit foo; interface implementation end.');
  SearchPaths := TStringList.Create();
  SearchPaths.Add('/mem');
  Loader := TUnitLoader.Create(SearchPaths, nil);
  Loader.SourceProvider := Provider;
  Units := TStringList.Create();
  Units.Add('foo');
  try
    Loaded := Loader.LoadAll(Units);
    try
      AssertEquals('Loaded 1 unit from /mem', 1, Loaded.Count);
      U := TUnit(Loaded.Items[0]);
      AssertEquals('Unit name foo', 'foo', U.Name);
      AssertEquals('Unit source path', '/mem/foo.pas', U.SourceFile);
    finally
      Loaded.Free();
    end;
  finally
    Loader.Free();
    Units.Free();
    SearchPaths.Free();
    Provider.Free();
  end;

  { 2. Bare-name overlay fallback with empty search paths }
  Provider := TMockSourceProvider.Create();
  Provider.AddFile('bar.pas', 'unit bar; interface implementation end.');
  SearchPaths := TStringList.Create();
  Loader := TUnitLoader.Create(SearchPaths, nil);
  Loader.SourceProvider := Provider;
  Units := TStringList.Create();
  Units.Add('bar');
  try
    Loaded := Loader.LoadAll(Units);
    try
      AssertEquals('Loaded 1 bare unit', 1, Loaded.Count);
      U := TUnit(Loaded.Items[0]);
      AssertEquals('Unit name bar', 'bar', U.Name);
      AssertEquals('Unit bare source path', 'bar.pas', U.SourceFile);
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
