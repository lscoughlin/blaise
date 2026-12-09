{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for async.reclaim (card G1): epoch pin/unpin/retire/collect.

  Every worker body is wait-free (pin, retire, unpin, one atomic bump), so a
  pthread_join on a worker always terminates; no test parks or sleeps except
  through the schedulers below, and every drain loop carries an iteration
  bound that fails the test instead of hanging it.  Only ephemeral resources
  are used: GetMem blocks freed by the free procs, OS threads joined before
  the assertion, fibres drained by RunSchedulerMC.  A test leaves nothing
  retired: each drains with bounded collects first.

  NATIVE BACKEND ONLY.  Self-registers via the initialization section. }

unit Reclaim.Tests;

interface

uses
  blaise.testing;

type
  TReclaimTests = class(TTestCase)
  published
    procedure TestSingleThread_FreesAfterTwoEpochsNotBefore;
    procedure TestPinnedParticipant_BlocksAdvance;
    procedure TestNestedPin;
    procedure TestConcurrent_RetireEqualsFree;
    procedure TestThreadExit_OrphansDrained;
  end;

implementation

uses
  async.reclaim, async.fibers, runtime.atomic, runtime.thread;

const
  WORKER_THREADS = 4;
  FIBRE_WORKERS = 4;
  PER_WORKER = 200;            { nodes retired per worker in the stress test }
  ORPHAN_NODES = 50;           { below 64: no automatic collect on the worker }
  DRAIN_ITERS = 100;           { bound on every collect-drain loop }

var
  GFlag: Int32;                { single-node freed flag }
  GFreed: Int32;               { nodes freed through CountFree }
  GRetired: Int32;             { nodes retired in the stress test }
  GOneNode: Pointer;           { node handed to the one-shot worker }
  GDone: Int32;                { one-shot worker finished }

{ --- free procs: release the block, then record it --- }

procedure FlagFree(APtr: Pointer);
begin
  FreeMem(APtr);
  _AtomicAddInt32(@GFlag, 1);
end;

procedure CountFree(APtr: Pointer);
begin
  FreeMem(APtr);
  _AtomicAddInt32(@GFreed, 1);
end;

{ Drain until nothing is pending or the bound hits; returns the pending count
  left (0 when the drain completed). }
function Drain: Int64;
var
  I: Int;
begin
  I := 0;
  Result := EpochPendingCount();
  while (Result > 0) and (I < DRAIN_ITERS) do
  begin
    EpochCollect();
    Result := EpochPendingCount();
    I := I + 1;
  end;
end;

{ --- single thread: freed after two advances, never before --- }

procedure TReclaimTests.TestSingleThread_FreesAfterTwoEpochsNotBefore;
var
  P: Pointer;
  Base: Int64;
begin
  AssertEquals('drain leaves nothing', 0, Drain());
  Base := EpochPendingCount();
  GFlag := 0;
  P := GetMem(16);
  EpochPin();
  EpochRetire(P, @FlagFree);
  EpochUnpin();
  AssertEquals('one node pending', Base + 1, EpochPendingCount());
  EpochCollect();
  AssertEquals('not freed after one advance', 0, GFlag);
  AssertEquals('still pending after one advance', Base + 1, EpochPendingCount());
  EpochCollect();
  AssertEquals('freed after two advances', 1, GFlag);
  AssertEquals('nothing pending', Base, EpochPendingCount());
end;

{ --- a pinned participant blocks the advance --- }

procedure RetireOneWorker(AArg: Pointer);
begin
  EpochPin();
  EpochRetire(GOneNode, @FlagFree);
  EpochUnpin();
  _AtomicAddInt32(@GDone, 1);
end;

procedure TReclaimTests.TestPinnedParticipant_BlocksAdvance;
var
  T: Int64;
  Base: Int64;
begin
  AssertEquals('drain leaves nothing', 0, Drain());
  Base := EpochPendingCount();
  GFlag := 0;
  GDone := 0;
  GOneNode := GetMem(16);
  T := 0;
  pthread_create(@T, nil, Pointer(@RetireOneWorker), nil);
  pthread_join(T, nil);
  AssertEquals('worker retired exactly once', 1, GDone);
  AssertEquals('node pending after worker exit', Base + 1, EpochPendingCount());
  { Pin with the current epoch, advance once: the node is only one epoch old. }
  EpochPin();
  EpochCollect();
  AssertEquals('one advance does not free', 0, GFlag);
  { The pin is now stale (it holds the pre-advance epoch): the next collect
    must refuse to advance while it stays pinned. }
  EpochCollect();
  AssertEquals('stale pin blocks the second advance', 0, GFlag);
  AssertEquals('node still pending under the stale pin', Base + 1, EpochPendingCount());
  EpochUnpin();
  EpochCollect();
  AssertEquals('unpinned: second advance frees', 1, GFlag);
  AssertEquals('nothing pending', Base, EpochPendingCount());
end;

{ --- nesting: one unpin of two pins stays pinned --- }

procedure TReclaimTests.TestNestedPin;
var
  P: Pointer;
  Base: Int64;
begin
  AssertEquals('drain leaves nothing', 0, Drain());
  Base := EpochPendingCount();
  GFlag := 0;
  P := GetMem(16);
  EpochPin();
  EpochPin();
  EpochRetire(P, @FlagFree);
  EpochUnpin();
  { Still pinned (depth 1): the first collect may advance on the current
    epoch, but the stale pin then blocks the second one. }
  EpochCollect();
  EpochCollect();
  AssertEquals('nested pin still held: not freed', 0, GFlag);
  AssertEquals('still pending', Base + 1, EpochPendingCount());
  EpochUnpin();
  EpochUnpin();
  AssertEquals('balanced, nothing pending', Base, Drain());
  AssertEquals('outer unpin lets it free', 1, GFlag);
end;

{ --- N OS threads and M fibres: free count equals retire count --- }

procedure StressWorker(AArg: Pointer);
var
  I: Int;
begin
  for I := 0 to PER_WORKER - 1 do
  begin
    EpochPin();
    EpochRetire(GetMem(32), @CountFree);
    EpochUnpin();
  end;
  _AtomicAddInt32(@GRetired, PER_WORKER);
end;

procedure StressFiber(AArg: Pointer);
var
  I: Int;
begin
  for I := 0 to PER_WORKER - 1 do
  begin
    EpochPin();
    EpochRetire(GetMem(32), @CountFree);
    EpochUnpin();
  end;
  _AtomicAddInt32(@GRetired, PER_WORKER);
end;

procedure TReclaimTests.TestConcurrent_RetireEqualsFree;
var
  TP: array[0..WORKER_THREADS - 1] of Int64;
  I: Int;
  Base: Int64;
begin
  AssertEquals('drain leaves nothing', 0, Drain());
  Base := EpochPendingCount();
  GFreed := 0;
  GRetired := 0;
  for I := 0 to WORKER_THREADS - 1 do
  begin
    TP[I] := 0;
    pthread_create(@TP[I], nil, Pointer(@StressWorker), nil);
  end;
  for I := 0 to FIBRE_WORKERS - 1 do
    SpawnFiber(@StressFiber, nil);
  RunSchedulerMC(WORKER_THREADS);
  for I := 0 to WORKER_THREADS - 1 do
    pthread_join(TP[I], nil);
  AssertEquals('every retire ran', (WORKER_THREADS + FIBRE_WORKERS) * PER_WORKER, GRetired);
  AssertEquals('drain completes', 0, Drain());
  AssertEquals('every retired node freed', GRetired, GFreed);
  AssertEquals('nothing pending', Base, EpochPendingCount());
end;

{ --- a thread that exits with pending retires hands them to the orphans --- }

procedure OrphanWorker(AArg: Pointer);
var
  I: Int;
begin
  EpochPin();
  for I := 0 to ORPHAN_NODES - 1 do
    EpochRetire(GetMem(32), @CountFree);
  EpochUnpin();
  { Exit without collecting: the thread-exit hook must hand the list off.
    ORPHAN_NODES is below the automatic-collect count, so nothing is freed
    on the way out. }
  _AtomicAddInt32(@GDone, 1);
end;

procedure TReclaimTests.TestThreadExit_OrphansDrained;
var
  T: Int64;
  Base: Int64;
  FreedBase: Int64;
begin
  AssertEquals('drain leaves nothing', 0, Drain());
  Base := EpochPendingCount();
  FreedBase := GFreed;
  GDone := 0;
  T := 0;
  pthread_create(@T, nil, Pointer(@OrphanWorker), nil);
  pthread_join(T, nil);
  AssertEquals('worker retired and exited', 1, GDone);
  { The hook runs during thread termination, before the join returns, so the
    hand-off is already visible: no sleep, no poll. }
  AssertEquals('exited thread left orphans', Base + ORPHAN_NODES, EpochPendingCount());
  AssertEquals('drain completes', 0, Drain());
  AssertEquals('every orphan freed', ORPHAN_NODES, GFreed - FreedBase);
  AssertEquals('nothing pending', Base, EpochPendingCount());
end;

initialization
  RegisterTest(TReclaimTests);

end.
