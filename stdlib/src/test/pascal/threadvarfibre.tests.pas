{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ End-to-end tests of fibre-local threadvar semantics at the stdlib level
  (card A8; notes.adoc, "Proposed fibre-local semantics for threadvar").

  The compiler-level cases (codegen, initialisers, cross-unit layout) are in
  cp.test.e2e.fibrelocal.  These tests run real fibres on the scheduler:

    * two fibres on one worker keep distinct slots, stable across a yield;
    * a forced worker change (RunSchedulerMC) keeps value and address stable,
      and the test FAILS unless some fibre really resumed on another OS thread;
    * a fresh fibre starts from the declared initial value;
    * managed values (string, class instance, interface) are finalised once on
      normal exit, failure and cancellation;
    * a threadvar of another unit, a closure, an array and an interface;
    * a [NativeTLS] threadvar is per OS thread while the fibre-local one is not;
    * a raw pthread's root context has its own slot.

  Expectations are counted on atomic counters, never on output order.  Every
  wait is bounded: fibres either run to completion or are cancelled, and the
  off-scheduler waits are timed.  A fibre's root frame records a raise, so each
  fibre bumps a success counter only after all its checks pass and the test
  asserts on those counts.

  The threadvars here are fibre-local only when the compiler that builds the
  test has the x86-64 or arm64 codegen of cards A3 and A4.  The first test
  asserts exactly that, so an older compiler fails rather than passing for the
  wrong reason.

  Self-registers via the initialization section. }

unit ThreadVarFibre.Tests;

interface

uses
  blaise.testing, SysUtils, async.fibers, runtime.atomic, runtime.fibretable,
  runtime.thread, ThreadVarFibre.Helper;

type
  { A closure type for the closure case. }
  TSlotProc = reference to procedure;

  TThreadVarFibreTests = class(TTestCase)
  published
    procedure TestTwoFibresOneWorker_DistinctSlotsStableAddresses;
    procedure TestFibreMigration_ValueAndAddressStable;
    procedure TestFreshFibreStartsFromInitialValue;
    procedure TestManaged_FinalisedOnceOnExitFailureAndCancel;
    procedure TestCrossUnitClosureArrayAndInterface;
    procedure TestNativeTLS_PerThreadWhileFibreLocalDiffers;
    procedure TestRootContext_RawPthreadHasItsOwnSlot;
  end;

implementation

{ Managed values for the finaliser case.  The destructors count through
  atomics, so the counts are exact whichever fibre or thread runs them. }
type
  TCountedObj = class
  public
    destructor Destroy; override;
  end;

  IGreeter = interface
    function Greet: Int32;
  end;

  TGreeter = class(TObject, IGreeter)
  public
    FId: Int32;
    constructor Create(AId: Int32);
    function Greet: Int32;
    destructor Destroy; override;
  end;

var
  GManagedDestroyed: Int32;   { TCountedObj destructions }
  GGreeterDestroyed: Int32;   { TGreeter destructions }

destructor TCountedObj.Destroy;
begin
  _AtomicAddInt32(@GManagedDestroyed, 1);
  inherited Destroy();
end;

constructor TGreeter.Create(AId: Int32);
begin
  inherited Create();
  FId := AId;
end;

function TGreeter.Greet: Int32;
begin
  Result := FId;
end;

destructor TGreeter.Destroy;
begin
  _AtomicAddInt32(@GGreeterDestroyed, 1);
  inherited Destroy();
end;

{ --- 1. two fibres on one worker ------------------------------------------- }

threadvar
  GSlot: Int32 = 0;

var
  GT1Ok: Int32;          { fibres whose value and address held after a yield }
  GT1Bad: Int32;         { failed expectations inside the fibres }
  GT1Addr: array[0..1] of Pointer;

procedure T1Fibre(Arg: Pointer);
var
  Me: Int32;
  P: Pointer;
begin
  Me := Int32(Arg);
  { A fresh slot starts from the declared initial value 0, not from the other
    fibre's value. }
  if GSlot <> 0 then
    _AtomicAddInt32(@GT1Bad, 1);
  GSlot := Me * 100 + 1;
  P := Pointer(@GSlot);
  GT1Addr[Me - 1] := P;
  FiberYield();
  if (GSlot = Me * 100 + 1) and (Pointer(@GSlot) = P) then
    _AtomicAddInt32(@GT1Ok, 1)
  else
    _AtomicAddInt32(@GT1Bad, 1);
end;

procedure TThreadVarFibreTests.TestTwoFibresOneWorker_DistinctSlotsStableAddresses;
begin
  GT1Ok := 0;
  GT1Bad := 0;
  GT1Addr[0] := nil;
  GT1Addr[1] := nil;
  GSlot := 55;
  SpawnFiber(@T1Fibre, Pointer(1));
  SpawnFiber(@T1Fibre, Pointer(2));
  RunScheduler();
  ResetScheduler();
  AssertEquals('both fibres kept their value and address across the yield',
    2, GT1Ok);
  AssertEquals('no expectation failed inside a fibre', 0, GT1Bad);
  AssertTrue('the two fibres have distinct slots',
    GT1Addr[0] <> GT1Addr[1]);
  AssertEquals('the main thread slot is untouched by the fibres', 55, GSlot);
end;

{ --- 2. forced worker change under RunSchedulerMC -------------------------- }

threadvar
  GMig: Int32 = 0;

const
  MIG_FIBRES = 16;
  MIG_YIELDS = 300;

var
  GMigBadVal: Int32;     { resumes that saw another value }
  GMigBadAddr: Int32;    { resumes that saw another address }
  GMigResumes: Int32;    { every resume checked }
  GMigFibres: Int32;     { fibres that resumed on another thread at least once }
  GMigDone: Int32;       { fibres that ran to the end of their loop }

  GMigWitness: TFiberTask;
  GMigPeerReady, GMigOriginHeld, GMigWitnessDone, GMigBarrierTimeouts: Int32;

{ These two short barriers deliberately occupy their OS worker. The peer
  holds the second worker until the parked witness's original worker has
  entered HoldMigrationOrigin. Only the peer can then resume the witness. }
function WaitMigrationFlag(var Flag: Int32): Boolean;
var Deadline: Int64;
begin
  Deadline := MonotonicNowNs() + Int64(5000000000);
  while (MonotonicNowNs() < Deadline) and (_AtomicAddInt32(@Flag, 0) = 0) do ;
  Result := _AtomicAddInt32(@Flag, 0) <> 0;
end;

procedure HoldMigrationOrigin(Arg: Pointer);
begin
  _AtomicAddInt32(@GMigOriginHeld, 1);
  if not WaitMigrationFlag(GMigWitnessDone) then
    _AtomicAddInt32(@GMigBarrierTimeouts, 1);
end;

procedure ResumeMigrationWitness(Arg: Pointer);
begin
  _AtomicAddInt32(@GMigPeerReady, 1);
  if not WaitMigrationFlag(GMigOriginHeld) then
    _AtomicAddInt32(@GMigBarrierTimeouts, 1);
  { Always wake the witness, including on a barrier timeout. }
  FiberResume(GMigWitness);
end;

procedure MigFibre(Arg: Pointer);
var
  Me: Int32;
  P: Pointer;
  StartTid: UInt64;
  K, I: Int32;
  Spin: Int64;
  Moved: Boolean;
begin
  Me := Int32(Arg);
  GMig := 100 + Me;
  P := Pointer(@GMig);
  StartTid := FibreOsThreadId();
  Moved := False;
  Spin := 0;
  for K := 1 to MIG_YIELDS do
  begin
    { A little work between yields so the peer workers can steal. }
    for I := 1 to 200 do
      Spin := Spin + I;
    if (Me = 0) and (K = 1) then
    begin
      if WaitMigrationFlag(GMigPeerReady) then
      begin
        SpawnFiber(@HoldMigrationOrigin, nil);
        FiberParkCurrent();
      end
      else
        _AtomicAddInt32(@GMigBarrierTimeouts, 1);
    end
    else
      FiberYield();
    _AtomicAddInt32(@GMigResumes, 1);
    if GMig <> 100 + Me then
      _AtomicAddInt32(@GMigBadVal, 1);
    if Pointer(@GMig) <> P then
      _AtomicAddInt32(@GMigBadAddr, 1);
    if FibreOsThreadId() <> StartTid then
      Moved := True;
  end;
  if Me = 0 then _AtomicAddInt32(@GMigWitnessDone, 1);
  if Moved then
    _AtomicAddInt32(@GMigFibres, 1);
  _AtomicAddInt32(@GMigDone, 1);
end;

procedure TThreadVarFibreTests.TestFibreMigration_ValueAndAddressStable;
var
  I: Int32;
begin
  GMigBadVal := 0;
  GMigBadAddr := 0;
  GMigResumes := 0;
  GMigFibres := 0;
  GMigDone := 0;
  GMigBarrierTimeouts := 0;
  GMigPeerReady := 0;
  GMigOriginHeld := 0;
  GMigWitnessDone := 0;
  GMigWitness := SpawnFiber(@MigFibre, nil);
  SpawnFiber(@ResumeMigrationWitness, nil);
  RunSchedulerMC(2);
  ResetScheduler();
  GMigWitness := nil;
  AssertEquals('both workers completed the handoff within the deadline', 0,
    GMigBarrierTimeouts);
  AssertEquals('the witness resumed on another OS thread', 1, GMigFibres);
  for I := 1 to MIG_FIBRES do
    SpawnFiber(@MigFibre, Pointer(I));
  RunSchedulerMC(4);
  ResetScheduler();
  AssertEquals('every fibre ran its whole loop', MIG_FIBRES + 1, GMigDone);
  AssertEquals('every resume saw the fibre''s own value', 0, GMigBadVal);
  AssertEquals('every resume saw the fibre''s own address', 0, GMigBadAddr);
  AssertEquals('every resume was checked', (MIG_FIBRES + 1) * MIG_YIELDS,
    GMigResumes);
end;

{ --- 3. a fresh fibre starts from the declared initial value ---------------- }

threadvar
  GInit: Int32 = 7;

var
  GInitOk: Int32;
  GInitBad: Int32;

procedure InitFibre(Arg: Pointer);
var
  Me: Int32;
begin
  Me := Int32(Arg);
  if GInit = 7 then
    _AtomicAddInt32(@GInitOk, 1)
  else
    _AtomicAddInt32(@GInitBad, 1);
  GInit := 100 + Me;
  FiberYield();
  if GInit = 100 + Me then
    _AtomicAddInt32(@GInitOk, 1)
  else
    _AtomicAddInt32(@GInitBad, 1);
end;

procedure TThreadVarFibreTests.TestFreshFibreStartsFromInitialValue;
var
  I: Int32;
begin
  GInitOk := 0;
  GInitBad := 0;
  { The main thread's own value is not what a fresh fibre starts from. }
  GInit := 99;
  for I := 1 to 3 do
    SpawnFiber(@InitFibre, Pointer(I));
  RunScheduler();
  ResetScheduler();
  AssertEquals('three fibres: each started at 7 and kept its own value',
    6, GInitOk);
  AssertEquals('no fresh fibre saw another fibre''s value', 0, GInitBad);
  AssertEquals('the main thread keeps its own value', 99, GInit);

  { A later round on the same worker: the earlier fibres' values are gone. }
  GInitOk := 0;
  GInitBad := 0;
  SpawnFiber(@InitFibre, Pointer(4));
  RunScheduler();
  ResetScheduler();
  AssertEquals('a later fibre on the same worker starts fresh', 2, GInitOk);
  AssertEquals('and sees no earlier fibre''s value', 0, GInitBad);
end;

{ --- 4. managed values finalised exactly once -------------------------------- }

threadvar
  GMStr: string;
  GMObj: TCountedObj;

var
  GManagedVictim: TFiberTask;
  GManagedBad: Int32;

{ Mode 0: normal exit.  Mode 1: an unhandled exception.  Mode 2: parked until
  cancelled (the kicker cancels it well before the 10 s bound). }
procedure ManagedFibre(Arg: Pointer);
var
  Mode: Int32;
begin
  Mode := Int32(Arg);
  GMStr := 'managed-' + IntToStr(Mode);
  GMObj := TCountedObj.Create();
  if GMStr <> 'managed-' + IntToStr(Mode) then
    _AtomicAddInt32(@GManagedBad, 1);
  if Mode = 1 then
    raise Exception.Create('managed-fail');
  if Mode = 2 then
    FiberSleep(10000);
end;

procedure KickFibre(Arg: Pointer);
begin
  FiberSleep(20);
  FiberCancel(GManagedVictim);
end;

procedure TThreadVarFibreTests.TestManaged_FinalisedOnceOnExitFailureAndCancel;
var
  Victim: TFiberTask;
begin
  GManagedBad := 0;

  GManagedDestroyed := 0;
  Victim := SpawnFiber(@ManagedFibre, Pointer(0));
  RunScheduler();
  AssertTrue('normal exit: the fibre completed', Victim.State = fsDone);
  ResetScheduler();
  AssertEquals('normal exit: the class instance destroyed exactly once',
    1, GManagedDestroyed);

  GManagedDestroyed := 0;
  Victim := SpawnFiber(@ManagedFibre, Pointer(1));
  RunScheduler();
  AssertTrue('failure: the fibre failed', Victim.State = fsFailed);
  ResetScheduler();
  AssertEquals('failure: the class instance destroyed exactly once',
    1, GManagedDestroyed);

  GManagedDestroyed := 0;
  GManagedVictim := SpawnFiber(@ManagedFibre, Pointer(2));
  Victim := GManagedVictim;
  SpawnFiber(@KickFibre, nil);
  RunScheduler();
  AssertTrue('cancellation: the fibre ended cancelled',
    Victim.State = fsCancelled);
  ResetScheduler();
  AssertEquals('cancellation: the class instance destroyed exactly once',
    1, GManagedDestroyed);

  GManagedVictim := nil;
  Victim := nil;
  AssertEquals('every fibre saw its own string', 0, GManagedBad);
end;

{ --- 5. cross-unit threadvar, closure, array and interface ------------------ }

threadvar
  GCloVal: Int32 = 0;
  GArr: array[0..3] of Int32;
  GIf: IGreeter;

var
  GCloProc: TSlotProc;
  GCrossOk: Int32;
  GCrossBad: Int32;

procedure CrossFibre(Arg: Pointer);
var
  Me, I: Int32;
  PArr, PCloVal, PHelper: Pointer;
begin
  Me := Int32(Arg);
  GCloVal := Me;
  for I := 0 to 3 do
    GArr[I] := Me * 10 + I;
  GIf := TGreeter.Create(Me);
  HelperVal := Me * 7;
  PArr := Pointer(@GArr[0]);
  PCloVal := Pointer(@GCloVal);
  PHelper := HelperSlotAddr();
  FiberYield();

  { The closure (defined in the test body) adds to GCloVal of the active
    fibre. }
  GCloProc();

  if (GCloVal = Me + 100) and (Pointer(@GCloVal) = PCloVal) then
    _AtomicAddInt32(@GCrossOk, 1)
  else
    _AtomicAddInt32(@GCrossBad, 1);
  if Pointer(@GArr[0]) <> PArr then
    _AtomicAddInt32(@GCrossBad, 1);
  for I := 0 to 3 do
    if GArr[I] <> Me * 10 + I then
      _AtomicAddInt32(@GCrossBad, 1);
  if GIf.Greet() <> Me then
    _AtomicAddInt32(@GCrossBad, 1);
  if (HelperVal <> Me * 7) or (HelperSlotAddr() <> PHelper) then
    _AtomicAddInt32(@GCrossBad, 1);
end;

procedure TThreadVarFibreTests.TestCrossUnitClosureArrayAndInterface;
begin
  GCrossOk := 0;
  GCrossBad := 0;
  GGreeterDestroyed := 0;
  GCloProc := procedure
    begin
      GCloVal := GCloVal + 100;
    end;
  SpawnFiber(@CrossFibre, Pointer(1));
  SpawnFiber(@CrossFibre, Pointer(2));
  RunScheduler();
  ResetScheduler();
  GCloProc := nil;
  AssertEquals('both fibres: closure, array, interface and cross-unit slot held',
    2, GCrossOk);
  AssertEquals('no expectation failed inside a fibre', 0, GCrossBad);
  AssertEquals('each fibre''s interface value was released at its exit',
    2, GGreeterDestroyed);
end;

{ --- 6. [NativeTLS] beside a fibre-local threadvar -------------------------- }

threadvar
  [NativeTLS] GNat: Int32 = 0;
  GLoc: Int32 = 0;

var
  GNatFirstOk: Boolean;
  GNatSecondOk: Boolean;

{ Spawned first.  Sets both variables, yields to the second fibre, then
  expects the second fibre's native write and its own fibre-local value. }
procedure NatFirst(Arg: Pointer);
begin
  GNat := 11;
  GLoc := 11;
  FiberYield();
  GNatFirstOk := (GNat = 22) and (GLoc = 11);
end;

{ Spawned second.  Expects the first fibre's native write (the same OS thread,
  so the same native slot) and a fresh fibre-local slot. }
procedure NatSecond(Arg: Pointer);
begin
  GNatSecondOk := (GNat = 11) and (GLoc = 0);
  GNat := 22;
  GLoc := 22;
  FiberYield();
  GNatSecondOk := GNatSecondOk and (GNat = 22) and (GLoc = 22);
end;

procedure TThreadVarFibreTests.TestNativeTLS_PerThreadWhileFibreLocalDiffers;
begin
  GNat := 0;
  GLoc := 0;
  GNatFirstOk := False;
  GNatSecondOk := False;
  SpawnFiber(@NatFirst, nil);
  SpawnFiber(@NatSecond, nil);
  RunScheduler();
  ResetScheduler();
  AssertTrue('first fibre: the native slot was shared with the second fibre, '
    + 'and its own fibre-local slot kept 11', GNatFirstOk);
  AssertTrue('second fibre: saw the native value 11 and a fresh fibre-local 0, '
    + 'and kept its own 22', GNatSecondOk);
  AssertEquals('the main thread sees the last native write made on its OS thread',
    22, GNat);
end;

{ --- 7. raw pthread root context has its own slot --------------------------- }

threadvar
  GRootV: Int32 = 3;

var
  GRootChildInit: Int32;
  GRootChildAddr: Pointer;

procedure RootThreadBody(Arg: Pointer);
begin
  { The pthread's first access attaches its own root context, which starts
    from the declared value, not from the main thread's 41. }
  if GRootV = 3 then
    GRootChildInit := 1
  else
    GRootChildInit := 0;
  GRootChildAddr := Pointer(@GRootV);
  GRootV := 9;
end;

procedure TThreadVarFibreTests.TestRootContext_RawPthreadHasItsOwnSlot;
var
  T: Int64;
  MainAddr: Pointer;
begin
  GRootChildInit := -1;
  GRootChildAddr := nil;
  GRootV := 41;
  MainAddr := Pointer(@GRootV);
  T := 0;
  AssertEquals('pthread_create succeeded', 0,
    pthread_create(@T, nil, Pointer(@RootThreadBody), nil));
  pthread_join(T, nil);
  AssertEquals('the new pthread started from the declared initial value',
    1, GRootChildInit);
  AssertTrue('the pthread''s root slot is not the main thread''s slot',
    GRootChildAddr <> MainAddr);
  AssertEquals('the pthread''s write did not reach the main thread', 41, GRootV);
end;

initialization
  RegisterTest(TThreadVarFibreTests);

end.
