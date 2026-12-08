{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Mutex: one non-recursive lock for fibres of every pool, dedicated fibres
  and attached root contexts.

  OWNER: card B3.  FROZEN by card P0-3 (docs/concurrency-api.adoc).  Until
  B3 lands every method raises ENotImplemented.

  Contract: Unlock by a non-owner and Lock by the owner raise EMutexError.
  Waiters of every kind are served FIFO.  Lock and Lock(ATimeoutMs) are
  cancellation points.  A waiter that times out or is cancelled leaves the
  queue atomically with respect to Unlock. }

unit async.mutex;

interface

uses
  SysUtils, async.errors;

type
  TMutex = class
  public
    constructor Create;
    destructor Destroy; override;
    { Block until the mutex is held by the caller. }
    procedure Lock; overload;
    { As Lock, giving up after ATimeoutMs milliseconds; True when the mutex
      is now held, False on timeout. }
    function Lock(ATimeoutMs: Int32): Boolean; overload;
    { Take the mutex if free, without waiting. }
    function TryLock: Boolean;
    procedure Unlock;
  end;

implementation

constructor TMutex.Create;
begin
  inherited Create();
end;

destructor TMutex.Destroy;
begin
  inherited Destroy();
end;

procedure TMutex.Lock;
begin
  raise ENotImplemented.Create('TMutex.Lock: owner card B3');
end;

function TMutex.Lock(ATimeoutMs: Int32): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TMutex.Lock(timeout): owner card B3');
end;

function TMutex.TryLock: Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TMutex.TryLock: owner card B3');
end;

procedure TMutex.Unlock;
begin
  raise ENotImplemented.Create('TMutex.Unlock: owner card B3');
end;

end.
