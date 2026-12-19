{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for the TTaskGroup nursery (async.sync,
  docs/async-networking-design.adoc, [#scheduler-cancellation]): structured
  concurrency where child lifetimes are tied to the group's scope — Wait joins
  all children, the first failure cancels the siblings, a deadline cancels
  stragglers and cancels them again at each later expiry (card B7), a Wait
  timeout does the same without a deadline, a group with neither waits without
  limit, a NonCancellable block is not cut short by a second delivery, and Free
  leaks nothing.

  NATIVE BACKEND ONLY.  Self-registers via the initialization section. }

unit TaskGroup.Tests;

interface

uses
  blaise.testing, SysUtils, async.fibers, async.sync;

type
  TTaskGroupTests = class(TTestCase)
  published
    procedure TestGroup_AllChildrenRunAndJoin;
    procedure TestGroup_FirstFailureCancelsSiblings;
    procedure TestGroup_DeadlineCancelsStragglers;
    procedure TestGroup_SecondDeliveryStopsSwallowingChild;
    procedure TestGroup_WaitTimeoutRecancelsWithoutDeadline;
    procedure TestGroup_NoDeadlineNoTimeoutWaitsWithoutLimit;
    procedure TestGroup_NonCancellableNotStoppedBySecondDelivery;
    procedure TestFiberCancelAgain_DeliversAgainOnce;
    { Free returned while cancelled children still ran, on a group and on
      locals that had gone }
    procedure TestGroup_FreeWaitsForStragglers;
    procedure TestGroup_SpawnAfterCancelIsCancelled;
    { GH #280: the last child and the deadline watchdog used the group after
      the fiber waiting for it had freed it }
    procedure TestGroup_ManyShortGroupsWithDeadline;
  end;

implementation

uses
  runtime.atomic;

var
  GTgRan: Int;          { children that completed their work }
  GTgCancelled: Int;    { children that observed cancellation }
  GTgResult: Int;       { 1 if Wait returned success, 0 failure, -1 unset }

{ --- all children run and join -------------------------------------------- }

procedure TgChildWorker(Arg: Pointer);
begin
  FiberSleep((Int32(Arg) mod 4) + 1);
  _AtomicAddInt32(@GTgRan, 1);
end;

procedure TgAllRunnerWorker(Arg: Pointer);
var
  G: TTaskGroup;
  I: Int;
begin
  G := TTaskGroup.Create(0);          { no deadline }
  try
    for I := 0 to 49 do
      G.Spawn(@TgChildWorker, Pointer(I));
    if G.Wait() then
      GTgResult := 1
    else
      GTgResult := 0;
  finally
    G.Free();
  end;
end;

procedure TTaskGroupTests.TestGroup_AllChildrenRunAndJoin;
begin
  GTgRan := 0;
  GTgResult := -1;
  SpawnFiber(@TgAllRunnerWorker, nil);
  RunSchedulerMC(4);
  AssertEquals('every child ran to completion', 50, GTgRan);
  AssertEquals('Wait reported success', 1, GTgResult);
end;

{ --- first failure cancels siblings --------------------------------------- }

procedure TgFailingChild(Arg: Pointer);
begin
  FiberSleep(2);
  raise Exception.Create('child blew up');
end;

procedure TgLongChild(Arg: Pointer);
begin
  try
    FiberSleep(10000);              { would run for 10 s if not cancelled }
    _AtomicAddInt32(@GTgRan, 1);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GTgCancelled, 1);
  end;
end;

procedure TgFailRunnerWorker(Arg: Pointer);
var
  G: TTaskGroup;
  I: Int;
begin
  G := TTaskGroup.Create(0);
  try
    for I := 0 to 7 do
      G.Spawn(@TgLongChild, nil);
    G.Spawn(@TgFailingChild, nil);
    if G.Wait() then
      GTgResult := 1
    else
      GTgResult := 0;
  finally
    G.Free();
  end;
end;

procedure TTaskGroupTests.TestGroup_FirstFailureCancelsSiblings;
var
  Started, Elapsed: Int64;
begin
  GTgRan := 0;
  GTgCancelled := 0;
  GTgResult := -1;
  Started := MonotonicNowNs();
  SpawnFiber(@TgFailRunnerWorker, nil);
  RunSchedulerMC(4);
  Elapsed := MonotonicNowNs() - Started;
  AssertEquals('Wait reported failure', 0, GTgResult);
  AssertEquals('no long child ran to completion', 0, GTgRan);
  AssertEquals('all eight siblings were cancelled', 8, GTgCancelled);
  AssertTrue('siblings did not wait out their 10 s sleep',
    Elapsed < Int64(5000000000));
end;

{ --- deadline cancels stragglers ------------------------------------------ }

procedure TgSlowChild(Arg: Pointer);
begin
  try
    FiberSleep(10000);              { far longer than the group deadline }
    _AtomicAddInt32(@GTgRan, 1);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GTgCancelled, 1);
  end;
end;

procedure TgDeadlineRunnerWorker(Arg: Pointer);
var
  G: TTaskGroup;
  I: Int;
begin
  G := TTaskGroup.Create(20);         { 20 ms deadline }
  try
    for I := 0 to 5 do
      G.Spawn(@TgSlowChild, nil);
    if G.Wait() then
      GTgResult := 1
    else
      GTgResult := 0;
  finally
    G.Free();
  end;
end;

procedure TTaskGroupTests.TestGroup_DeadlineCancelsStragglers;
var
  Started, Elapsed: Int64;
begin
  GTgRan := 0;
  GTgCancelled := 0;
  GTgResult := -1;
  Started := MonotonicNowNs();
  SpawnFiber(@TgDeadlineRunnerWorker, nil);
  RunSchedulerMC(4);
  Elapsed := MonotonicNowNs() - Started;
  AssertEquals('Wait reported deadline failure', 0, GTgResult);
  AssertEquals('no slow child completed', 0, GTgRan);
  AssertEquals('all stragglers cancelled at the deadline', 6, GTgCancelled);
  AssertTrue('the deadline fired well before the 10 s sleeps',
    Elapsed < Int64(5000000000));
end;

{ --- second delivery ------------------------------------------------------ }

var
  GTgRelease: Int;      { set by a watchdog fibre outside the group }
  GTgAfterBlock: Int;   { set once a NonCancellable block has finished }

{ Swallows the first EFiberCancelled and waits again; a second delivery
  must stop the second wait.  Each wait is bounded to 10 s so a broken
  implementation makes the test fail, not hang. }
procedure TgSwallowChild(Arg: Pointer);
begin
  try
    FiberSleep(10000);
    _AtomicAddInt32(@GTgRan, 1);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GTgCancelled, 1);
  end;
  try
    FiberSleep(10000);
    _AtomicAddInt32(@GTgRan, 1);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GTgCancelled, 1);
  end;
end;

procedure TgSwallowDeadlineRunner(Arg: Pointer);
var
  G: TTaskGroup;
begin
  G := TTaskGroup.Create(20);         { 20 ms deadline: delivery 1, then 2 }
  try
    G.Spawn(@TgSwallowChild, nil);
    if G.Wait() then
      GTgResult := 1
    else
      GTgResult := 0;
  finally
    G.Free();
  end;
end;

procedure TTaskGroupTests.TestGroup_SecondDeliveryStopsSwallowingChild;
var
  Started, Elapsed: Int64;
begin
  GTgRan := 0;
  GTgCancelled := 0;
  GTgResult := -1;
  Started := MonotonicNowNs();
  SpawnFiber(@TgSwallowDeadlineRunner, nil);
  RunSchedulerMC(4);
  Elapsed := MonotonicNowNs() - Started;
  AssertEquals('Wait reported deadline failure', 0, GTgResult);
  AssertEquals('the swallowing child was delivered twice', 2, GTgCancelled);
  AssertEquals('the second wait was never run to its end', 0, GTgRan);
  AssertTrue('the second delivery came at the deadline, not after 10 s',
    Elapsed < Int64(5000000000));
end;

procedure TgSwallowTimeoutRunner(Arg: Pointer);
var
  G: TTaskGroup;
begin
  G := TTaskGroup.Create(0);         { no deadline: the Wait timeout drives it }
  try
    G.Spawn(@TgSwallowChild, nil);
    if G.Wait(20) then
      GTgResult := 1
    else
      GTgResult := 0;
  finally
    G.Free();
  end;
end;

procedure TTaskGroupTests.TestGroup_WaitTimeoutRecancelsWithoutDeadline;
var
  Started, Elapsed: Int64;
begin
  GTgRan := 0;
  GTgCancelled := 0;
  GTgResult := -1;
  Started := MonotonicNowNs();
  SpawnFiber(@TgSwallowTimeoutRunner, nil);
  RunSchedulerMC(4);
  Elapsed := MonotonicNowNs() - Started;
  AssertEquals('Wait reported success: a timeout does not fail the group', 1, GTgResult);
  AssertEquals('the swallowing child was delivered twice', 2, GTgCancelled);
  AssertEquals('the second wait was never run to its end', 0, GTgRan);
  AssertTrue('the second delivery came at the timeout, not after 10 s',
    Elapsed < Int64(5000000000));
end;

{ --- no deadline and no timeout: waits without limit ---------------------- }

{ Waits until the watchdog releases it.  Bounded to 2000 polls of 5 ms, so a
  broken group cannot hang the suite. }
procedure TgReleasedChild(Arg: Pointer);
var
  N: Int;
begin
  N := 0;
  try
    while (GTgRelease = 0) and (N < 2000) do
    begin
      FiberSleep(5);
      N := N + 1;
    end;
    _AtomicAddInt32(@GTgRan, 1);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GTgCancelled, 1);
  end;
end;

{ Outside the group: releases the child after 100 ms. }
procedure TgReleaseWatchdog(Arg: Pointer);
begin
  FiberSleep(100);
  _AtomicAddInt32(@GTgRelease, 1);
end;

procedure TgNoLimitRunner(Arg: Pointer);
var
  G: TTaskGroup;
begin
  G := TTaskGroup.Create(0);         { neither a deadline nor a timeout }
  try
    G.Spawn(@TgReleasedChild, nil);
    if G.Wait() then
      GTgResult := 1
    else
      GTgResult := 0;
  finally
    G.Free();
  end;
end;

procedure TTaskGroupTests.TestGroup_NoDeadlineNoTimeoutWaitsWithoutLimit;
begin
  GTgRan := 0;
  GTgCancelled := 0;
  GTgRelease := 0;
  GTgResult := -1;
  SpawnFiber(@TgReleaseWatchdog, nil);
  SpawnFiber(@TgNoLimitRunner, nil);
  RunSchedulerMC(4);
  AssertEquals('the child was not cancelled by the group', 0, GTgCancelled);
  AssertEquals('the child ran to its release', 1, GTgRan);
  AssertEquals('Wait returned success after the child finished', 1, GTgResult);
end;

{ --- NonCancellable: the second delivery waits for the block to end ------- }

{ The block sleeps across two deadline trips.  Deliveries inside the block are
  deferred, so the block completes; the one EFiberCancelled raises at the
  first wait after it. }
procedure TgBlockChild(Arg: Pointer);
begin
  try
    NonCancellable(procedure
      begin
        FiberSleep(100);
        _AtomicAddInt32(@GTgRan, 1);
      end);
    GTgAfterBlock := 1;
    FiberSleep(10000);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GTgCancelled, 1);
  end;
end;

procedure TgBlockRunner(Arg: Pointer);
var
  G: TTaskGroup;
begin
  G := TTaskGroup.Create(20);
  try
    G.Spawn(@TgBlockChild, nil);
    if G.Wait() then
      GTgResult := 1
    else
      GTgResult := 0;
  finally
    G.Free();
  end;
end;

procedure TTaskGroupTests.TestGroup_NonCancellableNotStoppedBySecondDelivery;
begin
  GTgRan := 0;
  GTgCancelled := 0;
  GTgAfterBlock := 0;
  GTgResult := -1;
  SpawnFiber(@TgBlockRunner, nil);
  RunSchedulerMC(4);
  AssertEquals('the block ran to its end despite the deliveries', 1, GTgRan);
  AssertEquals('the block was left before the first wait raised', 1, GTgAfterBlock);
  AssertEquals('delivered once at the first wait after the block', 1, GTgCancelled);
  AssertEquals('Wait reported deadline failure', 0, GTgResult);
end;

{ --- FiberCancelAgain on its own ------------------------------------------ }

var
  GTgAgainTask: TFiberTask;

procedure TgAgainChild(Arg: Pointer);
begin
  try
    FiberSleep(10000);
    _AtomicAddInt32(@GTgRan, 1);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GTgCancelled, 1);
  end;
  try
    FiberSleep(10000);
    _AtomicAddInt32(@GTgRan, 1);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GTgCancelled, 1);
  end;
end;

procedure TgAgainRunner(Arg: Pointer);
begin
  GTgAgainTask := SpawnFiber(@TgAgainChild, nil);
  FiberSleep(5);                    { let the child reach its first wait }
  FiberCancel(GTgAgainTask);        { delivery 1: swallowed }
  FiberSleep(5);                    { child is in its second wait }
  FiberCancelAgain(GTgAgainTask);   { delivery 2 }
  FiberSleep(100);                  { child finishes; nothing more to do }
end;

procedure TTaskGroupTests.TestFiberCancelAgain_DeliversAgainOnce;
begin
  GTgRan := 0;
  GTgCancelled := 0;
  SpawnFiber(@TgAgainRunner, nil);
  RunSchedulerMC(4);
  AssertEquals('two deliveries, one per cancel call', 2, GTgCancelled);
  AssertEquals('the second wait was ended by the second delivery', 0, GTgRan);
end;

{ --- Free joins ------------------------------------------------------------ }

var
  GTgLog: string;

{ Cancelled, it still takes a while to clean up. }
procedure TgTidyChild(Arg: Pointer);
begin
  try
    FiberSleep(10000);
  except
    on E: EFiberCancelled do
    begin
      FiberYield();
      FiberYield();
      GTgLog := GTgLog + 'tidied ';
    end;
  end;
end;

procedure TgFreeRunner(Arg: Pointer);
var
  G: TTaskGroup;
begin
  G := TTaskGroup.Create(0);
  G.Spawn(@TgTidyChild, nil);
  FiberYield();
  G.Free();
  GTgLog := GTgLog + 'freed ';
end;

procedure TTaskGroupTests.TestGroup_FreeWaitsForStragglers;
begin
  GTgLog := '';
  SpawnFiber(@TgFreeRunner, nil);
  RunScheduler();
  ResetScheduler();
  AssertEquals('Free returned after the child had ended', 'tidied freed ',
    GTgLog);
end;

procedure TgLateSpawnRunner(Arg: Pointer);
var
  G: TTaskGroup;
begin
  G := TTaskGroup.Create(0);
  G.Spawn(@TgFailingChild, nil);
  G.Wait();
  G.Spawn(@TgLongChild, nil);
  G.Wait();
  G.Free();
end;

procedure TTaskGroupTests.TestGroup_SpawnAfterCancelIsCancelled;
var
  Started: Int64;
begin
  GTgRan := 0;
  GTgCancelled := 0;
  Started := MonotonicNowNs();
  SpawnFiber(@TgLateSpawnRunner, nil);
  RunScheduler();
  ResetScheduler();
  AssertEquals('the late child was cancelled', 1, GTgCancelled);
  AssertTrue('it did not sleep its 10 s out',
    MonotonicNowNs() - Started < Int64(5000000000));
end;

procedure TgTinyChild(Arg: Pointer);
begin
  _AtomicAddInt32(@GTgRan, 1);
end;

procedure TgOneShortGroup(AStep: Int);
var
  G: TTaskGroup;
  I: Int;
begin
  G := TTaskGroup.Create(20000);
  try
    for I := 0 to 3 do
      G.Spawn(@TgTinyChild, nil);
    G.Spawn(procedure
      begin
        _AtomicAddInt32(@GTgRan, AStep);
      end);
    if not G.Wait() then
      _AtomicAddInt32(@GTgCancelled, 1);
  finally
    G.Free();
  end;
end;

procedure TgManyRunner(Arg: Pointer);
var
  I: Int;
begin
  for I := 1 to 500 do
    TgOneShortGroup(1);
end;

procedure TTaskGroupTests.TestGroup_ManyShortGroupsWithDeadline;
var
  I: Int;
  Started: Int64;
begin
  GTgRan := 0;
  GTgCancelled := 0;
  Started := MonotonicNowNs();
  for I := 1 to 8 do
    SpawnFiber(@TgManyRunner, nil);
  RunSchedulerMC(4);
  AssertEquals('every child ran', 8 * 500 * 5, GTgRan);
  AssertEquals('no group failed', 0, GTgCancelled);
  AssertTrue('no watchdog held the run back',
    MonotonicNowNs() - Started < Int64(15000000000));
end;

initialization
  RegisterTest(TTaskGroupTests);

end.
