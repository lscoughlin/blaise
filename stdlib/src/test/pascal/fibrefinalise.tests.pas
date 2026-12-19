{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for the managed-slot finalisers of fibre-local storage (card A6,
  docs/runtime-abi.adoc, "Managed slots and their finalisers").

  The x86-64 backend does not yet emit teardown records for FIBRE-LOCAL
  threadvars, so these tests build one by hand and register it through the
  same registry the compiler's records use: a TThreadVarNode-shaped record
  whose Registered word carries the fibre-local bit, armed with _ThreadVarArm,
  and a parameterless finaliser that finds "its variable" for the ACTIVE
  context (CtxActive) the way the generated access sequence finds a slot.  The
  variable is a string, a second string and a class instance whose destructor
  increments an atomic counter.

  Fibres run under the single-worker scheduler (deterministic).  The root
  tests use TThread threads.  Self-registers via the initialization section. }

unit FibreFinalise.Tests;

interface

uses
  blaise.testing, SysUtils, Classes, async.fibers, runtime.context;

type
  TFibreFinaliseTests = class(TTestCase)
  published
    procedure TestNormalExit_ReleasedOnce;
    procedure TestRaisedException_ReleasedOnce;
    procedure TestCancelled_ReleasedOnce;
    procedure TestFinaliser_AllocatesAndReadsAnotherSlot;
    procedure TestNeverArmed_FinaliserDoesNotRun;
    procedure TestFinaliseTwice_ReleasedOnce;
    procedure TestRootContext_FinalisedAtDetach;
    procedure TestRootContext_FinalisedAtThreadExit;
  end;

implementation

uses
  runtime.atomic;

procedure _ThreadVarArm(Node: Pointer); external name '_ThreadVarArm';

const
  TVN_FIBRE_LOCAL = 2;      { runtime.mem: the variable lives in the context }
  MAXSLOT = 16;

type
  { Same layout as runtime.mem TThreadVarNode. }
  TTestNode = record
    Next: Pointer;
    Fini: Pointer;
    Registered: Int64;
  end;

  TCounted = class
  public
    destructor Destroy; override;
  end;

var
  GNode: TTestNode;
  GNodeInit: Boolean;
  GNextSlot: Int64;
  GKeys: array[0..15] of Pointer;
  GStrA: array[0..15] of string;
  GStrB: array[0..15] of string;
  GObj: array[0..15] of TCounted;
  GDestroyed: Int64;
  GFiniCalls: Int64;
  GReadBack: string;
  GFiniSleeps: Boolean;
  GVictim: TFiberTask;
  GDetachOk: Boolean;
  GDestroyedAtDetach: Int64;

destructor TCounted.Destroy;
begin
  _AtomicAddInt64(@GDestroyed, 1);
  inherited Destroy();
end;

function FindSlot(AKey: Pointer): Int;
var
  I: Int;
begin
  Result := -1;
  I := 0;
  while I < MAXSLOT do
  begin
    if GKeys[I] = AKey then
      Exit(I);
    I := I + 1;
  end;
end;

{ The hand-built finaliser: releases the active context's copy and nils it,
  after allocating a string from another variable of the same context. }
procedure TestFini;
var
  I: Int;
  T: string;
begin
  I := FindSlot(Pointer(CtxActive()));
  if I < 0 then Exit;
  _AtomicAddInt64(@GFiniCalls, 1);
  T := 'fin:' + GStrB[I] + ':' + GStrA[I];
  GReadBack := T;
  GStrA[I] := '';
  GStrB[I] := '';
  GObj[I] := nil;
  if GFiniSleeps then
    FiberSleep(1);
end;

procedure ResetState;
var
  I: Int;
begin
  I := 0;
  while I < MAXSLOT do
  begin
    GKeys[I] := nil;
    GStrA[I] := '';
    GStrB[I] := '';
    GObj[I] := nil;
    I := I + 1;
  end;
  GNextSlot := 0;
  GDestroyed := 0;
  GFiniCalls := 0;
  GReadBack := '';
  GFiniSleeps := False;
  GDetachOk := False;
  GDestroyedAtDetach := -1;
  if not GNodeInit then
  begin
    GNode.Next := nil;
    GNode.Fini := Pointer(@TestFini);
    GNode.Registered := TVN_FIBRE_LOCAL;
    GNodeInit := True;
  end;
end;

{ Give the calling context a value in each variable and arm the record. }
procedure Touch;
var
  I: Int;
begin
  _ThreadVarArm(@GNode);
  I := Int(_AtomicAddInt64(@GNextSlot, 1));
  GKeys[I] := Pointer(CtxActive());
  GStrA[I] := 'alpha ' + IntToStr(I);
  GStrB[I] := 'beta';
  GObj[I] := TCounted.Create();
end;

procedure BodyNormal(AArg: Pointer);
begin
  Touch();
end;

procedure BodyRaise(AArg: Pointer);
begin
  Touch();
  raise Exception.Create('boom');
end;

procedure BodyCancel(AArg: Pointer);
begin
  Touch();
  FiberSleep(10000);
end;

procedure Canceller(AArg: Pointer);
begin
  FiberSleep(5);
  FiberCancel(GVictim);
end;

procedure BodyNeverArmed(AArg: Pointer);
begin
  { touches nothing }
end;

procedure BodyTwice(AArg: Pointer);
begin
  Touch();
  _ContextFinalise(CtxActive());
  _ContextFinalise(CtxActive());
end;

procedure TFibreFinaliseTests.TestNormalExit_ReleasedOnce;
var
  T: TFiberTask;
begin
  ResetState();
  T := SpawnFiber(@BodyNormal, nil);
  RunScheduler();
  AssertTrue('done', T.State = fsDone);
  AssertEquals('finaliser ran once', Int64(1), GFiniCalls);
  AssertEquals('object released once', Int64(1), GDestroyed);
  AssertEquals('string slot nilled', '', GStrA[0]);
  T := nil;
  ResetScheduler();
end;

procedure TFibreFinaliseTests.TestRaisedException_ReleasedOnce;
var
  T: TFiberTask;
begin
  ResetState();
  T := SpawnFiber(@BodyRaise, nil);
  RunScheduler();
  AssertTrue('failed', T.State = fsFailed);
  AssertEquals('message kept', 'boom', T.FailMessage);
  AssertEquals('finaliser ran once', Int64(1), GFiniCalls);
  AssertEquals('object released once', Int64(1), GDestroyed);
  T := nil;
  ResetScheduler();
end;

procedure TFibreFinaliseTests.TestCancelled_ReleasedOnce;
var
  K: TFiberTask;
begin
  ResetState();
  { The finaliser waits: it runs after cancellation was delivered and under
    the non-cancellable deferral, so it completes instead of being cancelled
    again. }
  GFiniSleeps := True;
  GVictim := SpawnFiber(@BodyCancel, nil);
  K := SpawnFiber(@Canceller, nil);
  RunScheduler();
  AssertTrue('cancelled', GVictim.State = fsCancelled);
  AssertEquals('finaliser ran once', Int64(1), GFiniCalls);
  AssertEquals('object released once', Int64(1), GDestroyed);
  GVictim := nil;
  K := nil;
  ResetScheduler();
end;

procedure TFibreFinaliseTests.TestFinaliser_AllocatesAndReadsAnotherSlot;
var
  T: TFiberTask;
begin
  ResetState();
  T := SpawnFiber(@BodyNormal, nil);
  RunScheduler();
  AssertEquals('read the other variable of the same context',
    'fin:beta:alpha 0', GReadBack);
  T := nil;
  ResetScheduler();
end;

procedure TFibreFinaliseTests.TestNeverArmed_FinaliserDoesNotRun;
var
  T: TFiberTask;
begin
  ResetState();
  T := SpawnFiber(@BodyNeverArmed, nil);
  RunScheduler();
  AssertTrue('done', T.State = fsDone);
  AssertEquals('no finaliser', Int64(0), GFiniCalls);
  T := nil;
  ResetScheduler();
end;

procedure TFibreFinaliseTests.TestFinaliseTwice_ReleasedOnce;
var
  T: TFiberTask;
begin
  ResetState();
  { The body finalises its own context twice; the root frame does it a third
    time on the way out. }
  T := SpawnFiber(@BodyTwice, nil);
  RunScheduler();
  AssertEquals('finaliser ran once', Int64(1), GFiniCalls);
  AssertEquals('object released once', Int64(1), GDestroyed);
  T := nil;
  ResetScheduler();
end;

{ --- root contexts ---------------------------------------------------------- }

type
  TDetachThread = class(TThread)
  protected
    procedure Execute; override;
  end;

  TExitThread = class(TThread)
  protected
    procedure Execute; override;
  end;

procedure TDetachThread.Execute;
begin
  Touch();
  GDetachOk := _CtxDetachCurrentThread();
  GDestroyedAtDetach := GDestroyed;
end;

procedure TExitThread.Execute;
begin
  Touch();
end;

procedure TFibreFinaliseTests.TestRootContext_FinalisedAtDetach;
var
  Th: TDetachThread;
begin
  ResetState();
  Th := TDetachThread.Create(False);
  Th.WaitFor();
  Th.Free();
  AssertTrue('detach released the root', GDetachOk);
  AssertEquals('released before detach returned', Int64(1), GDestroyedAtDetach);
  AssertEquals('finaliser ran once', Int64(1), GFiniCalls);
end;

procedure TFibreFinaliseTests.TestRootContext_FinalisedAtThreadExit;
var
  Th: TExitThread;
  N: Int;
begin
  ResetState();
  Th := TExitThread.Create(False);
  Th.WaitFor();
  Th.Free();
  { The exit hook runs as the thread ends; give it a bounded moment. }
  N := 0;
  while (GFiniCalls < 1) and (N < 200) do
  begin
    Sleep(10);
    N := N + 1;
  end;
  AssertEquals('finaliser ran once at exit', Int64(1), GFiniCalls);
  AssertEquals('object released once', Int64(1), GDestroyed);
end;

initialization
  RegisterTest(TFibreFinaliseTests);

end.
