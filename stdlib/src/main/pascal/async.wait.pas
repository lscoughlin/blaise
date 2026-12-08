{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ The caller-aware wait primitive that every blocking API builds on, and the
  shared-worker check.

  OWNER: card B2 (IsSharedWorkerThread's flag is set by B4).  FROZEN by card
  P0-3: only TWaitResult and IsSharedWorkerThread below.  B2 adds the waiter
  and wait-queue types it designs (they are internal to the library and not
  part of docs/concurrency-api.adoc); B2 does not change what is declared
  here.  Until B2 lands every routine raises ENotImplemented. }

unit async.wait;

interface

uses
  SysUtils, async.errors;

type
  { How a timed wait ended.  A cancelled wait raises EFiberCancelled. }
  TWaitResult = (wrWoken, wrTimedOut);

{ True while the calling OS thread is acting as a shared-pool worker.  A
  blocking OS-thread wait checks it and raises EBlockingWaitError. }
function IsSharedWorkerThread(): Boolean;

implementation

function IsSharedWorkerThread(): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('IsSharedWorkerThread: owner card B2');
end;

end.
