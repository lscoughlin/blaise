{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for delivered-once cancellation and NonCancellable (card B1,
  docs/async-networking-design.adoc [#scheduler-cancellation]).

  Each test drives real fibres under the single-worker scheduler, so the
  interleaving is deterministic: ordering is asserted through a log string and
  event/channel hand-offs, never through sleeps that race.  Sleeps only give
  another fibre a turn and every one is bounded.

  NATIVE BACKEND ONLY.  Self-registers via the initialization section. }

unit Cancel.Tests;

interface

uses
  blaise.testing, SysUtils, async.fibers, async.sync, async.io;

type
  TCancelTests = class(TTestCase)
  published
    procedure TestWaitThatObserves_RaisesOnce;
    procedure TestCleanup_CanWaitLockJoinAndGet;
    procedure TestCancelledFlag_StaysTrueAfterDelivery;
    procedure TestNonCancellable_DefersDeliveryToFirstWaitAfter;
    procedure TestNonCancellable_ParkedFibreNotWokenByCancel;
    procedure TestNonCancellable_NestedBlocksCountAsOne;
    procedure TestIoDeadline_InCancelledFibre_StillTimesOut;
    procedure TestIoDeadline_InsideNonCancellable_StillTimesOut;
    procedure TestMcPrompt_SleeperCancelledFromOtherWorker_DefaultPool;
    procedure TestMcPrompt_SleeperCancelledFromOtherWorker_OwnPool;
    procedure TestMcNonCancellable_ParkedNotWokenBySweep_DefaultPool;
    procedure TestMcNonCancellable_ParkedNotWokenBySweep_OwnPool;
    procedure TestMcDelivered_FinallySleepNotWokenBySweep_DefaultPool;
    procedure TestMcDelivered_FinallySleepNotWokenBySweep_OwnPool;
  end;

implementation

uses
  runtime.atomic;

const
  AF_UNIX = 1;
  SOCK_STREAM_ = 1;

function c_socketpair(ADomain, AType, AProtocol: Int32; ASv: Pointer): Int32;
  external name 'socketpair';
function c_close_fd(AFd: Int32): Int32; external name 'close';

function MakePairLocal(out AFd0, AFd1: Int): Boolean;
var
  Sv: array[0..1] of Int32;
begin
  Sv[0] := -1;
  Sv[1] := -1;
  if c_socketpair(AF_UNIX, SOCK_STREAM_, 0, @Sv[0]) <> 0 then
    Exit(False);
  AFd0 := Sv[0];
  AFd1 := Sv[1];
  SetNonBlocking(AFd0);
  SetNonBlocking(AFd1);
  Result := True;
end;

var
  GLog: string;
  GVictim: TFiberTask;
  GEv1, GEv2, GEv3: TFiberEvent;
  GChan: TChannel<Int>;
  GGroup: TFiberWaitGroup;
  GPairA, GPairB: Int;

{ --- 1. the wait that observes raises once; later waits block normally ---- }

procedure OnceVictim(AArg: Pointer);
begin
  try
    try
      FiberSleep(10000);
      GLog := GLog + 'unreached ';
    finally
      GLog := GLog + 'fin1 ';
      FiberSleep(15);            { must block normally, not raise again }
      GLog := GLog + 'fin2 ';
    end;
  except
    on E: EFiberCancelled do
      GLog := GLog + 'caught ';
  end;
end;

procedure CancelAfter5(AArg: Pointer);
begin
  FiberSleep(5);
  FiberCancel(GVictim);
  GLog := GLog + 'K ';
end;

procedure TCancelTests.TestWaitThatObserves_RaisesOnce;
var
  TK: TFiberTask;
begin
  GLog := '';
  GVictim := SpawnFiber(@OnceVictim, nil);
  TK := SpawnFiber(@CancelAfter5, nil);
  RunScheduler();
  AssertEquals('raised once; the wait in finally completed; then caught',
    'K fin1 fin2 caught ', GLog);
  AssertTrue('victim completed through its handler', GVictim.State = fsDone);
  GVictim := nil;
  ResetScheduler();
end;

{ --- 2. cleanup can wait on an event, a channel and a wait group ---------- }

procedure CleanupVictim(AArg: Pointer);
var
  V: Int;
begin
  try
    try
      GEv1.Wait();
      GLog := GLog + 'unreached ';
    finally
      GLog := GLog + 'fin ';
      GEv2.Wait();               { stand-in for locking a mutex }
      GLog := GLog + 'ev ';
      if GChan.Recv(V) then      { stand-in for Get / a hand-off }
        GLog := GLog + 'ch' + IntToStr(V) + ' ';
      GGroup.Wait();             { stand-in for joining a child }
      GLog := GLog + 'join ';
    end;
  except
    on E: EFiberCancelled do
      GLog := GLog + 'caught ';
  end;
end;

procedure CleanupDriver(AArg: Pointer);
begin
  FiberSleep(5);
  FiberCancel(GVictim);
  FiberSleep(5);
  GEv2.Signal();
  FiberSleep(5);
  GChan.Send(42);
  FiberSleep(5);
  GGroup.Done();
end;

procedure TCancelTests.TestCleanup_CanWaitLockJoinAndGet;
var
  TK: TFiberTask;
begin
  GLog := '';
  GEv1 := TFiberEvent.Create(False);
  GEv2 := TFiberEvent.Create(False);
  GChan := TChannel<Int>.Create(1);
  GGroup := TFiberWaitGroup.Create();
  GGroup.Add(1);
  GVictim := SpawnFiber(@CleanupVictim, nil);
  TK := SpawnFiber(@CleanupDriver, nil);
  RunScheduler();
  AssertEquals('every cleanup wait blocked until its signal',
    'fin ev ch42 join caught ', GLog);
  GVictim := nil;
  GEv1.Free();
  GEv2.Free();
  GChan.Free();
  GGroup.Free();
  ResetScheduler();
end;

{ --- 3. the flag stays true for polling ----------------------------------- }

procedure FlagVictim(AArg: Pointer);
var
  Me: TFiberTask;
begin
  Me := CurrentFiberTask();
  try
    FiberSleep(10000);
  except
    on E: EFiberCancelled do
    begin
      if Me.Cancelled then
        GLog := GLog + 'flag-after-delivery ';
      FiberSleep(1);
      if Me.Cancelled then
        GLog := GLog + 'flag-after-later-wait ';
    end;
  end;
end;

procedure TCancelTests.TestCancelledFlag_StaysTrueAfterDelivery;
var
  TK: TFiberTask;
begin
  GLog := '';
  GVictim := SpawnFiber(@FlagVictim, nil);
  TK := SpawnFiber(@CancelAfter5, nil);
  RunScheduler();
  AssertEquals('flag polled true after the raise and after a later wait',
    'K flag-after-delivery flag-after-later-wait ', GLog);
  AssertTrue('Cancelled still true on the task', GVictim.Cancelled);
  GVictim := nil;
  ResetScheduler();
end;

{ --- 4. NonCancellable defers delivery to the first wait after it --------- }

procedure DeferVictim(AArg: Pointer);
begin
  try
    NonCancellable(
      procedure
      begin
        GEv3.Wait();             { cancel arrives while parked here }
        GLog := GLog + 'inner-done ';
        FiberSleep(1);           { still inside: must not raise }
        GLog := GLog + 'inner-sleep ';
      end);
    GLog := GLog + 'after-block ';
    FiberSleep(10000);           { first wait after the block raises }
    GLog := GLog + 'unreached ';
  except
    on E: EFiberCancelled do
      GLog := GLog + 'caught ';
  end;
end;

procedure DeferDriver(AArg: Pointer);
begin
  FiberSleep(5);
  FiberCancel(GVictim);
  GLog := GLog + 'K ';
  FiberSleep(5);
  GLog := GLog + 'signal ';
  GEv3.Signal();
end;

procedure TCancelTests.TestNonCancellable_DefersDeliveryToFirstWaitAfter;
var
  TK: TFiberTask;
begin
  GLog := '';
  GEv3 := TFiberEvent.Create(False);
  GVictim := SpawnFiber(@DeferVictim, nil);
  TK := SpawnFiber(@DeferDriver, nil);
  RunScheduler();
  AssertEquals('delivery waited for the first wait after the block',
    'K signal inner-done inner-sleep after-block caught ', GLog);
  AssertTrue('Cancelled was set the whole time', GVictim.Cancelled);
  GVictim := nil;
  GEv3.Free();
  ResetScheduler();
end;

{ --- 5. a fibre parked inside NonCancellable is not woken ----------------- }

procedure ParkedVictim(AArg: Pointer);
begin
  try
    NonCancellable(
      procedure
      begin
        FiberSleep(40);          { cancel arrives mid-sleep }
        GLog := GLog + 'slept ';
      end);
    GLog := GLog + 'out ';
    FiberYield();
  except
    on E: EFiberCancelled do
      GLog := GLog + 'caught ';
  end;
end;

procedure ParkedDriver(AArg: Pointer);
begin
  FiberSleep(5);
  FiberCancel(GVictim);
  GLog := GLog + 'K ';
end;

procedure TCancelTests.TestNonCancellable_ParkedFibreNotWokenByCancel;
var
  TK: TFiberTask;
  Started, Elapsed: Int64;
begin
  GLog := '';
  Started := MonotonicNowNs();
  GVictim := SpawnFiber(@ParkedVictim, nil);
  TK := SpawnFiber(@ParkedDriver, nil);
  RunScheduler();
  Elapsed := MonotonicNowNs() - Started;
  AssertEquals('the 40 ms sleep ran to completion after the cancel',
    'K slept out ', GLog);
  AssertTrue('the full sleep elapsed (not woken early)',
    Elapsed >= Int64(35000000));
  AssertTrue('victim did not unwind through EFiberCancelled',
    GVictim.State = fsDone);
  GVictim := nil;
  ResetScheduler();
end;

{ --- 6. nested blocks count as one ---------------------------------------- }

procedure NestedVictim(AArg: Pointer);
begin
  try
    NonCancellable(
      procedure
      begin
        NonCancellable(
          procedure
          begin
            GEv3.Wait();         { cancel arrives while parked in the inner }
            GLog := GLog + 'inner ';
          end);
        { the inner block ended; the outer one is still open }
        FiberSleep(1);
        GLog := GLog + 'outer-wait ';
      end);
    GLog := GLog + 'after ';
    FiberSleep(10000);
    GLog := GLog + 'unreached ';
  except
    on E: EFiberCancelled do
      GLog := GLog + 'caught ';
  end;
end;

procedure TCancelTests.TestNonCancellable_NestedBlocksCountAsOne;
var
  TK: TFiberTask;
begin
  GLog := '';
  GEv3 := TFiberEvent.Create(False);
  GVictim := SpawnFiber(@NestedVictim, nil);
  TK := SpawnFiber(@DeferDriver, nil);
  RunScheduler();
  AssertEquals('still deferred after the inner block; raised after the outer',
    'K signal inner outer-wait after caught ', GLog);
  GVictim := nil;
  GEv3.Free();
  ResetScheduler();
end;

{ --- 7. I/O deadlines still report a timeout ------------------------------ }

procedure IoVictimAfterDelivery(AArg: Pointer);
var
  Buf: array[0..15] of Byte;
  N: Int64;
begin
  try
    FiberSleep(10000);
  except
    on E: EFiberCancelled do
    begin
      N := FiberRecvT(GPairA, @Buf[0], 16, 30);
      if N = IO_ETIMEDOUT then
        GLog := GLog + 'timedout '
      else
        GLog := GLog + 'result' + IntToStr(Int32(N)) + ' ';
    end;
  end;
end;

procedure TCancelTests.TestIoDeadline_InCancelledFibre_StillTimesOut;
var
  TK: TFiberTask;
begin
  AssertTrue('socketpair', MakePairLocal(GPairA, GPairB));
  GLog := '';
  GVictim := SpawnFiber(@IoVictimAfterDelivery, nil);
  TK := SpawnFiber(@CancelAfter5, nil);
  RunScheduler();
  AssertEquals('delivered once, then the deadline timed the recv out',
    'K timedout ', GLog);
  GVictim := nil;
  ResetScheduler();
  c_close_fd(GPairA);
  c_close_fd(GPairB);
end;

procedure IoVictimInside(AArg: Pointer);
var
  Buf: array[0..15] of Byte;
  N: Int64;
begin
  try
    NonCancellable(
      procedure
      begin
        N := FiberRecvT(GPairA, @Buf[0], 16, 40);
        if N = IO_ETIMEDOUT then
          GLog := GLog + 'timedout '
        else
          GLog := GLog + 'result' + IntToStr(Int32(N)) + ' ';
      end);
    FiberSleep(10000);
    GLog := GLog + 'unreached ';
  except
    on E: EFiberCancelled do
      GLog := GLog + 'caught ';
  end;
end;

procedure TCancelTests.TestIoDeadline_InsideNonCancellable_StillTimesOut;
var
  TK: TFiberTask;
begin
  AssertTrue('socketpair', MakePairLocal(GPairA, GPairB));
  GLog := '';
  GVictim := SpawnFiber(@IoVictimInside, nil);
  TK := SpawnFiber(@CancelAfter5, nil);
  RunScheduler();
  AssertEquals('timeout reported inside the block; cancel raised after it',
    'K timedout caught ', GLog);
  GVictim := nil;
  ResetScheduler();
  c_close_fd(GPairA);
  c_close_fd(GPairB);
end;

{ --- 8. multicore: the sweep and the cancel-pending rules ------------------
  Each scenario runs twice: under RunSchedulerMC(3) on the default pool
  (GMcMode = 0) and on an own-threads pool started with three workers
  (GMcMode = 1).  Every cross-fibre flag is an atomic counter; every wait is
  bounded.  The decoy fibre is cancelled while the victim is parked, so the
  cancel generation advances and every worker runs McSweepCancelled over its
  own timer heap with the victim in it. }

var
  GMcMode: Int;
  GMcPool: TSchedPool;
  GMcVictim: TFiberTask;
  GMcDecoy: TFiberTask;
  GMcFlag1, GMcFlag2, GMcFlag3: Int;
  GMcRaised, GMcDone, GMcDecoyRaised: Int;
  GMcInnerAtRaise: Int;
  GMcT0, GMcT1: Int64;
  GMcElapsed1, GMcElapsed2: Int64;
  GMcDrained: Boolean;

{ Poll an atomic flag from a fibre (FiberSleep parks, so other workers run);
  False if it is still zero after 5 s. }
function McWaitFor(AFlag: Pointer): Boolean;
var
  Deadline: Int64;
begin
  Deadline := MonotonicNowNs() + Int64(5000000000);
  while (_AtomicAddInt32(AFlag, 0) = 0) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  Result := _AtomicAddInt32(AFlag, 0) <> 0;
end;

{ Test thread: wait (bounded) until the own-threads pool has no live fibre. }
function McWaitDrained(APool: TSchedPool): Boolean;
var
  Deadline: Int64;
begin
  Deadline := MonotonicNowNs() + Int64(15000000000);
  while (APool.LiveCount() > 0) and (MonotonicNowNs() < Deadline) do
    FiberSleep(1);
  Result := APool.LiveCount() = 0;
end;

procedure McClearCounters;
begin
  GMcFlag1 := 0; GMcFlag2 := 0; GMcFlag3 := 0;
  GMcRaised := 0; GMcDone := 0; GMcDecoyRaised := 0;
  GMcInnerAtRaise := -1;
  GMcElapsed1 := -1; GMcElapsed2 := -1;
  GMcDrained := False;
  GMcVictim := nil; GMcDecoy := nil;
end;

{ --- 8a. a long sleep is cut short from another worker ------------------- }

procedure McPromptVictim(Arg: Pointer);
begin
  try
    GMcT0 := MonotonicNowNs();
    _AtomicAddInt32(@GMcFlag1, 1);
    FiberSleep(100000);          { 100 s: only the cancel can end it early }
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GMcRaised, 1);
  end;
  GMcElapsed1 := MonotonicNowNs() - GMcT0;
  _AtomicAddInt32(@GMcDone, 1);
end;

procedure McPromptDriver(Arg: Pointer);
begin
  if McWaitFor(@GMcFlag1) then
    FiberSleep(20);              { let the victim park in its heap }
  FiberCancel(GMcVictim);
end;

procedure McRunPrompt(AMode: Int);
var
  Driver: TFiberTask;
begin
  GMcMode := AMode;
  McClearCounters();
  if AMode = 1 then
  begin
    GMcPool := TSchedPool.Create();
    GMcPool.Start(3, True);
    GMcVictim := GMcPool.Spawn(@McPromptVictim, nil, 0);
    Driver := GMcPool.Spawn(@McPromptDriver, nil, 0);
    GMcDrained := McWaitDrained(GMcPool);
    GMcPool.Shutdown();
    GMcPool := nil;
  end
  else
  begin
    GMcVictim := SpawnFiber(@McPromptVictim, nil);
    Driver := SpawnFiber(@McPromptDriver, nil);
    RunSchedulerMC(3);
    GMcDrained := True;
    ResetScheduler();
  end;
  GMcVictim := nil;
  GMcDecoy := nil;
end;

procedure TCancelTests.TestMcPrompt_SleeperCancelledFromOtherWorker_DefaultPool;
begin
  McRunPrompt(0);
  AssertTrue('default pool drained', GMcDrained);
  AssertEquals('cancel raised exactly once in the victim', 1, GMcRaised);
  AssertEquals('victim ran to completion', 1, GMcDone);
  AssertTrue('victim did not wait out its 100 s sleep',
    GMcElapsed1 < Int64(10000000000));
end;

procedure TCancelTests.TestMcPrompt_SleeperCancelledFromOtherWorker_OwnPool;
begin
  McRunPrompt(1);
  AssertTrue('own-threads pool drained', GMcDrained);
  AssertEquals('cancel raised exactly once in the victim', 1, GMcRaised);
  AssertEquals('victim ran to completion', 1, GMcDone);
  AssertTrue('victim did not wait out its 100 s sleep',
    GMcElapsed1 < Int64(10000000000));
end;

{ --- 8b. a fibre parked inside NonCancellable is not woken by the sweep -- }

procedure McNcVictim(Arg: Pointer);
begin
  GMcT0 := MonotonicNowNs();
  NonCancellable(
    procedure
    begin
      _AtomicAddInt32(@GMcFlag1, 1);     { inside: cancel may arrive now }
      FiberSleep(300);                   { parked inside the block }
      GMcElapsed1 := MonotonicNowNs() - GMcT0;
      _AtomicAddInt32(@GMcFlag2, 1);     { block finished }
    end);
  GMcT1 := MonotonicNowNs();
  try
    FiberSleep(10000);                   { first wait after the block }
    _AtomicAddInt32(@GMcFlag3, 1);       { must not be reached }
  except
    on E: EFiberCancelled do
    begin
      _AtomicAddInt32(@GMcRaised, 1);
      GMcInnerAtRaise := _AtomicAddInt32(@GMcFlag2, 0);
    end;
  end;
  GMcElapsed2 := MonotonicNowNs() - GMcT1;
  _AtomicAddInt32(@GMcDone, 1);
end;

procedure McDecoy(Arg: Pointer);
begin
  try
    FiberSleep(100000);
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GMcDecoyRaised, 1);
  end;
end;

procedure McNcDriver(Arg: Pointer);
begin
  if McWaitFor(@GMcFlag1) then
  begin
    FiberCancel(GMcVictim);      { pending: victim is parked inside the block }
    FiberSleep(50);
    FiberCancel(GMcDecoy);       { advances the cancel generation: every
                                    worker sweeps while the victim is parked }
  end;
end;

procedure McRunNonCancellable(AMode: Int);
var
  Decoy, Driver: TFiberTask;
begin
  GMcMode := AMode;
  McClearCounters();
  if AMode = 1 then
  begin
    GMcPool := TSchedPool.Create();
    GMcPool.Start(3, True);
    Decoy := GMcPool.Spawn(@McDecoy, nil, 0);
    GMcDecoy := Decoy;
    GMcVictim := GMcPool.Spawn(@McNcVictim, nil, 0);
    Driver := GMcPool.Spawn(@McNcDriver, nil, 0);
    GMcDrained := McWaitDrained(GMcPool);
    GMcPool.Shutdown();
    GMcPool := nil;
  end
  else
  begin
    GMcDecoy := SpawnFiber(@McDecoy, nil);
    GMcVictim := SpawnFiber(@McNcVictim, nil);
    Driver := SpawnFiber(@McNcDriver, nil);
    RunSchedulerMC(3);
    GMcDrained := True;
    ResetScheduler();
  end;
  GMcVictim := nil;
  GMcDecoy := nil;
end;

procedure TCancelTests.TestMcNonCancellable_ParkedNotWokenBySweep_DefaultPool;
begin
  McRunNonCancellable(0);
  AssertTrue('default pool drained', GMcDrained);
  AssertEquals('victim ran to completion', 1, GMcDone);
  AssertEquals('the decoy was cancelled', 1, GMcDecoyRaised);
  AssertEquals('inner block was not cut short (slept its full 300 ms)',
    1, GMcFlag2);
  AssertTrue('inner sleep not woken early by cancel or sweep',
    GMcElapsed1 >= Int64(250000000));
  AssertEquals('raised exactly once, after the block', 1, GMcRaised);
  AssertEquals('the block had finished before the raise', 1, GMcInnerAtRaise);
  AssertEquals('the code after the block was not reached', 0, GMcFlag3);
  AssertTrue('raised at the first wait after the block, promptly',
    GMcElapsed2 < Int64(5000000000));
end;

procedure TCancelTests.TestMcNonCancellable_ParkedNotWokenBySweep_OwnPool;
begin
  McRunNonCancellable(1);
  AssertTrue('own-threads pool drained', GMcDrained);
  AssertEquals('victim ran to completion', 1, GMcDone);
  AssertEquals('the decoy was cancelled', 1, GMcDecoyRaised);
  AssertEquals('inner block was not cut short (slept its full 300 ms)',
    1, GMcFlag2);
  AssertTrue('inner sleep not woken early by cancel or sweep',
    GMcElapsed1 >= Int64(250000000));
  AssertEquals('raised exactly once, after the block', 1, GMcRaised);
  AssertEquals('the block had finished before the raise', 1, GMcInnerAtRaise);
  AssertEquals('the code after the block was not reached', 0, GMcFlag3);
  AssertTrue('raised at the first wait after the block, promptly',
    GMcElapsed2 < Int64(5000000000));
end;

{ --- 8c. a delivered cancel does not make a later sleep wake early ------- }

procedure McFinVictim(Arg: Pointer);
begin
  try
    try
      GMcT0 := MonotonicNowNs();
      _AtomicAddInt32(@GMcFlag1, 1);
      FiberSleep(100000);
    finally
      { unwinding after the delivered EFiberCancelled: a second sleep }
      _AtomicAddInt32(@GMcFlag2, 1);
      GMcT1 := MonotonicNowNs();
      FiberSleep(400);
      GMcElapsed1 := MonotonicNowNs() - GMcT1;
    end;
  except
    on E: EFiberCancelled do
      _AtomicAddInt32(@GMcRaised, 1);
  end;
  _AtomicAddInt32(@GMcDone, 1);
end;

procedure McFinDriver(Arg: Pointer);
begin
  if McWaitFor(@GMcFlag1) then
    FiberSleep(20);
  FiberCancel(GMcVictim);        { delivered: the victim wakes and unwinds }
  if McWaitFor(@GMcFlag2) then
  begin
    FiberSleep(50);              { victim is inside its second sleep }
    FiberCancel(GMcDecoy);       { sweep runs on every worker meanwhile }
  end;
end;

procedure McRunFinally(AMode: Int);
var
  Driver: TFiberTask;
begin
  GMcMode := AMode;
  McClearCounters();
  if AMode = 1 then
  begin
    GMcPool := TSchedPool.Create();
    GMcPool.Start(3, True);
    GMcDecoy := GMcPool.Spawn(@McDecoy, nil, 0);
    GMcVictim := GMcPool.Spawn(@McFinVictim, nil, 0);
    Driver := GMcPool.Spawn(@McFinDriver, nil, 0);
    GMcDrained := McWaitDrained(GMcPool);
    GMcPool.Shutdown();
    GMcPool := nil;
  end
  else
  begin
    GMcDecoy := SpawnFiber(@McDecoy, nil);
    GMcVictim := SpawnFiber(@McFinVictim, nil);
    Driver := SpawnFiber(@McFinDriver, nil);
    RunSchedulerMC(3);
    GMcDrained := True;
    ResetScheduler();
  end;
  GMcVictim := nil;
  GMcDecoy := nil;
end;

procedure TCancelTests.TestMcDelivered_FinallySleepNotWokenBySweep_DefaultPool;
begin
  McRunFinally(0);
  AssertTrue('default pool drained', GMcDrained);
  AssertEquals('cancel raised exactly once', 1, GMcRaised);
  AssertEquals('victim ran to completion', 1, GMcDone);
  AssertEquals('the decoy was cancelled', 1, GMcDecoyRaised);
  AssertTrue('second sleep in the finally ran its full 400 ms (not woken early)',
    GMcElapsed1 >= Int64(350000000));
end;

procedure TCancelTests.TestMcDelivered_FinallySleepNotWokenBySweep_OwnPool;
begin
  McRunFinally(1);
  AssertTrue('own-threads pool drained', GMcDrained);
  AssertEquals('cancel raised exactly once', 1, GMcRaised);
  AssertEquals('victim ran to completion', 1, GMcDone);
  AssertEquals('the decoy was cancelled', 1, GMcDecoyRaised);
  AssertTrue('second sleep in the finally ran its full 400 ms (not woken early)',
    GMcElapsed1 >= Int64(350000000));
end;

initialization
  RegisterTest(TCancelTests);

end.
