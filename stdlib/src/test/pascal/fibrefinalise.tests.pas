{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Placeholder test unit for fibre-local managed-slot finalisers.

  OWNER: card A6.  Created empty by card P0-3 and already registered in
  Test.Registry, so the owning card replaces the placeholder test with its
  real tests in this file and does not edit any registry.

  Self-registers via the initialization section. }

unit FibreFinalise.Tests;

interface

uses
  blaise.testing;

type
  TFibreFinaliseTests = class(TTestCase)
  published
    procedure TestPlaceholder;
  end;

implementation

procedure TFibreFinaliseTests.TestPlaceholder;
begin
  AssertTrue('placeholder (card A6)', True);
end;

initialization
  RegisterTest(TFibreFinaliseTests);

end.
