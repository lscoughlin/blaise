{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Helper unit for threadvarfibre.tests (card A8): declares a threadvar in
  ANOTHER unit, so the test checks that a fibre-local slot is reached through
  the active context from a separately compiled unit.  Registers nothing; the
  test unit uses this unit directly. }

unit ThreadVarFibre.Helper;

interface

threadvar
  HelperVal: Int32 = 5;

{ The address of HelperVal as the calling fibre sees it. }
function HelperSlotAddr: Pointer;

implementation

function HelperSlotAddr: Pointer;
begin
  Result := Pointer(@HelperVal);
end;

end.
