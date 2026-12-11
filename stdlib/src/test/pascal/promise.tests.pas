{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for IPromise<T> / TPromise<T> (unit async.promise, card C4).

  Covers: success and failure paths; Get from a fibre and from a plain
  pthread; GetWithin timed out and completed; Cancel calls the hook exactly
  once (also when the hook is installed after Cancel); a cancelled promise
  raises EPromiseCancelled from Get; Cancel after completion is a no-op; a
  value written before completion is visible to every consumer (many producer
  and consumer fibres, checked with atomic counters); a waiter cancelled while
  it waits leaves the promise usable.

  Every wait is bounded.  The fibre tests run a watchdog fibre that, after
  WATCHDOG_MS, completes any still-pending promise with a failure and records
  that it fired, so a broken wait fails the test instead of hanging the
  scheduler.  The OS-thread test uses the same watchdog for its pthread.

  NATIVE BACKEND ONLY.  Self-registers via the initialization section. }

unit Promise.Tests;

interface

uses
  blaise.testing, SysUtils, async.errors, async.fibers, async.promise;

type
  TPromiseTests = class(TTestCase)
  published
    procedure TestSetResult_GetReturnsValueAndRepeats;
    procedure TestSetFailure_GetRaisesEPromiseFailed;
    procedure TestGet_FromFibre;
    procedure TestGet_FromOsThread;
    procedure TestGetWithin_TimesOutAndLeavesValue;
    procedure TestGetWithin_FromFibreTimesOutThenCompletes;
    procedure TestCancel_HookCalledOnce;
    procedure TestCancel_RememberedUntilHookInstalled;
    procedure TestCancel_GetRaisesEPromiseCancelled;
    procedure TestCancel_AfterCompletionIsNoOp;
    procedure TestInterface_DoneAndCancelledThroughIPromise;
    procedure TestCompletion_VisibleToManyProducersAndConsumers;
    procedure TestGet_CancelledWaiterLeavesPromiseUsable;
  end;

implementation

uses
  runtime.atomic, runtime.thread;

const
  WATCHDOG_MS = 5000;
  NP = 16;     { promises in the visibility test }
  NC = 8;      { consumer fibres in the visibility test }

var
  GP: TPromise<Int32>;                       { the promise of a single-promise test }
  GWd: array[0..NP - 1] of TPromise<Int32>;  { promises the watchdog may fail }
  GWdCount: Int32;
  GWdExpected: Int32;                        { consumers the test waits for }
  GWdFinished: Int32;                        { consumers that have finished }
  GWdFired: Int32;                           { 1 when the watchdog gave up }
  GRes: Int32;
  GRes2: Int32;
  GHookCalls: Int32;
  GPayA: array[0..NP - 1] of Int32;          { written before completion }
  GPayB: array[0..NP - 1] of Int32;          { written before completion }
  GOk: Int32;
  GBad: Int32;
  GVictim: TFiberTask;

{ Fails every still-pending promise of GWd after WATCHDOG_MS, unless the
  expected consumers have finished first.  SetFailure is a no-op on a promise
  that already completed, so the watchdog never changes a finished result. }
procedure WatchdogFiber(Arg: Pointer);
var
  Start: Int64;
  I: Int32;
begin
  Start := MonotonicNowNs();
  while (_AtomicAddInt32(@GWdFinished, 0) < GWdExpected) and
        ((MonotonicNowNs() - Start) < Int64(WATCHDOG_MS) * Int64(1000000)) do
    FiberSleep(5);
  if _AtomicAddInt32(@GWdFinished, 0) < GWdExpected then
  begin
    _AtomicAddInt32(@GWdFired, 1);
    for I := 0 to GWdCount - 1 do
      GWd[I].SetFailure('Watchdog', 'test deadline elapsed');
  end;
end;

procedure ResetWatchdog(AExpected: Int32);
begin
  GWdExpected := AExpected;
  GWdFinished := 0;
  GWdFired := 0;
end;

{ --- success and failure, main thread -------------------------------------- }

procedure TPromiseTests.TestSetResult_GetReturnsValueAndRepeats;
var
  P: TPromise<Int32>;
  V: Int32;
begin
  P := TPromise<Int32>.Create();
  AssertFalse('not done before completion', P.Done);
  P.SetResult(42);
  AssertTrue('done after SetResult', P.Done);
  AssertFalse('not cancelled', P.Cancelled);
  V := P.Get();
  AssertEquals('first Get returns the value', 42, V);
  V := P.Get();
  AssertEquals('second Get returns the same value', 42, V);
  P.Free();
end;

procedure TPromiseTests.TestSetFailure_GetRaisesEPromiseFailed;
var
  P: TPromise<Int32>;
  V: Int32;
  Raised: Boolean;
  Msg: string;
begin
  P := TPromise<Int32>.Create();
  P.SetFailure('EBoom', 'it broke');
  AssertTrue('done after SetFailure', P.Done);
  Raised := False;
  Msg := '';
  try
    V := P.Get();
  except
    on E: EPromiseFailed do
    begin
      Raised := True;
      Msg := E.Message;
    end;
  end;
  AssertTrue('Get raised EPromiseFailed', Raised);
  AssertEquals('message holds the original class and message',
    'EBoom: it broke', Msg);
  P.Free();
end;

{ --- Get from a fibre ------------------------------------------------------ }

procedure FibreConsumer(Arg: Pointer);
var
  V: Int32;
begin
  try
    V := GP.Get();
    GRes := V;
  except
    on E: Exception do
      GRes2 := 1;
  end;
  _AtomicAddInt32(@GWdFinished, 1);
end;

procedure FibreProducer(Arg: Pointer);
begin
  FiberSleep(10);            { let the consumer park first }
  GP.SetResult(42);
end;

procedure TPromiseTests.TestGet_FromFibre;
begin
  GP := TPromise<Int32>.Create();
  GWdCount := 1;
  GWd[0] := GP;
  GRes := 0;
  GRes2 := 0;
  ResetWatchdog(1);
  SpawnFiber(@FibreConsumer, nil);
  SpawnFiber(@FibreProducer, nil);
  SpawnFiber(@WatchdogFiber, nil);
  RunSchedulerMC(4);
  AssertEquals('watchdog did not fire', 0, GWdFired);
  AssertEquals('fibre Get returned the value', 42, GRes);
  AssertEquals('fibre Get did not raise', 0, GRes2);
  GP.Free();
end;

{ --- Get from a plain pthread ---------------------------------------------- }

procedure OsConsumer(Arg: Pointer);
var
  V: Int32;
begin
  try
    V := GP.Get();
    GRes := V;
  except
    on E: Exception do
      GRes2 := 1;
  end;
  _AtomicAddInt32(@GWdFinished, 1);
end;

procedure TPromiseTests.TestGet_FromOsThread;
var
  T: Int64;
begin
  GP := TPromise<Int32>.Create();
  GWdCount := 1;
  GWd[0] := GP;
  GRes := 0;
  GRes2 := 0;
  ResetWatchdog(1);
  T := 0;
  pthread_create(@T, nil, Pointer(@OsConsumer), nil);
  SpawnFiber(@FibreProducer, nil);
  SpawnFiber(@WatchdogFiber, nil);
  RunSchedulerMC(2);
  pthread_join(T, nil);
  AssertEquals('watchdog did not fire', 0, GWdFired);
  AssertEquals('OS-thread Get returned the value', 42, GRes);
  AssertEquals('OS-thread Get did not raise', 0, GRes2);
  GP.Free();
end;

{ --- GetWithin ------------------------------------------------------------- }

procedure TPromiseTests.TestGetWithin_TimesOutAndLeavesValue;
var
  P: TPromise<Int32>;
  V: Int32;
  Ok: Boolean;
begin
  P := TPromise<Int32>.Create();
  V := 7;
  Ok := P.GetWithin(20, V);
  AssertFalse('GetWithin timed out', Ok);
  AssertEquals('AValue unchanged on timeout', 7, V);
  P.SetResult(9);
  Ok := P.GetWithin(20, V);
  AssertTrue('GetWithin returns True once completed', Ok);
  AssertEquals('GetWithin sets the value', 9, V);
  P.Free();
end;

procedure FibreTimedConsumer(Arg: Pointer);
var
  V: Int32;
  Ok: Boolean;
begin
  try
    V := -1;
    { The producer completes after 200 ms, so this times out. }
    Ok := GP.GetWithin(20, V);
    if (not Ok) and (V = -1) then
      GRes2 := 1;
    V := -1;
    { Bounded: returns False on expiry, so the test cannot hang here. }
    Ok := GP.GetWithin(WATCHDOG_MS, V);
    if Ok then
      GRes := V;
  except
    on E: Exception do
      GRes2 := -1;
  end;
  _AtomicAddInt32(@GWdFinished, 1);
end;

procedure FibreSlowProducer(Arg: Pointer);
begin
  FiberSleep(200);
  GP.SetResult(42);
end;

procedure TPromiseTests.TestGetWithin_FromFibreTimesOutThenCompletes;
begin
  GP := TPromise<Int32>.Create();
  GWdCount := 1;
  GWd[0] := GP;
  GRes := 0;
  GRes2 := 0;
  ResetWatchdog(1);
  SpawnFiber(@FibreTimedConsumer, nil);
  SpawnFiber(@FibreSlowProducer, nil);
  SpawnFiber(@WatchdogFiber, nil);
  RunSchedulerMC(4);
  AssertEquals('watchdog did not fire', 0, GWdFired);
  AssertEquals('first GetWithin timed out and left the value alone', 1, GRes2);
  AssertEquals('second GetWithin returned the value', 42, GRes);
  GP.Free();
end;

{ --- Cancel ---------------------------------------------------------------- }

procedure TPromiseTests.TestCancel_HookCalledOnce;
var
  P: TPromise<Int32>;
  H: TPromiseCancelHook;
begin
  P := TPromise<Int32>.Create();
  GHookCalls := 0;
  H := procedure
    begin
      GHookCalls := GHookCalls + 1;
    end;
  P.SetCancelHook(H);
  AssertEquals('hook not called by installing it', 0, GHookCalls);
  P.Cancel();
  AssertEquals('Cancel calls the hook', 1, GHookCalls);
  P.Cancel();
  AssertEquals('a second Cancel does not call the hook again', 1, GHookCalls);
  AssertTrue('Cancelled after Cancel', P.Cancelled);
  AssertFalse('Cancel did not complete the promise by itself', P.Done);
  P.Free();
end;

procedure TPromiseTests.TestCancel_RememberedUntilHookInstalled;
var
  P: TPromise<Int32>;
  H: TPromiseCancelHook;
begin
  P := TPromise<Int32>.Create();
  GHookCalls := 0;
  H := procedure
    begin
      GHookCalls := GHookCalls + 1;
    end;
  P.Cancel();
  AssertEquals('no hook yet, so nothing is called', 0, GHookCalls);
  AssertTrue('Cancel was remembered', P.Cancelled);
  P.SetCancelHook(H);
  AssertEquals('installing the hook fires the remembered Cancel', 1, GHookCalls);
  P.Cancel();
  AssertEquals('later Cancel does not fire it again', 1, GHookCalls);
  P.Free();
end;

procedure TPromiseTests.TestCancel_GetRaisesEPromiseCancelled;
var
  P: TPromise<Int32>;
  V: Int32;
  Raised: Boolean;
begin
  P := TPromise<Int32>.Create();
  P.Cancel();
  { The producer's completion after the cancel request is a cancellation. }
  P.SetResult(5);
  AssertTrue('done after completion', P.Done);
  AssertTrue('cancelled', P.Cancelled);
  Raised := False;
  try
    V := P.Get();
  except
    on E: EPromiseCancelled do
      Raised := True;
  end;
  AssertTrue('Get raised EPromiseCancelled', Raised);
  P.Free();
end;

procedure TPromiseTests.TestCancel_AfterCompletionIsNoOp;
var
  P: TPromise<Int32>;
  H: TPromiseCancelHook;
  V: Int32;
begin
  P := TPromise<Int32>.Create();
  GHookCalls := 0;
  H := procedure
    begin
      GHookCalls := GHookCalls + 1;
    end;
  P.SetCancelHook(H);
  P.SetResult(3);
  P.Cancel();
  AssertEquals('Cancel after completion does not call the hook', 0, GHookCalls);
  AssertFalse('Cancel after completion records nothing', P.Cancelled);
  V := P.Get();
  AssertEquals('value kept after a late Cancel', 3, V);
  P.Free();
end;

{ F3: Done and Cancelled read through the IPromise<Int> interface, before
  and after completion, and after Cancel.  The instantiated generic
  interface used to drop its properties, so P.Done failed to compile. }
procedure TPromiseTests.TestInterface_DoneAndCancelledThroughIPromise;
var
  Q: TPromise<Int32>;
  P: IPromise<Int32>;
begin
  Q := TPromise<Int32>.Create();
  P := Q;
  AssertFalse('not done before completion (interface)', P.Done);
  AssertFalse('not cancelled before completion (interface)', P.Cancelled);
  Q.SetResult(7);
  AssertTrue('done after SetResult (interface)', P.Done);
  AssertFalse('not cancelled after SetResult (interface)', P.Cancelled);
  P := nil;
  Q.Free();
  Q := TPromise<Int32>.Create();
  P := Q;
  Q.Cancel();
  AssertTrue('cancelled after Cancel (interface)', P.Cancelled);
  AssertFalse('Cancel alone does not complete the promise (interface)', P.Done);
  P := nil;
  Q.Free();
end;

{ --- visibility: many producers, many consumers ----------------------------- }

procedure StressProducer(Arg: Pointer);
var
  I: Int32;
begin
  I := Int32(Arg);
  GPayA[I] := I + 1;
  GPayB[I] := I + 2;
  FiberYield();
  GWd[I].SetResult(I);
end;

procedure StressConsumer(Arg: Pointer);
var
  I, V: Int32;
begin
  for I := 0 to NP - 1 do
  begin
    try
      V := GWd[I].Get();
      if (V = I) and (GPayA[I] = I + 1) and (GPayB[I] = I + 2) then
        _AtomicAddInt32(@GOk, 1)
      else
        _AtomicAddInt32(@GBad, 1);
    except
      on E: Exception do
        _AtomicAddInt32(@GBad, 1);
    end;
  end;
  _AtomicAddInt32(@GWdFinished, 1);
end;

procedure TPromiseTests.TestCompletion_VisibleToManyProducersAndConsumers;
var
  I: Int32;
begin
  for I := 0 to NP - 1 do
    GWd[I] := TPromise<Int32>.Create();
  GWdCount := NP;
  GOk := 0;
  GBad := 0;
  ResetWatchdog(NC);
  for I := 0 to NP - 1 do
    SpawnFiber(@StressProducer, Pointer(I));
  for I := 0 to NC - 1 do
    SpawnFiber(@StressConsumer, nil);
  SpawnFiber(@WatchdogFiber, nil);
  RunSchedulerMC(4);
  AssertEquals('watchdog did not fire', 0, GWdFired);
  AssertEquals('no consumer saw a wrong value or a missing write', 0, GBad);
  AssertEquals('every consumer saw every value and its writes', NC * NP, GOk);
  for I := 0 to NP - 1 do
    GWd[I].Free();
end;

{ --- a cancelled waiter leaves the promise usable --------------------------- }

procedure CancelVictimConsumer(Arg: Pointer);
var
  V: Int32;
begin
  try
    V := GP.Get();
    GRes2 := 1000;        { not reached: the waiter is cancelled }
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GRes, 1);
  end;
  _AtomicAddInt32(@GWdFinished, 1);
end;

procedure LateConsumer(Arg: Pointer);
var
  V: Int32;
begin
  try
    V := GP.Get();
    GRes2 := V;
  except
    on E: Exception do
      GRes2 := -1;
  end;
  _AtomicAddInt32(@GWdFinished, 1);
end;

{ Cancels the first waiter while it is parked, then completes the promise.
  The second waiter must still receive the value. }
procedure CancelDriver(Arg: Pointer);
begin
  FiberSleep(10);
  FiberCancel(GVictim);
  FiberSleep(10);
  GP.SetResult(77);
end;

procedure TPromiseTests.TestGet_CancelledWaiterLeavesPromiseUsable;
var
  V: Int32;
begin
  GP := TPromise<Int32>.Create();
  GWdCount := 1;
  GWd[0] := GP;
  GRes := 0;
  GRes2 := 0;
  ResetWatchdog(2);
  GVictim := SpawnFiber(@CancelVictimConsumer, nil);
  SpawnFiber(@LateConsumer, nil);
  SpawnFiber(@CancelDriver, nil);
  SpawnFiber(@WatchdogFiber, nil);
  RunSchedulerMC(4);
  AssertEquals('watchdog did not fire', 0, GWdFired);
  AssertEquals('cancelled waiter raised EFiberCancelled once', 1, GRes);
  AssertEquals('the other waiter got the value', 77, GRes2);
  V := GP.Get();
  AssertEquals('a later Get returns the value', 77, V);
  GP.Free();
end;

initialization
  RegisterTest(TPromiseTests);

end.
