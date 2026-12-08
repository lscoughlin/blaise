{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for Classes.TThread and Classes.TEvent.  TThread: its lifetime rule (releasing the last reference
  terminates and joins a running thread; FreeOnTerminate opts into the
  thread holding its own reference) and the misuse it reports.  The
  end-to-end runs, including the destroy-on-the-worker path, are in the
  compiler's cp.test.e2e.threading.  Self-registers via the initialization
  section.  TEvent: auto and manual reset, timeouts, and a wait woken from
  another thread.  CancelOnTerminate: the default (Terminate only sets the
  flag) and the cancel mode (a wait the thread is in raises EFiberCancelled
  once), for TEvent waits, wait-queue waits and FreeOnTerminate threads.
  Every wait is bounded: a result is read before a release, so a failed
  expectation fails instead of hanging. }

unit Thread.Tests;

interface

uses
  blaise.testing, async.wait, Classes, SysUtils, async.thread, async.fibers;

type
  TThreadTests = class(TTestCase)
  published
    procedure TestFreeOnTerminate_DefaultsToFalse;
    procedure TestFreeOnTerminate_SetBeforeStart_Accepted;
    procedure TestFreeOnTerminate_SetAfterStart_Raises;
    procedure TestFreeOnTerminate_SetInSubclassConstructor_Accepted;
    procedure TestWaitFor_FromTheThreadItself_Raises;
    procedure TestRelease_AfterExecuteBegan_TerminatesAndJoins;
    procedure TestFacade_ReportsItselfThroughCurrentThread;
    procedure TestFacade_SameOsThreadAcrossAWait;
    procedure TestFacade_FreeOnTerminate_DestroysOnItsOwn;
    procedure TestFacade_Terminate_OnlySetsTheFlag;
    procedure TestCancelOnTerminate_DefaultsToFalse;
    procedure TestCancelOnTerminate_SetAfterStart_Raises;
    procedure TestCancelOnTerminate_DefaultMode_EventWaitSeesOnlyTheFlag;
    procedure TestCancelOnTerminate_EventWait_RaisesOnce;
    procedure TestCancelOnTerminate_TerminateBeforeFirstWait_Delivers;
    procedure TestCancelOnTerminate_UncaughtCancel_EndsTheThread;
    procedure TestCancelOnTerminate_WaitQueueWait_RaisesOnce;
    procedure TestCancelOnTerminate_FreeOnTerminate_DefaultMode;
    procedure TestCancelOnTerminate_FreeOnTerminate_CancelMode;
    procedure TestCancelOnTerminate_PollingOnlyForTheFacade;
  end;

  TEventTests = class(TTestCase)
  published
    procedure TestAutoReset_InitiallySet_SignalsOnce;
    procedure TestManualReset_StaysSet_UntilReset;
    procedure TestWaitFor_NeverSet_TimesOut;
    procedure TestSetEvent_FromAnotherThread_WakesAnInfiniteWait;
    procedure TestManualReset_SetEvent_WakesEveryWaiter;
    procedure TestAutoReset_SetTwiceBeforeAWait_SignalsOnce;
  end;

implementation

type
  TIdleThread = class(TThread)
  protected
    procedure Execute; override;
  end;

  { Calls WaitFor on itself and records whether it raised. }
  TSelfWaitThread = class(TThread)
  protected
    procedure Execute; override;
  public
    Raised: Boolean;
  end;

  { Loops until Terminated; reports through globals, since the instance is
    gone by the time the test looks. }
  TLoopThread = class(TThread)
  protected
    procedure Execute; override;
  end;

  { The Delphi idiom: FreeOnTerminate set in the constructor, after
    inherited Create(False) -- the thread has not started yet then. }
  TSelfFreeingThread = class(TThread)
  protected
    procedure Execute; override;
  public
    Accepted: Boolean;
    constructor Create;
  end;

  { Sleeps, records that it ran, then sets GEvent. }
  TSetterThread = class(TThread)
  protected
    procedure Execute; override;
  end;

  { Waits on GEvent without a timeout and records the result. }
  TWaiterThread = class(TThread)
  protected
    procedure Execute; override;
  public
    Outcome: TWaitResult;
  end;

  { Records CurrentThread() as seen inside Execute. }
  TSelfIdThread = class(TThread)
  protected
    procedure Execute; override;
  end;

  { Records the OS thread id before and after a timed wait. }
  TOsIdThread = class(TThread)
  protected
    procedure Execute; override;
  end;

  { Counts its destruction. }
  TCountedThread = class(TThread)
  public
    destructor Destroy; override;
  end;

  { Waits on GQ without a limit and records how the wait ended. }
  TQueueWaitThread = class(TThread)
  protected
    procedure Execute; override;
  end;

  { Waits on GCancelEvent inside while not Terminated (the default-mode case). }
  TFlagEventThread = class(TThread)
  protected
    procedure Execute; override;
  end;

  { Waits once on GCancelEvent, catches the cancellation, then makes a second
    bounded wait while unwinding. }
  TCancelEventThread = class(TThread)
  protected
    procedure Execute; override;
  end;

  { Waits once on GCancelEvent with no handler: an unhandled cancellation
    ends the thread. }
  TUncaughtEventThread = class(TThread)
  protected
    procedure Execute; override;
  end;

  { Records whether its thread's TEvent waits poll the cancel token. }
  TProbeThread = class(TThread)
  protected
    procedure Execute; override;
  end;

  { FreeOnTerminate: waits on GCancelEvent inside while not Terminated;
    counts its destruction. }
  TFreeEventThread = class(TThread)
  protected
    procedure Execute; override;
  public
    destructor Destroy; override;
  end;

var
  GSeen: IThread;
  GTid1, GTid2: Int64;
  GDestroyed: Boolean;
  GQ: TWaitQueue;
  GWaitEnded: Boolean;
  GWaitRaised: Boolean;
  GEvent: TEvent;
  SetterRan: Boolean;
  SelfFreeingDone: Boolean;
  LoopStarted: Boolean;
  LoopSawTerminated: Boolean;
  GCancelEvent: TEvent;
  GFlagWaits: Int;
  GFlagRaised: Int;
  GCancelRaised: Int;
  GCancelSecondDone: Boolean;
  GCancelSecondTimedOut: Boolean;
  GFreeDestroyed: Boolean;
  GProbeWatched: Boolean;

function pthread_self: Int64; external name 'pthread_self';

procedure TSelfIdThread.Execute;
begin
  GSeen := CurrentThread()
end;

procedure TOsIdThread.Execute;
var
  Q: TWaitQueue;
begin
  GTid1 := pthread_self();
  Q := TWaitQueue.Create();
  Q.Wait(30);
  Q.Free();
  GTid2 := pthread_self()
end;

destructor TCountedThread.Destroy;
begin
  GDestroyed := True;
  inherited Destroy()
end;

procedure TQueueWaitThread.Execute;
begin
  try
    GQ.Wait(-1)
  except
    on E: Exception do
      GWaitRaised := True
  end;
  GWaitEnded := True
end;

procedure TIdleThread.Execute;
begin
end;

procedure TSelfWaitThread.Execute;
begin
  try
    Self.WaitFor();
  except
    on E: Exception do
      Self.Raised := True
  end
end;

constructor TSelfFreeingThread.Create;
begin
  inherited Create(False);
  try
    Self.FreeOnTerminate := True;
    Self.Accepted := True
  except
    on E: Exception do
      Self.Accepted := False
  end
end;

procedure TSelfFreeingThread.Execute;
begin
  SelfFreeingDone := Self.Accepted
end;

procedure TLoopThread.Execute;
var
  I: Int;
begin
  LoopStarted := True;
  I := 0;
  while not Self.Terminated do
  begin
    I := I + 1;
    if I > 2000000000 then
      break
  end;
  LoopSawTerminated := Self.Terminated
end;

procedure TFlagEventThread.Execute;
begin
  try
    while not Self.Terminated do
    begin
      GCancelEvent.WaitFor(INFINITE);
      GFlagWaits := GFlagWaits + 1
    end
  except
    on E: EFiberCancelled do
      GFlagRaised := GFlagRaised + 1
  end
end;

procedure TCancelEventThread.Execute;
begin
  try
    GCancelEvent.WaitFor(INFINITE)
  except
    on E: EFiberCancelled do
      GCancelRaised := GCancelRaised + 1
  end;
  GCancelSecondTimedOut := GCancelEvent.WaitFor(20) = wrTimeout;
  GCancelSecondDone := True
end;

procedure TUncaughtEventThread.Execute;
begin
  GCancelEvent.WaitFor(INFINITE)
end;

destructor TFreeEventThread.Destroy;
begin
  GFreeDestroyed := True;
  inherited Destroy()
end;

procedure TFreeEventThread.Execute;
begin
  try
    while not Self.Terminated do
      GCancelEvent.WaitFor(INFINITE)
  except
    on E: EFiberCancelled do
      GCancelRaised := GCancelRaised + 1
  end
end;

procedure TProbeThread.Execute;
begin
  GProbeWatched := OsCancelWatched()
end;

procedure TSetterThread.Execute;
begin
  Sleep(50);
  SetterRan := True;
  GEvent.SetEvent()
end;

procedure TWaiterThread.Execute;
begin
  Self.Outcome := GEvent.WaitFor(INFINITE)
end;

procedure TThreadTests.TestFreeOnTerminate_DefaultsToFalse;
var
  T: TIdleThread;
begin
  T := TIdleThread.Create(True);
  AssertFalse('default', T.FreeOnTerminate)
end;

procedure TThreadTests.TestFreeOnTerminate_SetBeforeStart_Accepted;
var
  T: TIdleThread;
begin
  T := TIdleThread.Create(True);
  T.FreeOnTerminate := True;
  AssertTrue('set', T.FreeOnTerminate);
  T.FreeOnTerminate := False;
  AssertFalse('cleared', T.FreeOnTerminate)
end;

procedure TThreadTests.TestFreeOnTerminate_SetAfterStart_Raises;
var
  T: TIdleThread;
  Raised: Boolean;
begin
  T := TIdleThread.Create(False);
  Raised := False;
  try
    T.FreeOnTerminate := True
  except
    on E: Exception do
      Raised := True
  end;
  AssertTrue('raised', Raised);
  AssertFalse('unchanged', T.FreeOnTerminate)
end;

procedure TThreadTests.TestFreeOnTerminate_SetInSubclassConstructor_Accepted;
var
  T: TSelfFreeingThread;
  I: Int;
begin
  SelfFreeingDone := False;
  T := TSelfFreeingThread.Create();
  T := nil;
  { the thread frees itself; wait for it to report, up to two seconds }
  I := 0;
  while (not SelfFreeingDone) and (I < 200) do
  begin
    Sleep(10);
    I := I + 1
  end;
  AssertTrue('accepted in the constructor', SelfFreeingDone)
end;

procedure TThreadTests.TestWaitFor_FromTheThreadItself_Raises;
var
  T: TSelfWaitThread;
begin
  T := TSelfWaitThread.Create(False);
  T.WaitFor();
  AssertTrue('raised', T.Raised)
end;

procedure TThreadTests.TestRelease_AfterExecuteBegan_TerminatesAndJoins;
var
  T: TLoopThread;
begin
  LoopStarted := False;
  LoopSawTerminated := False;
  T := TLoopThread.Create(False);
  while not LoopStarted do ;
  { the last reference: Destroy terminates the loop and joins the thread,
    so its result is visible once the assignment returns }
  T := nil;
  AssertTrue('terminated and joined', LoopSawTerminated)
end;

procedure TThreadTests.TestFacade_ReportsItselfThroughCurrentThread;
var
  T: TSelfIdThread;
  AsHandle: IThread;
begin
  GSeen := nil;
  T := TSelfIdThread.Create(True);
  AsHandle := T;
  AssertFalse('not started', AsHandle.Finished);
  AsHandle.Start();
  AsHandle.WaitFor();
  AssertTrue('finished through the handle', AsHandle.Finished);
  AssertTrue('Execute saw a handle', GSeen <> nil);
  AssertTrue('CurrentThread() is the TThread''s IThread', GSeen = AsHandle);
  AssertFalse('not the calling thread''s handle', CurrentThread() = AsHandle);
  GSeen := nil;
  AsHandle := nil
end;

procedure TThreadTests.TestFacade_SameOsThreadAcrossAWait;
var
  T: TOsIdThread;
begin
  GTid1 := 0;
  GTid2 := 0;
  T := TOsIdThread.Create(False);
  T.WaitFor();
  AssertTrue('Execute ran', GTid1 <> 0);
  AssertTrue('same OS thread at the end', GTid1 = GTid2);
  AssertTrue('its own OS thread', GTid1 <> pthread_self())
end;

procedure TThreadTests.TestFacade_FreeOnTerminate_DestroysOnItsOwn;
var
  T: TCountedThread;
  I: Int;
begin
  GDestroyed := False;
  T := TCountedThread.Create(True);
  T.FreeOnTerminate := True;
  T.Start();
  T := nil;
  I := 0;
  while (not GDestroyed) and (I < 200) do
  begin
    Sleep(10);
    I := I + 1
  end;
  AssertTrue('destroyed by the thread itself', GDestroyed)
end;

procedure TThreadTests.TestFacade_Terminate_OnlySetsTheFlag;
var
  T: TQueueWaitThread;
  I: Int;
begin
  GQ := TWaitQueue.Create();
  GWaitEnded := False;
  GWaitRaised := False;
  T := TQueueWaitThread.Create(False);
  { let the thread reach its wait, then terminate it }
  Sleep(50);
  T.Terminate();
  AssertTrue('flag set', T.Terminated);
  Sleep(100);
  AssertFalse('the wait was not interrupted', GWaitEnded);
  AssertFalse('not finished', T.Finished);
  { release the wait by hand; the thread then ends without an exception }
  I := 0;
  while (not GWaitEnded) and (I < 2000) do
  begin
    GQ.WakeAll();
    Sleep(1);
    I := I + 1
  end;
  T.WaitFor();
  AssertTrue('wait ended normally', GWaitEnded);
  AssertFalse('no cancellation raised', GWaitRaised);
  AssertTrue('finished', T.Finished);
  T := nil;
  GQ.Free()
end;

{ Waits up to AMs milliseconds for T to finish, without releasing anything;
  returns whether it finished. }
function PollFinished(T: TThread; AMs: Int): Boolean;
var
  I: Int;
begin
  I := 0;
  while (not T.Finished) and (I < AMs) do
  begin
    Sleep(1);
    I := I + 1
  end;
  Result := T.Finished
end;

{ Releases GCancelEvent (bounded) until T finishes, then joins it.  Tests call
  this after they have read the outcome they expect, so a failed expectation
  never leaves a thread blocked for the join in Destroy. }
procedure SettleThread(T: TThread);
var
  I: Int;
begin
  I := 0;
  while (not T.Finished) and (I < 2000) do
  begin
    GCancelEvent.SetEvent();
    Sleep(1);
    I := I + 1
  end;
  if T.Finished then
    T.WaitFor()
end;

{ Starts a FreeOnTerminate thread, terminates it and drops the owner's
  reference, then reports whether it had freed itself before any release. }
function RunFreeOnTerminateOnce(ACancelMode: Boolean): Boolean;
var
  T: TFreeEventThread;
  I: Int;
begin
  GFreeDestroyed := False;
  T := TFreeEventThread.Create(True);
  T.FreeOnTerminate := True;
  T.CancelOnTerminate := ACancelMode;
  T.Start();
  Sleep(50);
  T.Terminate();
  T := nil;
  Sleep(100);
  Result := GFreeDestroyed;
  I := 0;
  while (not GFreeDestroyed) and (I < 2000) do
  begin
    GCancelEvent.SetEvent();
    Sleep(1);
    I := I + 1
  end
end;

procedure TThreadTests.TestCancelOnTerminate_DefaultsToFalse;
var
  T: TIdleThread;
begin
  T := TIdleThread.Create(True);
  AssertFalse('default', T.CancelOnTerminate)
end;

procedure TThreadTests.TestCancelOnTerminate_SetAfterStart_Raises;
var
  T: TIdleThread;
  Raised: Boolean;
begin
  T := TIdleThread.Create(False);
  Raised := False;
  try
    T.CancelOnTerminate := True
  except
    on E: Exception do
      Raised := True
  end;
  AssertTrue('raised', Raised);
  AssertFalse('unchanged', T.CancelOnTerminate)
end;

procedure TThreadTests.TestCancelOnTerminate_DefaultMode_EventWaitSeesOnlyTheFlag;
var
  T: TFlagEventThread;
  Blocked: Boolean;
begin
  GCancelEvent := TEvent.Create(False, False);
  GFlagWaits := 0;
  GFlagRaised := 0;
  T := TFlagEventThread.Create(False);
  Sleep(50);
  T.Terminate();
  Sleep(100);
  { read the outcome before releasing the wait }
  Blocked := not T.Finished;
  SettleThread(T);
  AssertTrue('flag set', T.Terminated);
  AssertTrue('the event wait was not interrupted', Blocked);
  AssertTrue('the wait returned normally, once', GFlagWaits = 1);
  AssertTrue('no cancellation raised', GFlagRaised = 0);
  AssertTrue('finished', T.Finished);
  T := nil
end;

procedure TThreadTests.TestCancelOnTerminate_EventWait_RaisesOnce;
var
  T: TCancelEventThread;
  EndedBeforeRelease: Boolean;
begin
  GCancelEvent := TEvent.Create(False, False);
  GCancelRaised := 0;
  GCancelSecondDone := False;
  GCancelSecondTimedOut := False;
  T := TCancelEventThread.Create(True);
  T.CancelOnTerminate := True;
  T.Start();
  Sleep(50);
  T.Terminate();
  EndedBeforeRelease := PollFinished(T, 1000);
  SettleThread(T);
  AssertTrue('the cancelled wait ended the thread, no release needed', EndedBeforeRelease);
  AssertTrue('terminated stays set', T.Terminated);
  AssertTrue('raised exactly once', GCancelRaised = 1);
  AssertTrue('a later wait completed', GCancelSecondDone);
  AssertTrue('a later wait blocks normally (times out)', GCancelSecondTimedOut);
  T := nil
end;

procedure TThreadTests.TestCancelOnTerminate_TerminateBeforeFirstWait_Delivers;
var
  T: TCancelEventThread;
  EndedBeforeRelease: Boolean;
begin
  GCancelEvent := TEvent.Create(False, False);
  GCancelRaised := 0;
  GCancelSecondDone := False;
  GCancelSecondTimedOut := False;
  T := TCancelEventThread.Create(True);
  T.CancelOnTerminate := True;
  T.Terminate();
  T.Start();
  EndedBeforeRelease := PollFinished(T, 1000);
  SettleThread(T);
  AssertTrue('delivered at the first wait, no release needed', EndedBeforeRelease);
  AssertTrue('raised exactly once', GCancelRaised = 1);
  AssertTrue('a later wait blocks normally (times out)', GCancelSecondTimedOut);
  T := nil
end;

procedure TThreadTests.TestCancelOnTerminate_UncaughtCancel_EndsTheThread;
var
  T: TUncaughtEventThread;
  EndedBeforeRelease: Boolean;
begin
  GCancelEvent := TEvent.Create(False, False);
  T := TUncaughtEventThread.Create(True);
  T.CancelOnTerminate := True;
  T.Start();
  Sleep(50);
  T.Terminate();
  EndedBeforeRelease := PollFinished(T, 1000);
  SettleThread(T);
  AssertTrue('an unhandled cancellation ends the thread', EndedBeforeRelease);
  AssertTrue('finished', T.Finished);
  T := nil
end;

procedure TThreadTests.TestCancelOnTerminate_WaitQueueWait_RaisesOnce;
var
  T: TQueueWaitThread;
  EndedBeforeRelease: Boolean;
  I: Int;
begin
  GQ := TWaitQueue.Create();
  GWaitEnded := False;
  GWaitRaised := False;
  T := TQueueWaitThread.Create(True);
  T.CancelOnTerminate := True;
  T.Start();
  Sleep(50);
  T.Terminate();
  EndedBeforeRelease := PollFinished(T, 1000);
  I := 0;
  while (not T.Finished) and (I < 2000) do
  begin
    GQ.WakeAll();
    Sleep(1);
    I := I + 1
  end;
  if T.Finished then
    T.WaitFor();
  AssertTrue('the queue wait ended without a release', EndedBeforeRelease);
  AssertTrue('the wait ended', GWaitEnded);
  AssertTrue('the wait raised the cancellation', GWaitRaised);
  T := nil;
  GQ.Free()
end;

procedure TThreadTests.TestCancelOnTerminate_PollingOnlyForTheFacade;
var
  Facade: TProbeThread;
  Plain: TProbeThread;
begin
  { a root context has a token, but its TEvent waits keep the unchanged park }
  CurrentThread();
  AssertFalse('root context does not poll', OsCancelWatched());
  { a facade without CancelOnTerminate has no token, so it does not poll }
  GProbeWatched := True;
  Plain := TProbeThread.Create(True);
  Plain.Start();
  Plain.WaitFor();
  AssertFalse('default facade does not poll', GProbeWatched);
  { a facade with CancelOnTerminate polls }
  GProbeWatched := False;
  Facade := TProbeThread.Create(True);
  Facade.CancelOnTerminate := True;
  Facade.Start();
  Facade.WaitFor();
  AssertTrue('CancelOnTerminate facade polls', GProbeWatched);
  Plain := nil;
  Facade := nil
end;

procedure TThreadTests.TestCancelOnTerminate_FreeOnTerminate_DefaultMode;
var
  Early: Boolean;
begin
  GCancelEvent := TEvent.Create(False, False);
  GCancelRaised := 0;
  Early := RunFreeOnTerminateOnce(False);
  AssertFalse('the wait was not interrupted by Terminate', Early);
  AssertTrue('freed itself once released', GFreeDestroyed);
  AssertTrue('no cancellation raised', GCancelRaised = 0)
end;

procedure TThreadTests.TestCancelOnTerminate_FreeOnTerminate_CancelMode;
var
  Early: Boolean;
begin
  GCancelEvent := TEvent.Create(False, False);
  GCancelRaised := 0;
  Early := RunFreeOnTerminateOnce(True);
  AssertTrue('freed itself after the cancellation, no release needed', Early);
  AssertTrue('raised exactly once', GCancelRaised = 1)
end;

procedure TEventTests.TestAutoReset_InitiallySet_SignalsOnce;
var
  E: TEvent;
begin
  E := TEvent.Create(False, True);
  AssertTrue('first wait signalled', E.WaitFor(0) = wrSignaled);
  AssertTrue('the wait reset it', E.WaitFor(0) = wrTimeout)
end;

procedure TEventTests.TestManualReset_StaysSet_UntilReset;
var
  E: TEvent;
begin
  E := TEvent.Create(True, False);
  AssertTrue('starts clear', E.WaitFor(0) = wrTimeout);
  E.SetEvent();
  AssertTrue('set', E.WaitFor(0) = wrSignaled);
  AssertTrue('still set', E.WaitFor(0) = wrSignaled);
  E.ResetEvent();
  AssertTrue('reset', E.WaitFor(0) = wrTimeout)
end;

procedure TEventTests.TestWaitFor_NeverSet_TimesOut;
var
  E: TEvent;
begin
  E := TEvent.Create(False, False);
  AssertTrue('timed out', E.WaitFor(30) = wrTimeout)
end;

procedure TEventTests.TestSetEvent_FromAnotherThread_WakesAnInfiniteWait;
var
  T: TSetterThread;
  R: TWaitResult;
begin
  GEvent := TEvent.Create(False, False);
  SetterRan := False;
  T := TSetterThread.Create(False);
  R := GEvent.WaitFor(INFINITE);
  AssertTrue('signalled', R = wrSignaled);
  AssertTrue('only after the setter ran', SetterRan);
  T := nil;
  GEvent := nil
end;

procedure TEventTests.TestManualReset_SetEvent_WakesEveryWaiter;
var
  A, B: TWaiterThread;
begin
  GEvent := TEvent.Create(True, False);
  A := TWaiterThread.Create(False);
  B := TWaiterThread.Create(False);
  Sleep(30);
  GEvent.SetEvent();
  A.WaitFor();
  B.WaitFor();
  AssertTrue('first waiter', A.Outcome = wrSignaled);
  AssertTrue('second waiter', B.Outcome = wrSignaled);
  GEvent := nil
end;

procedure TEventTests.TestAutoReset_SetTwiceBeforeAWait_SignalsOnce;
var
  E: TEvent;
begin
  E := TEvent.Create(False, False);
  E.SetEvent();
  E.SetEvent();
  AssertTrue('signalled', E.WaitFor(0) = wrSignaled);
  AssertTrue('once', E.WaitFor(0) = wrTimeout)
end;

initialization
  RegisterTest(TThreadTests);
  RegisterTest(TEventTests);

end.
