{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Blocked-thread detection on shared pools (card B4).

  OWNER: card B4.  Self-registers via the initialization section.

  Every wait here is bounded: the OS waiter has a deadline, the waker loop an
  iteration cap, and the own-threads drain a 15 s deadline.  A failed
  expectation fails; it never hangs.  The raise and release modes are each
  forced through SetSharedWorkerRaises and restored afterwards, so the tests
  pass in both kinds of build.  Wait results are compared as ordinals: both
  async.wait and classes declare a TWaitResult. }

unit SharedWorker.Tests;

interface

uses
  blaise.testing, SysUtils, runtime.atomic, runtime.thread, classes,
  async.fibers, async.wait, async.errors;

type
  TJoinProbeThread = class(TThread)
  private
    FExpectedBlockCount: Int64;
  protected
    procedure Execute; override;
  public
    constructor Create(AExpectedBlockCount: Int64);
  end;

  TSharedWorkerTests = class(TTestCase)
  published
    procedure TestDedicatedThreadNotMarked;
    procedure TestCallerMarkedInRunScheduler;
    procedure TestCallerMarkedInFiberPoolRun;
    procedure TestOsWaitOnSharedWorkerRaises;
    procedure TestOsWaitReleaseCountsAndProceeds;
    procedure TestRunSchedulerReleaseCountsAndRaiseRaises;
    procedure TestNestedRunRestoresMark;
    procedure TestOwnThreadsWorkersMarked;
    procedure TestEventWaitOnMarkedThread;
    procedure TestThreadWaitOnMarkedThread;
  end;

implementation

var
  GShared: Boolean;          { probe result of the last fibre }
  GFibreShared: Boolean;
  GDedicatedShared: Boolean;
  GRaised: Boolean;
  GWantRaise: Boolean;       { mode a fibre forces before its OS wait }
  GQ: TWaitQueue;
  GWakeDone: Int32;
  GNested: TSchedPool;
  GNestedShared: Boolean;
  GOuterAfterNested: Boolean;
  GOwnMarked: Int32;
  GOwnUnmarked: Int32;

constructor TJoinProbeThread.Create(AExpectedBlockCount: Int64);
begin
  inherited Create(False);
  FExpectedBlockCount := AExpectedBlockCount;
end;

procedure TJoinProbeThread.Execute;
var
  I: Int;
begin
  for I := 1 to 5000 do
  begin
    if Terminated or (SharedWorkerBlockCount() >= FExpectedBlockCount) then
      Exit;
    Sleep(1);
  end;
end;

{ Records whether the thread running this fibre is marked. }
procedure ProbeFibre(AArg: Pointer);
begin
  GShared := IsSharedWorkerThread();
end;

{ A dedicated OS thread: never marked, whatever its creator is. }
procedure DedicatedBody(AArg: Pointer);
begin
  GDedicatedShared := IsSharedWorkerThread();
end;

{ Runs on a marked worker: starts a dedicated thread and checks both sides. }
procedure FibreSpawnsThread(AArg: Pointer);
var
  T: Int64;
begin
  GDedicatedShared := True;
  T := 0;
  pthread_create(@T, nil, Pointer(@DedicatedBody), nil);
  pthread_join(T, nil);
  GFibreShared := IsSharedWorkerThread();
end;

{ An OS-context wait (a TWaiter with no fibre task) on a marked worker.  The
  fibre forces the mode it is told (GWantRaise) after the run has begun, since
  a single-worker run sets the mode from the build when it starts. }
procedure OsWaitFibre(AArg: Pointer);
var
  W: TWaiter;
begin
  SetSharedWorkerRaises(GWantRaise);
  GRaised := False;
  try
    W := TWaiter.Create(GQ, nil, nil);
    W.Wait(10);
  except
    on E: EBlockingWaitError do
      GRaised := True;
  end;
end;

{ Waker thread: wait (bounded) for the OS waiter to enqueue, then wake it. }
procedure WakerBody(AArg: Pointer);
var
  I: Int32;
begin
  I := 0;
  while (GQ.Count() = 0) and (I < 5000) do
  begin
    FiberSleep(1);
    I := I + 1;
  end;
  if GQ.WakeOne() then
    GWakeDone := 1;
end;

{ Nested run on a second pool, started from a fibre of the outer run. }
procedure NestedProbe(AArg: Pointer);
begin
  GNestedShared := IsSharedWorkerThread();
end;

procedure NestedOuterFibre(AArg: Pointer);
begin
  GNested := TSchedPool.Create();
  GNested.Start(1, False);
  GNested.Spawn(@NestedProbe, nil, 0);
  GNested.Run();
  GNested.Shutdown();
  GNested := nil;
  GOuterAfterNested := IsSharedWorkerThread();
end;

{ Own-threads workers: count marked and unmarked probes. }
procedure OwnProbe(AArg: Pointer);
begin
  if IsSharedWorkerThread() then
    _AtomicAddInt32(@GOwnMarked, 1)
  else
    _AtomicAddInt32(@GOwnUnmarked, 1);
end;

procedure TSharedWorkerTests.TestDedicatedThreadNotMarked;
begin
  GDedicatedShared := True;
  GFibreShared := False;
  SpawnFiber(@FibreSpawnsThread, nil);
  RunScheduler();
  ResetScheduler();
  AssertFalse('dedicated thread is never marked', GDedicatedShared);
  AssertTrue('the fibre thread is marked during the run', GFibreShared);
  AssertFalse('main thread not marked outside a run', IsSharedWorkerThread());
end;

procedure TSharedWorkerTests.TestCallerMarkedInRunScheduler;
begin
  GShared := False;
  SpawnFiber(@ProbeFibre, nil);
  RunScheduler();
  ResetScheduler();
  AssertTrue('calling thread marked inside RunScheduler', GShared);
  AssertFalse('mark cleared after RunScheduler', IsSharedWorkerThread());
end;

procedure TSharedWorkerTests.TestCallerMarkedInFiberPoolRun;
begin
  { One worker: worker 0 is the calling thread, so every fibre runs on it. }
  GShared := False;
  FiberPoolStart(1);
  SpawnFiber(@ProbeFibre, nil);
  FiberPoolRun();
  FiberPoolShutdown();
  AssertTrue('calling thread is worker 0 and marked', GShared);
  AssertFalse('mark cleared after the batch', IsSharedWorkerThread());
end;

procedure TSharedWorkerTests.TestOsWaitOnSharedWorkerRaises;
var
  Saved: Boolean;
  QCount: Int;
begin
  Saved := SharedWorkerRaises();
  GWantRaise := True;
  GQ := TWaitQueue.Create();
  GRaised := False;
  try
    SpawnFiber(@OsWaitFibre, nil);
    RunScheduler();
    ResetScheduler();
  finally
    SetSharedWorkerRaises(Saved);
  end;
  QCount := GQ.Count();
  GQ.Free();
  AssertTrue('OS wait on a shared worker raises', GRaised);
  AssertEquals('refused wait left the queue empty', 0, QCount);
end;

procedure TSharedWorkerTests.TestOsWaitReleaseCountsAndProceeds;
var
  Saved: Boolean;
  Before, After: Int64;
  R: Int32;
  T: Int64;
begin
  Saved := SharedWorkerRaises();
  SetSharedWorkerRaises(False);
  GQ := TWaitQueue.Create();
  GWakeDone := 0;
  Before := SharedWorkerBlockCount();
  T := 0;
  SetSharedWorkerThread(True);
  try
    pthread_create(@T, nil, Pointer(@WakerBody), nil);
    R := Ord(GQ.Wait(5000));
    pthread_join(T, nil);
  finally
    SetSharedWorkerThread(False);
    SetSharedWorkerRaises(Saved);
  end;
  After := SharedWorkerBlockCount();
  GQ.Free();
  AssertEquals('release mode: the wait proceeds and is woken',
    Ord(wrWoken), R);
  AssertEquals('the waker reported a waiter', 1, Int(GWakeDone));
  AssertEquals('release mode: one blocking wait counted',
    Int(Before + 1), Int(After));
end;

{ A single-worker RunScheduler captures the build mode itself.  Inside the run
  a fibre forces the mode it is told, then waits on the OS: release counts and
  proceeds, raise mode raises. }
procedure TSharedWorkerTests.TestRunSchedulerReleaseCountsAndRaiseRaises;
var
  Saved: Boolean;
  Before, After: Int64;
begin
  Saved := SharedWorkerRaises();
  GQ := TWaitQueue.Create();

  GWantRaise := False;
  GRaised := True;
  Before := SharedWorkerBlockCount();
  SpawnFiber(@OsWaitFibre, nil);
  RunScheduler();
  ResetScheduler();
  After := SharedWorkerBlockCount();
  AssertFalse('RunScheduler, release mode: the wait proceeds, no raise', GRaised);
  AssertEquals('RunScheduler, release mode: one wait counted',
    Int(Before + 1), Int(After));

  GWantRaise := True;
  GRaised := False;
  Before := SharedWorkerBlockCount();
  SpawnFiber(@OsWaitFibre, nil);
  RunScheduler();
  ResetScheduler();
  After := SharedWorkerBlockCount();
  AssertTrue('RunScheduler, raise mode: the wait raises', GRaised);
  AssertEquals('RunScheduler, raise mode: nothing counted',
    Int(Before), Int(After));

  SetSharedWorkerRaises(Saved);
  GQ.Free();
end;

procedure TSharedWorkerTests.TestNestedRunRestoresMark;
begin
  GNestedShared := False;
  GOuterAfterNested := False;
  SpawnFiber(@NestedOuterFibre, nil);
  RunScheduler();
  ResetScheduler();
  AssertTrue('nested pool worker is marked', GNestedShared);
  AssertTrue('outer mark restored after the nested run', GOuterAfterNested);
  AssertFalse('mark cleared after the outer run', IsSharedWorkerThread());
end;

procedure TSharedWorkerTests.TestOwnThreadsWorkersMarked;
var
  Pool: TSchedPool;
  I: Int;
  Deadline: Int64;
begin
  GOwnMarked := 0;
  GOwnUnmarked := 0;
  Pool := TSchedPool.Create();
  Pool.Start(2, True);
  for I := 1 to 4 do
    Pool.Spawn(@OwnProbe, nil, 0);
  Deadline := MonotonicNowNs() + Int64(15000000000);
  while (Pool.LiveCount() > 0) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  AssertEquals('every own-threads probe finished', 0, Pool.LiveCount());
  Pool.Shutdown();
  Pool := nil;
  AssertEquals('own-threads workers are marked', 4, Int(GOwnMarked));
  AssertEquals('no own-threads probe was unmarked', 0, Int(GOwnUnmarked));
end;

{ TEvent.WaitFor is an OS-thread block outside the wait queue: on a marked
  thread it raises in raise mode and counts in release mode; on an unmarked
  thread it is unchanged. }
procedure TSharedWorkerTests.TestEventWaitOnMarkedThread;
var
  E: TEvent;
  Saved, Raised: Boolean;
  Before, After, Before2, After2: Int64;
  Code: Int32;
begin
  Saved := SharedWorkerRaises();
  E := TEvent.Create(False, False);
  Raised := False;
  Code := -1;
  Before := 0;
  After := 0;
  SetSharedWorkerThread(True);
  try
    SetSharedWorkerRaises(True);
    try
      E.WaitFor(10);
    except
      on X: EBlockingWaitError do
        Raised := True;
    end;
    SetSharedWorkerRaises(False);
    Before := SharedWorkerBlockCount();
    Code := Ord(E.WaitFor(10));
    After := SharedWorkerBlockCount();
  finally
    SetSharedWorkerThread(False);
    SetSharedWorkerRaises(Saved);
  end;
  AssertTrue('TEvent.WaitFor on a marked thread raises (raise mode)', Raised);
  AssertEquals('release mode: TEvent wait times out', Ord(wrTimeout), Code);
  AssertEquals('release mode: one TEvent wait counted',
    Int(Before + 1), Int(After));

  Before2 := SharedWorkerBlockCount();
  Code := Ord(E.WaitFor(10));
  After2 := SharedWorkerBlockCount();
  AssertEquals('unmarked TEvent wait times out unchanged', Ord(wrTimeout), Code);
  AssertEquals('unmarked TEvent wait is not counted', Int(Before2), Int(After2));
  E.Free();
end;

{ TThread.WaitFor (the join) on a marked thread: raise in raise mode, count and
  join in release mode. The thread waits until the release-side wait counts. }
procedure TSharedWorkerTests.TestThreadWaitOnMarkedThread;
var
  T: TJoinProbeThread;
  Saved, Raised: Boolean;
  Before, After: Int64;
begin
  Saved := SharedWorkerRaises();
  Before := SharedWorkerBlockCount();
  T := TJoinProbeThread.Create(Before + 1);
  Raised := False;
  After := 0;
  SetSharedWorkerThread(True);
  try
    SetSharedWorkerRaises(True);
    try
      T.WaitFor();
    except
      on X: EBlockingWaitError do
        Raised := True;
    end;
    SetSharedWorkerRaises(False);
    T.WaitFor();
    After := SharedWorkerBlockCount();
  finally
    SetSharedWorkerThread(False);
    SetSharedWorkerRaises(Saved);
  end;
  AssertTrue('TThread.WaitFor on a marked thread raises (raise mode)', Raised);
  AssertEquals('release mode: TThread join counted', Int(Before + 1), Int(After));
  T := nil;
end;

initialization
  RegisterTest(TSharedWorkerTests);

end.
