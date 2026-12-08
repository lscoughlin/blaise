{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit cp.test.e2e.fibrelocal;

{ Placeholder test unit for fibre-local threadvars compiled and run.

  OWNER: card A3, A4 and A5.  Created empty by card P0-3 and already registered in
  TestRunner.pas, so the owning card replaces the placeholder test with its
  real tests in this file and does not edit the runner. }

interface

uses
  blaise.testing;

type
  TE2EFibreLocalTests = class(TTestCase)
  published
    procedure TestPlaceholder;
  end;

implementation

procedure TE2EFibreLocalTests.TestPlaceholder;
begin
  AssertTrue('placeholder (card A3, A4 and A5)', True);
end;

initialization
  RegisterTest(TE2EFibreLocalTests);

end.
