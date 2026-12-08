{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ IPromise<T>: the result of one submission to an executor, and TPromise<T>,
  the producer side that executors use to complete it.

  OWNER: card C4.  Signatures FROZEN by card P0-3 (docs/concurrency-api.adoc,
  section "IPromise").

  STATE.  A promise is in one of three states: pending, completed, or
  completed-as-cancelled.  Completion is made by exactly one of SetResult or
  SetFailure; the first completion wins and a later one is ignored.  Done is
  True once a completion has been recorded.

  CANCELLATION.  Cancel is cooperative.  Before completion it records the
  request and calls the cancel hook once (the hook the executor installed with
  SetCancelHook, or, if none is installed yet, the hook when SetCancelHook is
  called).  Cancel after completion is a no-op.  A promise whose Cancel was
  requested before completion is completed as cancelled: Get and GetWithin
  raise EPromiseCancelled and any value or failure the producer recorded is
  discarded.  Cancel does not complete the promise by itself; the waiter sees
  the outcome when the producer completes it (the executor completes it when
  the cancelled task ends).

  GET.  Get waits (parking a fibre, or blocking an OS-thread caller) until the
  promise is complete, then returns the value, raises EPromiseFailed (the task
  raised; the message is "<original class name>: <original message>"), or
  raises EPromiseCancelled.  Get is a cancellation point: a cancelled caller
  raises EFiberCancelled from it and the promise stays usable for other
  callers.  Get may be called any number of times; each returns the same
  value.

  GETWITHIN.  GetWithin(ATimeoutMs, AValue) returns True with AValue set once
  the promise is complete, and False with AValue unchanged when ATimeoutMs
  elapses first (ATimeoutMs = 0 only polls; a negative value waits without a
  limit).  It raises as Get does for failure and cancellation.  It is a
  cancellation point.

  VISIBILITY.  The value is stored under the promise's lock before Done is
  published and before any waiter is woken, so a caller that obtains the value
  sees every write the producer made before SetResult.

  THREADS.  Any thread or fibre may call Get, GetWithin, Cancel and the
  property getters.  SetResult, SetFailure and SetCancelHook are called by the
  producer (the executor).  The waits go through async.wait's TWaitQueue, so
  a fibre parks and frees its worker, and an OS-thread caller blocks its
  thread (and raises EBlockingWaitError on a shared-pool worker thread).

  The promise's own state is guarded by a pthread mutex that is never held
  across a wait.  Waiters are woken while that mutex is held, after the state
  they wait for has been written.

  The wait uses only TWaitQueue's public Enqueue and TWaiter.Wait(ms); it does
  not depend on how timed waits are implemented. }

unit async.promise;

interface

uses
  SysUtils, async.errors, async.wait;

type
  { The cancellation request an executor installs on a promise. }
  TPromiseCancelHook = reference to procedure;

  { The recorded outcome of a promise once it is complete.  poPending means
    not complete yet. }
  TPromiseOutcome = (poPending, poValue, poFailed, poCancelled);

  IPromise<T> = interface
    function Get: T;
    function GetWithin(ATimeoutMs: Int32; out AValue: T): Boolean;
    procedure Cancel;
    function GetDone: Boolean;
    function GetCancelled: Boolean;
    { True once a value, a failure or a cancellation is recorded. }
    property Done: Boolean read GetDone;
    { True once Cancel has been called (before completion). }
    property Cancelled: Boolean read GetCancelled;
  end;

  { Producer side.  The executor creates one per submission, installs the
    hook, and calls exactly one of SetResult or SetFailure when the task
    ends.  Completion publishes the value before waking waiters. }
  TPromise<T> = class(IPromise<T>)
  private
    FMtx: array[0..7] of Int64;
    FWaiters: TWaitQueue;
    FValue: T;
    FOutcome: TPromiseOutcome;          { valid once FDone }
    FDone: Boolean;
    FFailClass: string;
    FFailMsg: string;
    FCancelRequested: Boolean;
    FHook: TPromiseCancelHook;
    FHookFired: Boolean;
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
    { Internal helpers of Get and GetWithin (public only because a generic
      method cannot call a private method of its class from another unit).
      Callers do not use them.  WaitDone waits until the promise is complete
      (True) or AMs elapses (False); AMs < 0 waits without a limit, 0 only
      polls.  RaiseOutcome raises for a failed or cancelled outcome. }
    function WaitDone(AMs: Int64): Boolean;
    procedure RaiseOutcome(AOutcome: TPromiseOutcome; const AClass: string;
      const AMsg: string);
    property Done: Boolean read GetDone;
    property Cancelled: Boolean read GetCancelled;
  end;

implementation

uses
  runtime.thread, async.fibers;

constructor TPromise<T>.Create;
begin
  inherited Create();
  pthread_mutex_init(@Self.FMtx[0], nil);
  Self.FWaiters := TWaitQueue.Create();
  Self.FOutcome := poPending;
  Self.FDone := False;
  Self.FCancelRequested := False;
  Self.FHookFired := False;
end;

destructor TPromise<T>.Destroy;
begin
  Self.FWaiters.Free();
  pthread_mutex_destroy(@Self.FMtx[0]);
  inherited Destroy();
end;

function TPromise<T>.WaitDone(AMs: Int64): Boolean;
var
  W: TWaiter;
  Deadline, Rem: Int64;
  R: TWaitResult;
begin
  Deadline := 0;
  if AMs > 0 then
    Deadline := MonotonicNowNs() + AMs * Int64(1000000);
  while True do
  begin
    { Register under the promise's lock, so a completion made after this
      check cannot miss the waiter. }
    pthread_mutex_lock(@Self.FMtx[0]);
    if Self.FDone then
    begin
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit(True);
    end;
    if AMs = 0 then
    begin
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit(False);
    end;
    W := Self.FWaiters.Enqueue();
    pthread_mutex_unlock(@Self.FMtx[0]);
    if AMs < 0 then
      R := W.Wait(-1)
    else
    begin
      Rem := (Deadline - MonotonicNowNs()) div Int64(1000000);
      if Rem < 0 then
        Rem := 0;
      R := W.Wait(Rem);
    end;
    if R = wrTimedOut then
    begin
      pthread_mutex_lock(@Self.FMtx[0]);
      Result := Self.FDone;
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit;
    end;
    { Woken: re-check.  A wakeup handed on by a cancelled waiter, or one that
      is not the completion, sends the caller back to register again. }
  end;
end;

procedure TPromise<T>.RaiseOutcome(AOutcome: TPromiseOutcome; const AClass: string;
  const AMsg: string);
begin
  if AOutcome = poFailed then
    raise EPromiseFailed.Create(AClass + ': ' + AMsg);
  if AOutcome = poCancelled then
    raise EPromiseCancelled.Create('promise was cancelled before it completed');
end;

function TPromise<T>.Get: T;
var
  Outcome: TPromiseOutcome;
  FC, FM: string;
begin
  Self.WaitDone(-1);
  pthread_mutex_lock(@Self.FMtx[0]);
  Outcome := Self.FOutcome;
  FC := Self.FFailClass;
  FM := Self.FFailMsg;
  if Outcome = poValue then
    Result := Self.FValue;
  pthread_mutex_unlock(@Self.FMtx[0]);
  Self.RaiseOutcome(Outcome, FC, FM);
end;

function TPromise<T>.GetWithin(ATimeoutMs: Int32; out AValue: T): Boolean;
var
  Outcome: TPromiseOutcome;
  FC, FM: string;
begin
  if not Self.WaitDone(ATimeoutMs) then
    Exit(False);
  pthread_mutex_lock(@Self.FMtx[0]);
  Outcome := Self.FOutcome;
  FC := Self.FFailClass;
  FM := Self.FFailMsg;
  if Outcome = poValue then
    AValue := Self.FValue;
  pthread_mutex_unlock(@Self.FMtx[0]);
  Self.RaiseOutcome(Outcome, FC, FM);
  Result := True;
end;

procedure TPromise<T>.Cancel;
var
  Hook: TPromiseCancelHook;
  Fire: Boolean;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  if Self.FDone or Self.FCancelRequested then
  begin
    pthread_mutex_unlock(@Self.FMtx[0]);
    Exit;
  end;
  Self.FCancelRequested := True;
  Hook := Self.FHook;
  Fire := (Hook <> nil) and (not Self.FHookFired);
  if Fire then
    Self.FHookFired := True;
  pthread_mutex_unlock(@Self.FMtx[0]);
  { The hook runs outside the lock: it may complete or inspect this promise. }
  if Fire then
    Hook();
end;

function TPromise<T>.GetDone: Boolean;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Result := Self.FDone;
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

function TPromise<T>.GetCancelled: Boolean;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Result := Self.FCancelRequested;
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

procedure TPromise<T>.SetResult(const AValue: T);
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  if Self.FDone then
  begin
    pthread_mutex_unlock(@Self.FMtx[0]);
    Exit;
  end;
  if Self.FCancelRequested then
    Self.FOutcome := poCancelled
  else
  begin
    { The value is written before FDone is published and before any waiter
      is woken (both under this lock). }
    Self.FValue := AValue;
    Self.FOutcome := poValue;
  end;
  Self.FDone := True;
  Self.FWaiters.WakeAll();
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

procedure TPromise<T>.SetFailure(const AClassName: string;
  const AMessage: string);
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  if Self.FDone then
  begin
    pthread_mutex_unlock(@Self.FMtx[0]);
    Exit;
  end;
  if Self.FCancelRequested then
    Self.FOutcome := poCancelled
  else
  begin
    Self.FFailClass := AClassName;
    Self.FFailMsg := AMessage;
    Self.FOutcome := poFailed;
  end;
  Self.FDone := True;
  Self.FWaiters.WakeAll();
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

procedure TPromise<T>.SetCancelHook(AHook: TPromiseCancelHook);
var
  Fire: Boolean;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FHook := AHook;
  Fire := Self.FCancelRequested and (not Self.FHookFired) and (AHook <> nil);
  if Fire then
    Self.FHookFired := True;
  pthread_mutex_unlock(@Self.FMtx[0]);
  { A Cancel remembered from before the hook was installed fires it now. }
  if Fire then
    AHook();
end;

end.
