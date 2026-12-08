{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit cp.test.nativetls;

{ Placeholder test unit for the [NativeTLS] attribute.

  OWNER: card A1.  Created empty by card P0-3 and already registered in
  TestRunner.pas, so the owning card replaces the placeholder test with its
  real tests in this file and does not edit the runner. }

interface

uses
  blaise.testing;

type
  TNativeTlsTests = class(TTestCase)
  published
    procedure TestPlaceholder;
  end;

implementation

procedure TNativeTlsTests.TestPlaceholder;
begin
  AssertTrue('placeholder (card A1)', True);
end;

initialization
  RegisterTest(TNativeTlsTests);

end.
