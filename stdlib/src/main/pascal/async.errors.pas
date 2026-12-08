{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Exceptions of the concurrency API (frozen by card P0-3; see
  docs/concurrency-api.adoc, section "Exceptions").

  This unit is complete as written.  No later card edits it: a card that
  needs another exception class stops and reports, so the coordinator can
  change the contract.

  ENotImplemented is what every stub body raises until the card that owns
  the unit replaces the body.  EFiberCancelled (unit async.fibers) stays the
  cancellation exception; it is not redeclared here. }

unit async.errors;

interface

uses
  SysUtils;

type
  { Base of every exception class below. }
  EConcurrencyError = class(Exception)
  end;

  { A stub routine whose owner card has not filled it in yet. }
  ENotImplemented = class(EConcurrencyError)
  end;

  { Misuse of an IThread or TThread: joining oneself, setting
    FreeOnTerminate after start, an Unbind with no matching Bind. }
  EThreadError = class(EConcurrencyError)
  end;

  { Misuse of a Mutex: Unlock by a non-owner, Lock by the current owner. }
  EMutexError = class(EConcurrencyError)
  end;

  { A blocking OS-thread wait was attempted on a shared-pool worker thread
    (debug builds; release builds count it instead). }
  EBlockingWaitError = class(EConcurrencyError)
  end;

  { Base of the promise exceptions.  Deliberately not a subclass of
    EFiberCancelled: a promise that was cancelled is a result the waiter
    observes, not a cancellation of the waiter. }
  EPromiseError = class(EConcurrencyError)
  end;

  { IPromise<T>.Get on a submission whose task raised.  Message holds the
    original exception's class name and message. }
  EPromiseFailed = class(EPromiseError)
  end;

  { IPromise<T>.Get on a promise that was cancelled before it completed. }
  EPromiseCancelled = class(EPromiseError)
  end;

  { An executor refused a submission: shutting down, or full (Execute and
    Submit raise; TrySubmit returns False instead). }
  EExecutorRejected = class(EConcurrencyError)
  end;

  { Put on a closed IBlockingQueue<T>, or Take on a queue that is closed and
    drained. }
  EQueueClosed = class(EConcurrencyError)
  end;

implementation

end.
