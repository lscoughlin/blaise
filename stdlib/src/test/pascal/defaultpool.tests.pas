{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests of the default pool as a wrapper and of external-thread pools.

  OWNER: card C7.  The legacy API (FiberPoolStart, FiberPoolRun,
  FiberPoolShutdown, RunSchedulerMC) drives the default pool: a second
  FiberPoolStart while it is active raises, the calling thread is a marked
  shared worker while FiberPoolRun runs and is unmarked afterwards, and
  RunSchedulerMC leaves the pool inactive.  A pool started with StartExternal
  runs its workers on threads the test supplies (RunWorker), and a TFiberPool
  runs its fibres on the threads of the TThreadPool it was built from.

  Card B0 adds the two-pool tests (several pools coexist in one process:
  per-pool scheduler state, a resume or cancel routes to the pool that owns the
  task, the default pool is unaffected by another pool).  They use own-threads
  pools (TSchedPool.Start(N, True)): every worker is a pthread of the pool, and
  the test thread only spawns and polls.

  Self-registers via the initialization section. }

unit DefaultPool.Tests;

interface

uses
  blaise.testing, SysUtils, async.fibers;

type
  TDefaultPoolTests = class(TTestCase)
  published
    procedure TestSecondStartRaises;
    procedure TestCallerIsMarkedSharedWorkerInRun;
    procedure TestRunSchedulerMCLeavesPoolInactive;
    procedure TestExternalPool_RunsOnSuppliedThreads;
    procedure TestFiberPool_RunsOnThreadPoolThreads;
    procedure TestTwoPools_RunConcurrently;
    procedure TestTwoPools_ResumeRoutesToOwningPool;
    procedure TestTwoPools_CancelRoutesToOwningPool;
    procedure TestTwoPools_DefaultPoolUnaffectedByOtherShutdown;
  end;

implementation

uses
  runtime.atomic, runtime.fibretable, async.thread, async.executors;

var
  GPoolA: TSchedPool;
  GPoolB: TSchedPool;
  GStartedA: Int;
  GStartedB: Int;
  GRendezvousOk: Int;
  GRanOnOwnPool: Int;
  GCount: Int;
  GParked: TFiberTask;
  GVictim: TFiberTask;
  GCancelSeen: Int;

{ Wait (the test thread, off any scheduler: FiberSleep is a plain OS sleep)
  until the pool has no live fibre or ATimeoutMs passes. }
function WaitDrained(APool: TSchedPool; ATimeoutMs: Int64): Boolean;
var
  Deadline: Int64;
begin
  Deadline := MonotonicNowNs() + ATimeoutMs * Int64(1000000);
  while (APool.LiveCount() > 0) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  Result := APool.LiveCount() = 0;
end;

{ Fibre of pool A (Arg = 1) or pool B (Arg = 2): announce start, then wait for
  the OTHER pool's fibre to have started too.  Both can only be satisfied when
  the two pools run at the same time. }
function OtherStarted(AWhich: Int): Int;
begin
  if AWhich = 1 then
    Result := _AtomicAddInt32(@GStartedB, 0)
  else
    Result := _AtomicAddInt32(@GStartedA, 0);
end;

procedure RendezvousFiber(Arg: Pointer);
var
  Deadline: Int64;
  Which: Int;
  Mine: TSchedPool;
begin
  Which := Int32(Arg);
  if Which = 1 then
  begin
    Mine := GPoolA;
    _AtomicAddInt32(@GStartedA, 1);
  end
  else
  begin
    Mine := GPoolB;
    _AtomicAddInt32(@GStartedB, 1);
  end;
  if CurrentPool() = Mine then
    _AtomicAddInt32(@GRanOnOwnPool, 1);
  Deadline := MonotonicNowNs() + Int64(5000000000);
  while (OtherStarted(Which) = 0) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  if OtherStarted(Which) <> 0 then
    _AtomicAddInt32(@GRendezvousOk, 1);
end;

procedure TDefaultPoolTests.TestTwoPools_RunConcurrently;
var
  I: Int;
begin
  GStartedA := 0; GStartedB := 0; GRendezvousOk := 0; GRanOnOwnPool := 0;
  GPoolA := TSchedPool.Create();
  GPoolB := TSchedPool.Create();
  AssertTrue('a second pool is not the default pool', GPoolA <> DefaultPool());
  GPoolA.Start(2, True);
  GPoolB.Start(2, True);
  for I := 1 to 4 do
  begin
    GPoolA.Spawn(@RendezvousFiber, Pointer(1), 0);
    GPoolB.Spawn(@RendezvousFiber, Pointer(2), 0);
  end;
  AssertTrue('pool A drained', WaitDrained(GPoolA, 10000));
  AssertTrue('pool B drained', WaitDrained(GPoolB, 10000));
  AssertEquals('every fibre saw the other pool running', 8, GRendezvousOk);
  AssertEquals('every fibre ran on its own pool', 8, GRanOnOwnPool);
  GPoolA.Shutdown();
  GPoolB.Shutdown();
  GPoolA := nil;
  GPoolB := nil;
end;

procedure ParkedFiber(Arg: Pointer);
begin
  GParked := CurrentFiberTask();
  FiberParkCurrent();
  { Resumed: must be on pool B's own workers. }
  if CurrentPool() = GPoolB then
    _AtomicAddInt32(@GRanOnOwnPool, 1);
  _AtomicAddInt32(@GCount, 1);
end;

procedure WakerFiber(Arg: Pointer);
var
  Deadline: Int64;
begin
  Deadline := MonotonicNowNs() + Int64(5000000000);
  while (GParked = nil) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  if GParked <> nil then
    FiberResume(GParked);
end;

procedure TDefaultPoolTests.TestTwoPools_ResumeRoutesToOwningPool;
begin
  GParked := nil; GCount := 0; GRanOnOwnPool := 0;
  GPoolA := TSchedPool.Create();
  GPoolB := TSchedPool.Create();
  GPoolA.Start(2, True);
  GPoolB.Start(2, True);
  GPoolB.Spawn(@ParkedFiber, nil, 0);
  GPoolA.Spawn(@WakerFiber, nil, 0);
  AssertTrue('pool A drained', WaitDrained(GPoolA, 10000));
  AssertTrue('pool B drained', WaitDrained(GPoolB, 10000));
  AssertEquals('the parked fibre of pool B was woken', 1, GCount);
  AssertEquals('it resumed on pool B workers', 1, GRanOnOwnPool);
  GParked := nil;
  GPoolA.Shutdown();
  GPoolB.Shutdown();
  GPoolA := nil;
  GPoolB := nil;
end;

procedure VictimFiber(Arg: Pointer);
begin
  try
    FiberSleep(100000);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GCancelSeen, 1);
  end;
end;

procedure CancellerFiber(Arg: Pointer);
begin
  FiberSleep(20);
  FiberCancel(GVictim);
end;

procedure TDefaultPoolTests.TestTwoPools_CancelRoutesToOwningPool;
var
  Started: Int64;
begin
  GCancelSeen := 0;
  GPoolA := TSchedPool.Create();
  GPoolB := TSchedPool.Create();
  GPoolA.Start(2, True);
  GPoolB.Start(2, True);
  GVictim := GPoolB.Spawn(@VictimFiber, nil, 0);
  Started := MonotonicNowNs();
  GPoolA.Spawn(@CancellerFiber, nil, 0);
  AssertTrue('pool B drained', WaitDrained(GPoolB, 10000));
  AssertTrue('victim did not wait out its 100 s sleep',
    MonotonicNowNs() - Started < Int64(8000000000));
  AssertEquals('cancellation raised in the victim', 1, GCancelSeen);
  AssertTrue('victim ended through its handler', GVictim.State = fsDone);
  AssertTrue('pool A drained', WaitDrained(GPoolA, 10000));
  GVictim := nil;
  GPoolA.Shutdown();
  GPoolB.Shutdown();
  GPoolA := nil;
  GPoolB := nil;
end;

procedure CountFiber(Arg: Pointer);
begin
  FiberYield();
  _AtomicAddInt32(@GCount, 1);
end;

procedure TDefaultPoolTests.TestTwoPools_DefaultPoolUnaffectedByOtherShutdown;
var
  I: Int;
begin
  GCount := 0;
  AssertTrue('default pool idle', not FiberPoolIsActive());
  FiberPoolStart(2);
  for I := 1 to 50 do
    SpawnFiber(@CountFiber, nil, 0);
  AssertTrue('default pool is the spawn target off any worker',
    CurrentPool() = DefaultPool());

  GPoolB := TSchedPool.Create();
  GPoolB.Start(2, True);
  for I := 1 to 20 do
    GPoolB.Spawn(@CountFiber, nil, 0);
  AssertTrue('pool B drained', WaitDrained(GPoolB, 10000));
  GPoolB.Shutdown();
  GPoolB := nil;
  AssertEquals('only pool B fibres ran so far', 20, GCount);
  AssertTrue('default pool still active', FiberPoolIsActive());

  FiberPoolRun();
  AssertEquals('default pool ran its own fibres', 70, GCount);
  FiberPoolShutdown();
  AssertTrue('default pool inactive after shutdown', not FiberPoolIsActive());
end;

var
  GMarkedInFiber: Int;
  GThreadIds: array[0..3] of UInt64;
  GFiberThreadIds: array[0..63] of UInt64;
  GFiberThreadN: Int;

procedure MarkProbeFiber(Arg: Pointer);
begin
  if FiberSharedWorker() then
    _AtomicAddInt32(@GMarkedInFiber, 1);
end;

procedure TDefaultPoolTests.TestSecondStartRaises;
var
  Raised: Boolean;
begin
  FiberPoolStart(2);
  Raised := False;
  try
    FiberPoolStart(2);
  except
    Raised := True;
  end;
  AssertTrue('second FiberPoolStart while active raises', Raised);
  AssertTrue('first start is still active', FiberPoolIsActive());
  AssertTrue('the wrapper and the pool object agree',
    DefaultPool().Active = FiberPoolIsActive());
  FiberPoolShutdown();
  AssertTrue('inactive after shutdown', not FiberPoolIsActive());
  { and it can start again }
  FiberPoolStart(2);
  FiberPoolShutdown();
end;

procedure TDefaultPoolTests.TestCallerIsMarkedSharedWorkerInRun;
var
  I: Int;
begin
  GMarkedInFiber := 0;
  AssertTrue('caller not marked before', not FiberSharedWorker());
  FiberPoolStart(1);     { one worker: worker 0, the caller }
  for I := 1 to 5 do
    SpawnFiber(@MarkProbeFiber, nil, 0);
  FiberPoolRun();
  AssertEquals('every fibre ran on a marked worker', 5, GMarkedInFiber);
  AssertTrue('caller not marked after Run', not FiberSharedWorker());
  FiberPoolShutdown();
end;

procedure TDefaultPoolTests.TestRunSchedulerMCLeavesPoolInactive;
var
  I: Int;
begin
  GCount := 0;
  for I := 1 to 10 do
    SpawnFiber(@CountFiber, nil, 0);
  RunSchedulerMC(2);
  AssertEquals('all fibres ran', 10, GCount);
  AssertTrue('default pool inactive after RunSchedulerMC',
    not FiberPoolIsActive());
end;

{ The body of a supplied thread: run worker (Arg) of GPoolA until shutdown. }
procedure SuppliedWorker(Arg: Pointer);
var
  Idx: Int;
begin
  Idx := Int32(Arg);
  GThreadIds[Idx] := FibreOsThreadId();
  GPoolA.RunWorker(Idx);
end;

procedure ThreadIdFiber(Arg: Pointer);
var
  N: Int;
begin
  N := _AtomicAddInt32(@GFiberThreadN, 1);
  if N < 64 then
    GFiberThreadIds[N] := FibreOsThreadId();
  FiberYield();
end;

function IsSuppliedThread(AId: UInt64; ACount: Int): Boolean;
var
  I: Int;
begin
  Result := False;
  for I := 0 to ACount - 1 do
    if GThreadIds[I] = AId then
      Result := True;
end;

procedure TDefaultPoolTests.TestExternalPool_RunsOnSuppliedThreads;
var
  T0, T1: IThread;
  I: Int;
  AllOnSupplied: Boolean;
  Deadline: Int64;
begin
  GFiberThreadN := 0;
  GThreadIds[0] := 0;
  GThreadIds[1] := 0;
  GPoolA := TSchedPool.Create();
  GPoolA.StartExternal(2);
  T0 := NewDedicatedThread(@SuppliedWorker, Pointer(0));
  T1 := NewDedicatedThread(@SuppliedWorker, Pointer(1));
  T0.Start();
  T1.Start();
  Deadline := MonotonicNowNs() + Int64(10000000000);
  while (GPoolA.ExternalEntered() < 2) and (MonotonicNowNs() < Deadline) do
    Sleep(1);
  AssertEquals('both supplied threads entered their loops', 2,
    GPoolA.ExternalEntered());
  for I := 1 to 40 do
    GPoolA.Spawn(@ThreadIdFiber, nil, 0);
  AssertTrue('pool drained', WaitDrained(GPoolA, 10000));
  AssertEquals('every fibre ran', 40, GFiberThreadN);
  AllOnSupplied := True;
  for I := 0 to 39 do
    if not IsSuppliedThread(GFiberThreadIds[I], 2) then
      AllOnSupplied := False;
  AssertTrue('every fibre ran on one of the supplied threads', AllOnSupplied);
  GPoolA.Shutdown();      { returns once both loops have left their threads }
  T0.WaitFor();
  T1.WaitFor();
  GPoolA := nil;
end;

procedure TDefaultPoolTests.TestFiberPool_RunsOnThreadPoolThreads;
var
  FP: TFiberPool;
  I: Int;
begin
  GMarkedInFiber := 0;
  FP := TFiberPool.Create(TThreadPool.Create(2, 0), 0);
  for I := 1 to 20 do
    FP.Execute(procedure begin MarkProbeFiber(nil); end);
  FP.Shutdown();
  AssertTrue('drained', FP.AwaitTermination(10000));
  AssertEquals('every task ran as a fibre on a marked worker', 20,
    GMarkedInFiber);
  FP := nil;
end;

initialization
  RegisterTest(TDefaultPoolTests);

end.
