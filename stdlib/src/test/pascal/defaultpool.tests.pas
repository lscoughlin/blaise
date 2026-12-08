{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Placeholder test unit for the default pool as a wrapper.

  OWNER: card C7.  Created empty by card P0-3 and already registered in
  Test.Registry, so the owning card replaces the placeholder test with its
  real tests in this file and does not edit any registry.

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
    procedure TestPlaceholder;
    procedure TestTwoPools_RunConcurrently;
    procedure TestTwoPools_ResumeRoutesToOwningPool;
    procedure TestTwoPools_CancelRoutesToOwningPool;
    procedure TestTwoPools_DefaultPoolUnaffectedByOtherShutdown;
  end;

implementation

uses
  runtime.atomic;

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

procedure TDefaultPoolTests.TestPlaceholder;
begin
  AssertTrue('placeholder (card C7)', True);
end;

initialization
  RegisterTest(TDefaultPoolTests);

end.
