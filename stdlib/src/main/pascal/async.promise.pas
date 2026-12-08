{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ IPromise<T>: the result of one submission to an executor, and TPromise<T>,
  the producer side that executors use to complete it.

  OWNER: card C4.  FROZEN by card P0-3 (docs/concurrency-api.adoc).  Until
  C4 lands every method raises ENotImplemented.

  Contract: Get waits (parking a fibre, blocking an OS-thread context) and
  returns the value, or raises EPromiseFailed (the task raised) or
  EPromiseCancelled (the promise was cancelled).  GetWithin, the timed Get, returns
  False on timeout and leaves AValue unchanged; on completion it returns
  True with the value, and raises as Get does for failure and cancellation.
  A caller that obtains the value sees every write the producer made before
  completing.  Cancel asks cooperatively: it calls the hook the executor
  installed, once; a Cancel made before the hook is installed is remembered
  and calls the hook when SetCancelHook installs it. }

unit async.promise;

interface

uses
  SysUtils, async.errors;

type
  { The cancellation request an executor installs on a promise. }
  TPromiseCancelHook = reference to procedure;

  IPromise<T> = interface
    function Get: T;
    function GetWithin(ATimeoutMs: Int32; out AValue: T): Boolean;
    procedure Cancel;
    function GetDone: Boolean;
    function GetCancelled: Boolean;
    { True once a value, a failure or a cancellation is recorded. }
    property Done: Boolean read GetDone;
    { True once Cancel has been called. }
    property Cancelled: Boolean read GetCancelled;
  end;

  { Producer side.  The executor creates one per submission, installs the
    hook, and calls exactly one of SetResult or SetFailure when the task
    ends.  Completion publishes the value before waking waiters. }
  TPromise<T> = class(IPromise<T>)
  public
    constructor Create;
    destructor Destroy; override;
    function Get: T;
    function GetWithin(ATimeoutMs: Int32; out AValue: T): Boolean;
    procedure Cancel;
    function GetDone: Boolean;
    function GetCancelled: Boolean;
    procedure SetResult(const AValue: T);
    { AClassName and AMessage describe the exception the task raised. }
    procedure SetFailure(const AClassName: string; const AMessage: string);
    procedure SetCancelHook(AHook: TPromiseCancelHook);
    property Done: Boolean read GetDone;
    property Cancelled: Boolean read GetCancelled;
  end;

implementation

constructor TPromise<T>.Create;
begin
  inherited Create();
end;

destructor TPromise<T>.Destroy;
begin
  inherited Destroy();
end;

function TPromise<T>.Get: T;
begin
  raise ENotImplemented.Create('TPromise.Get: owner card C4');
end;

function TPromise<T>.GetWithin(ATimeoutMs: Int32; out AValue: T): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TPromise.GetWithin: owner card C4');
end;

procedure TPromise<T>.Cancel;
begin
  raise ENotImplemented.Create('TPromise.Cancel: owner card C4');
end;

function TPromise<T>.GetDone: Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TPromise.GetDone: owner card C4');
end;

function TPromise<T>.GetCancelled: Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TPromise.GetCancelled: owner card C4');
end;

procedure TPromise<T>.SetResult(const AValue: T);
begin
  raise ENotImplemented.Create('TPromise.SetResult: owner card C4');
end;

procedure TPromise<T>.SetFailure(const AClassName: string;
  const AMessage: string);
begin
  raise ENotImplemented.Create('TPromise.SetFailure: owner card C4');
end;

procedure TPromise<T>.SetCancelHook(AHook: TPromiseCancelHook);
begin
  raise ENotImplemented.Create('TPromise.SetCancelHook: owner card C4');
end;

end.
