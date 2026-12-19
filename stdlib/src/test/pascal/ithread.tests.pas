{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for IThread, CurrentThread and DetachCurrentThread (async.thread,
  card C1).

  Fibre handles run under the default pool's single-worker scheduler
  (RunScheduler on the test thread) or on a private own-threads pool when the
  test thread itself must block in WaitFor.  Dedicated handles are OS threads
  made through NewDedicatedThread; a root context is the context of such a
  thread (CurrentThread inside it).  Assertions rest on flags and counters,
  never on timing.

  NATIVE BACKEND ONLY.  Self-registers via the initialization section. }

unit IThread.Tests;

interface

uses
  blaise.testing, SysUtils, async.fibers, async.wait, async.errors,
  async.thread;

type
  TIThreadTests = class(TTestCase)
  published
    procedure TestMainHandleStable;
    procedure TestFibreHandleDiffersAndIsStable;
    procedure TestTerminateParkedFibre;
    procedure TestWaitForFromFibre;
    procedure TestWaitForFromRootContext;
    procedure TestWaitForFromDedicatedContext;
    procedure TestTerminateDedicatedWakesOsWait;
    procedure TestRootHandleWaitForAndDetach;
    procedure TestSelfJoinRaises;
    procedure TestFreeOnTerminateAfterStartRaises;
    procedure TestBindUnbindForeignHandleRaises;
  end;

implementation

uses
  runtime.atomic, runtime.thread;

var
  GQ: TWaitQueue;
  GH1, GH2, GH3: IThread;
  GFlag: Int32;
  GFlag2: Int32;
  GCount: Int32;
  GTarget: IThread;

{ Both spins are bounded (10 s) so a stalled peer fails the test instead of
  hanging the run; the result says whether the condition was reached. }
function SpinUntilCount(AQ: TWaitQueue; AN: Int): Boolean;
var
  Deadline: Int64;
begin
  Deadline := MonotonicNowNs() + Int64(10000000000);
  while (AQ.Count() < AN) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  Result := AQ.Count() >= AN;
end;

function SpinUntilFlag(AFlag: Pointer): Boolean;
var
  Deadline: Int64;
begin
  Deadline := MonotonicNowNs() + Int64(10000000000);
  while (_AtomicAddInt32(AFlag, 0) = 0) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  Result := _AtomicAddInt32(AFlag, 0) <> 0;
end;

{ --- main thread -------------------------------------------------------------- }

procedure TIThreadTests.TestMainHandleStable;
var
  A, B: IThread;
begin
  A := CurrentThread();
  B := CurrentThread();
  AssertTrue('the same handle on every call', A = B);
  AssertTrue('a root handle is running', not A.Finished);
  AssertTrue('and not terminated', not A.Terminated);
end;

{ --- CurrentThread inside a fibre --------------------------------------------- }

procedure HandleFibre(Arg: Pointer);
begin
  GH1 := CurrentThread();
  GH2 := CurrentThread();
end;

procedure TIThreadTests.TestFibreHandleDiffersAndIsStable;
var
  Main: IThread;
begin
  GH1 := nil;
  GH2 := nil;
  Main := CurrentThread();
  SpawnFiber(@HandleFibre, nil);
  RunScheduler();
  ResetScheduler();
  AssertTrue('the fibre saw a handle', GH1 <> nil);
  AssertTrue('stable inside the fibre', GH1 = GH2);
  AssertTrue('differs from the main thread''s', GH1 <> Main);
  AssertTrue('the main handle is unchanged', Main = CurrentThread());
  GH1 := nil;
  GH2 := nil;
end;

{ --- Terminate on a parked fibre ---------------------------------------------- }

procedure ParkedBody(Arg: Pointer);
begin
  try
    GQ.Wait(-1);
    _AtomicAddInt32(@GFlag, 100);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GCount, 1);
  end;
  { delivered once: a later wait does not raise again (here: a poll) }
  if GQ.Wait(0) = wrTimedOut then
    _AtomicAddInt32(@GFlag, 1);
end;

procedure TerminatorBody(Arg: Pointer);
begin
  SpinUntilCount(GQ, 1);
  GH1.Terminate();
end;

procedure TIThreadTests.TestTerminateParkedFibre;
begin
  GFlag := 0;
  GCount := 0;
  GQ := TWaitQueue.Create();
  GH1 := NewFiberThread(@ParkedBody, nil, nil);
  AssertTrue('not terminated yet', not GH1.Terminated);
  GH1.Start();
  SpawnFiber(@TerminatorBody, nil);
  RunScheduler();
  ResetScheduler();
  AssertEquals('EFiberCancelled raised once', 1, GCount);
  AssertEquals('the later wait ran normally', 1, GFlag);
  AssertTrue('finished', GH1.Finished);
  AssertTrue('terminated', GH1.Terminated);
  GH1 := nil;
  GQ.Free();
end;

{ --- WaitFor from a fibre ------------------------------------------------------ }

procedure TargetFibreBody(Arg: Pointer);
begin
  GQ.Wait(-1);
end;

procedure JoinerFibreBody(Arg: Pointer);
begin
  GH1.WaitFor();
  if GH1.Finished then
    _AtomicAddInt32(@GFlag, 1);
end;

procedure WakerFibreBody(Arg: Pointer);
begin
  SpinUntilCount(GQ, 1);
  GQ.WakeOne();
end;

procedure TIThreadTests.TestWaitForFromFibre;
begin
  GFlag := 0;
  GQ := TWaitQueue.Create();
  GH1 := NewFiberThread(@TargetFibreBody, nil, nil);
  GH1.Start();
  SpawnFiber(@JoinerFibreBody, nil);
  SpawnFiber(@WakerFibreBody, nil);
  RunScheduler();
  ResetScheduler();
  AssertEquals('the joiner saw the target finished', 1, GFlag);
  GH1 := nil;
  GQ.Free();
end;

{ --- WaitFor from the root context of the test thread ---------------------------- }

procedure SleepyBody(Arg: Pointer);
begin
  FiberSleep(20);
  _AtomicAddInt32(@GFlag, 1);
end;

procedure TIThreadTests.TestWaitForFromRootContext;
var
  P: TSchedPool;
begin
  GFlag := 0;
  P := TSchedPool.Create();
  P.Start(2, True);
  GH1 := NewFiberThread(@SleepyBody, nil, P);
  GH1.Start();
  GH1.WaitFor();
  AssertTrue('finished after WaitFor', GH1.Finished);
  AssertEquals('the workload ran', 1, GFlag);
  GH1.WaitFor();
  GH1 := nil;
  P.Shutdown();
end;

{ --- WaitFor from a dedicated context -------------------------------------------- }

procedure DedicatedJoiner(Arg: Pointer);
begin
  GTarget.WaitFor();
  if GTarget.Finished then
    _AtomicAddInt32(@GFlag, 1);
  _AtomicAddInt32(@GFlag2, 1);
end;

procedure TIThreadTests.TestWaitForFromDedicatedContext;
var
  P: TSchedPool;
begin
  GFlag := 0;
  GFlag2 := 0;
  P := TSchedPool.Create();
  P.Start(2, True);
  try
    GTarget := NewFiberThread(@SleepyBody, nil, P);
    GH2 := NewDedicatedThread(@DedicatedJoiner, nil);
    GTarget.Start();
    GH2.Start();
    GH2.WaitFor();
    AssertTrue('the dedicated thread finished', GH2.Finished);
    AssertEquals('the joiner ran to the end', 1, GFlag2);
    AssertEquals('the joiner saw the target finished and the workload ran',
      2, GFlag);
  finally
    GTarget := nil;
    GH2 := nil;
    P.Shutdown();
  end;
end;

{ --- Terminate interrupts a dedicated context's OS wait --------------------------- }

procedure DedicatedParked(Arg: Pointer);
begin
  try
    GQ.Wait(-1);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GCount, 1);
  end;
  if GQ.Wait(1) = wrTimedOut then
    _AtomicAddInt32(@GFlag, 1);
end;

procedure TIThreadTests.TestTerminateDedicatedWakesOsWait;
var
  Parked: Boolean;
begin
  GFlag := 0;
  GCount := 0;
  GQ := TWaitQueue.Create();
  GH1 := NewDedicatedThread(@DedicatedParked, nil);
  GH1.Start();
  Parked := SpinUntilCount(GQ, 1);
  GH1.Terminate();
  GH1.WaitFor();
  AssertTrue('dedicated thread parked within 10 s', Parked);
  AssertEquals('EFiberCancelled raised once in the OS wait', 1, GCount);
  AssertEquals('the later wait ran normally', 1, GFlag);
  AssertTrue('terminated', GH1.Terminated);
  GH1 := nil;
  GQ.Free();
end;

{ --- a root handle: WaitFor, detach, fresh context -------------------------------- }

procedure RootBody(Arg: Pointer);
var
  A, B: IThread;
begin
  A := CurrentThread();
  GH1 := A;
  _AtomicAddInt32(@GFlag, 1);
  SpinUntilFlag(@GFlag2);
  DetachCurrentThread();
  B := CurrentThread();
  if A <> B then
    _AtomicAddInt32(@GCount, 1);
  if A.Finished then
    _AtomicAddInt32(@GCount, 10);
  if not B.Finished then
    _AtomicAddInt32(@GCount, 100);
  GH3 := B;
end;

procedure TIThreadTests.TestRootHandleWaitForAndDetach;
var
  D: Int64;
  R: IThread;
begin
  GFlag := 0;
  GFlag2 := 0;
  GCount := 0;
  GH1 := nil;
  GH3 := nil;
  { a plain pthread: its context is a root context, not a dedicated handle }
  D := 0;
  pthread_create(@D, nil, Pointer(@RootBody), nil);
  AssertTrue('root thread published its handle within 10 s', SpinUntilFlag(@GFlag));
  R := GH1;
  AssertTrue('the dedicated thread has a handle', R <> nil);
  AssertTrue('the root handle is not finished', not R.Finished);
  AssertTrue('it is not the test thread''s', R <> CurrentThread());
  _AtomicAddInt32(@GFlag2, 1);
  R.WaitFor();
  AssertTrue('the root handle finished at detach', R.Finished);
  pthread_join(D, nil);
  AssertEquals('a fresh root context after detach (differs, old finished, new running)',
    111, GCount);
  AssertTrue('the fresh handle is the thread''s new root', GH3 <> R);
  GH1 := nil;
  GH3 := nil;
  R := nil;
end;

{ --- self-join ---------------------------------------------------------------------- }

procedure SelfJoinFibre(Arg: Pointer);
begin
  try
    CurrentThread().WaitFor();
  except
    on E: EThreadError do
      _AtomicAddInt32(@GFlag, 1);
  end;
end;

procedure TIThreadTests.TestSelfJoinRaises;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    CurrentThread().WaitFor();
  except
    on E: EThreadError do
      Raised := True;
  end;
  AssertTrue('a root context joining itself raises', Raised);
  GFlag := 0;
  SpawnFiber(@SelfJoinFibre, nil);
  RunScheduler();
  ResetScheduler();
  AssertEquals('a fibre joining itself raises', 1, GFlag);
end;

{ --- FreeOnTerminate ---------------------------------------------------------------- }

procedure NoopBody(Arg: Pointer);
begin
  _AtomicAddInt32(@GFlag, 1);
end;

procedure TIThreadTests.TestFreeOnTerminateAfterStartRaises;
var
  H: IThread;
  Raised: Boolean;
begin
  GFlag := 0;
  H := NewFiberThread(@NoopBody, nil, nil);
  H.FreeOnTerminate := True;
  AssertTrue('settable before start', H.FreeOnTerminate);
  H.Start();
  Raised := False;
  try
    H.FreeOnTerminate := False;
  except
    on E: EThreadError do
      Raised := True;
  end;
  AssertTrue('raises once started', Raised);
  AssertTrue('and is unchanged', H.FreeOnTerminate);
  RunScheduler();
  ResetScheduler();
  AssertEquals('the workload ran', 1, GFlag);
  AssertTrue('finished', H.Finished);
  Raised := False;
  try
    CurrentThread().FreeOnTerminate := True;
  except
    on E: EThreadError do
      Raised := True;
  end;
  AssertTrue('a root context is always started', Raised);
end;

{ --- Bind and Unbind ------------------------------------------------------------------ }

procedure TIThreadTests.TestBindUnbindForeignHandleRaises;
var
  H: IThread;
  N: Int;
begin
  { Card B5 wired Bind and Unbind (they raised ENotImplemented before).  A
    handle that is not the caller's own raises EThreadError; the wiring for
    the caller's own handle is tested in bind.tests. }
  N := 0;
  H := NewFiberThread(@NoopBody, nil, nil);
  try
    H.Bind();
  except
    on E: EThreadError do
      N := N + 1;
  end;
  try
    H.Unbind();
  except
    on E: EThreadError do
      N := N + 1;
  end;
  CurrentThread().Bind();
  CurrentThread().Unbind();
  AssertEquals('a foreign handle raises EThreadError', 2, N);
end;

initialization
  RegisterTest(TIThreadTests);

end.
