{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ The caller-aware wait primitive that every blocking API builds on, and the
  shared-worker check.

  TWaitResult and IsSharedWorkerThread are the contract part
  (docs/concurrency-api.adoc); the flag IsSharedWorkerThread reports is set
  through SetSharedWorkerThread.  Everything else
  here (TWaitQueue, TWaiter, TOsCancelToken) is internal to the library.

  WHAT IT IS.  One FIFO queue of waiters (TWaitQueue, an intrusive linked list:
  enqueue, wake and unlink are O(1)).  A caller does
  Q.Wait(AMs) (or Q.Enqueue then TWaiter.Wait when it must register while
  holding its own lock).  Another thread or fibre calls Q.WakeOne / WakeAll.
  AMs < 0 waits without a deadline, 0 only polls, > 0 is a deadline in
  milliseconds.  The result is wrWoken, wrTimedOut, or the wait raises
  EFiberCancelled.  Every wait is a cancellation point.

  THE CALLER DECIDES HOW IT WAITS.
    * A scheduled fibre (CurrentFiberTask <> nil) records its task in the
      waiter and parks through FiberParkCurrent; a waker resumes it through
      FiberResume, which routes to the task's own pool.  The worker is freed.
      A timed fibre wait parks through FiberParkCurrentTimed: the task joins
      its worker's own timer heap (the one FiberSleep uses), so the scheduler
      sees the wait (the single-worker RunScheduler sleeps to the deadline
      rather than reporting a stall) and there is no timer thread.  The
      deadline and a FiberResume race for one claim on the task's park word,
      so the fibre is resumed exactly once.
    * Any other caller (a dedicated fibre, an attached root context: an OS
      thread that is not a scheduled fibre) blocks the OS thread on the
      per-OS park seam (_ParkWait/_ParkWake: futex, _umtx_op, a bucketed
      condition variable, WaitOnAddress).  A word is bumped by whoever
      changes the waiter's state, so the sleeper cannot miss it.
    * Before an OS-thread block, IsSharedWorkerThread is checked; if true the
      wait raises EBlockingWaitError and leaves the queue unchanged.

  FIFO AND ATOMIC REMOVAL (decision Y1).  Waiters of both kinds share the
  one queue and are served strictly in arrival order.  Every state change of
  a waiter (waiting -> woken, timed out or cancelled) and every removal from
  the queue happens under the queue's lock, and a waiter leaves the waiting
  state at most once.  Consequences, which the tests pin down:
    * A Wake chooses a waiter and marks it woken inside the lock.  A timeout
      that fires in the same instant finds the waiter no longer waiting and
      does nothing: the waiter reports wrWoken and consumes the wakeup.
    * Conversely, a timeout that got there first removes the waiter before
      Wake can see it, so Wake picks the next waiter.  A wakeup is never
      delivered to a waiter that has left the queue.
    * Cancellation (decision C3): a waiter whose fibre (FiberCancel) or OS
      context (TOsCancelToken.RequestCancel) has a pending cancellation is
      skipped by Wake, which removes it and signals it.  If the cancel
      instead lands after Wake already chose the waiter, the departing waiter
      hands the wakeup on to the next waiter before it raises.  So a
      cancelled waiter never swallows a wakeup.
    * EFiberCancelled is delivered once (B1's CancelDelivered for fibres, the
      token's Delivered for OS contexts).  A later wait while unwinding
      blocks normally.  Inside NonCancellable (fibre) or the token's
      EnterNonCancellable (OS context) a pending cancel stays pending and is
      raised by the first wait after the block.
  The signal of a state change (FiberResume or the word bump) is issued after
  the lock is released, by the one thread that made the change; a fibre that
  leaves the wait because of a change made by another thread first waits for
  that signal to have been issued, so no resume can land on a fibre that has
  moved on to a different wait.

  THE OS CONTEXT'S CANCEL FLAG.  A fibre has TFiberTask.Cancelled; an OS
  context has no task, so its owner (the thread handle, cards C1 and C3)
  creates one TOsCancelToken per OS thread, installs it with
  SetOsCancelToken, and calls RequestCancel from Terminate.  RequestCancel
  sets the flag and interrupts the thread's current wait through the park
  word.  Without a token an OS wait is not cancellable.

  SHARED WORKERS (card B4).  A thread that runs a shared pool's worker loop is
  marked (async.fibers sets the flag for the batch and restores the previous
  value).  A blocking OS-thread wait on a marked thread raises
  EBlockingWaitError in a debug build.  In a release build (no --debug leak
  tracker, detected when the first pool starts) the wait is not refused:
  SharedWorkerBlockCount is incremented and the wait proceeds.  Nothing
  compensates with a spare worker.  Detection covers only blocking that goes
  through this queue and the runtime's own primitives; an arbitrary foreign
  blocking call is not detected.

  The mutex built on this queue is async.mutex (TMutex). }

unit async.wait;

interface

uses
  SysUtils, generics.collections, async.errors, async.fibers;

type
  { How a timed wait ended.  A cancelled wait raises EFiberCancelled. }
  TWaitResult = (wrWoken, wrTimedOut);

{ True while the calling OS thread is acting as a shared-pool worker.  A
  blocking OS-thread wait checks it and raises EBlockingWaitError. }
function IsSharedWorkerThread(): Boolean;

{ Set or clear the calling thread's shared-worker flag.  Card B4 calls this
  when a shared-pool worker thread starts and stops. }
procedure SetSharedWorkerThread(AValue: Boolean);

{ Blocking OS-thread waits on a shared worker that a release build counted
  (and let proceed) instead of raising. }
function SharedWorkerBlockCount: Int64;

{ The check every OS-thread blocking primitive outside the wait queue makes
  before it blocks (card B4; TEvent.WaitFor, TThread.WaitFor): on a marked
  thread it raises EBlockingWaitError in raise mode, else counts the block.
  An unmarked thread is unchanged. }
procedure CheckBlockingWait;

type
  TWaitQueue = class;
  TWaiter = class;

  { The cancellation state of one OS context (see the unit header). }
  TOsCancelToken = class
  private
    FMtx: array[0..7] of Int64;
    FRequested: Boolean;
    FDelivered: Boolean;
    FNoCancelDepth: Int32;
    FPolls: Boolean;                 { set for a CancelOnTerminate facade only }
    [Unretained] FWaiter: TWaiter;   { the wait in progress, or nil }
  public
    constructor Create;
    destructor Destroy; override;
    { Request cancellation; interrupts the wait in progress (any thread). }
    procedure RequestCancel;
    { True while a request is pending: requested, not yet delivered, and not
      inside a non-cancellable block. }
    function Pending: Boolean;
    function Requested: Boolean;
    { Delivers the pending request once: True when one was pending (it is now
      delivered, and the caller raises EFiberCancelled).  For a wait that parks
      outside TWaitQueue (TEvent), which polls the token instead of being woken
      through the park word. }
    function TakeCancel: Boolean;
    { Marks the token of a CancelOnTerminate facade: only such a thread's
      TEvent waits poll it.  Other tokens (root contexts, dedicated handles)
      leave TEvent's park unchanged. }
    procedure SetPolls;
    function Polls: Boolean;
    procedure EnterNonCancellable;
    procedure LeaveNonCancellable;
  end;

  { One registration in a TWaitQueue; a waiter is used for one wait. }
  TWaiter = class
  public
    [Unretained] FQueue: TWaitQueue;
    FTask: TFiberTask;        { the parked fibre; nil for an OS-context wait }
    FToken: Pointer;          { the OS context's TOsCancelToken, or nil }
    FState: Int32;            { WS_*; changed only under the queue lock }
    FSignalled: Boolean;      { a thread other than the owner changed FState }
    FSignalDone: Int32;       { atomic: that thread has issued its signal }
    FWord: Int32;             { atomic generation word of the OS park }
    FDeadlineNs: Int64;       { absolute deadline of a timed fibre wait }
    FNext: TWaiter;           { queue links; owned by the queue, under its lock }
    [Unretained] FPrev: TWaiter;
    FLinked: Boolean;
    FGrantWins: Boolean;      { a committed transfer completes before cancellation }
    constructor Create(AQueue: TWaitQueue; ATask: TFiberTask;
      AToken: Pointer);
    { Block until woken, timed out (AMs >= 0) or cancelled. }
    function Wait(AMs: Int64): TWaitResult;
    { The owner's cancellation is pending (read by Wake, under the lock). }
    function CancelPending: Boolean;
    procedure Signal;
    function WaitFibre(AMs: Int64): TWaitResult;
    function WaitOs(AMs: Int64): TWaitResult;
    procedure AwaitSignal;
    procedure SettleAfterCancel;
    procedure DeliverCancel;
  end;

  { A FIFO queue of waiters of both kinds. }
  TWaitQueue = class
  private
    FMtx: array[0..7] of Int64;
    { Intrusive FIFO: head (strong, via FNext), tail (unretained).  Pop,
      push and unlink are O(1); a queue can hold 100000 waiters. }
    FHead: TWaiter;
    [Unretained] FTail: TWaiter;
    FCount: Int;
  public
    constructor Create;
    destructor Destroy; override;
    { Register the caller as the last waiter without waiting yet. }
    function Enqueue(AWaiter: TWaiter = nil): TWaiter;
    { Claim the next live waiter, holding the queue lock on success.
      FinishWake publishes the transfer and unlocks before signalling. }
    function ClaimWake: TWaiter;
    procedure FinishWake(AWaiter: TWaiter);
    { Enqueue, then wait.  AMs < 0: no deadline. }
    function Wait(AMs: Int64): TWaitResult;
    { Wake the first waiter that is not cancelled.  False when none. }
    function WakeOne: Boolean;
    { Wake every waiter, in arrival order.  Returns how many were woken. }
    function WakeAll: Int;
    { Waiters registered and still waiting. }
    function Count: Int;
    procedure Lock;
    procedure Unlock;
    procedure RemoveLocked(AWaiter: TWaiter);
  end;

{ Install (or clear, with nil) the cancel token of the calling OS thread.  The
  caller keeps the token alive while it is installed. }
procedure SetOsCancelToken(AToken: TOsCancelToken);
function OsCancelToken(): TOsCancelToken;

implementation

uses
  runtime.atomic, runtime.thread;

{ The per-OS park seam (rtl.platform.layout.<os>): _ParkWait blocks while the
  32-bit word at AAddr equals AExpected, for at most the RELATIVE timespec at
  ATs (never nil), and may return early. }
procedure _ParkWait(AAddr: Pointer; AExpected: Int32; ATs: Pointer);
  external name '_ParkWait';
procedure _ParkWake(AAddr: Pointer; ACount: Int32);
  external name '_ParkWake';

const
  WS_WAITING   = 0;
  WS_WOKEN     = 1;
  WS_TIMEDOUT  = 2;
  WS_CANCELLED = 3;

  PARK_CAP_NS = Int64(3600) * Int64(1000000000);   { longest single sleep }

type
  TWaitTimeSpec = record
    Sec: Int64;
    NSec: Int64;
  end;

threadvar
  { Describe the OS thread, so native TLS. }
  [NativeTLS] GOsToken: Pointer;

var
  { Blocking OS-thread waits on a shared worker that a release build counted.
    Atomic. }
  GSharedWorkerBlocks: Int32;

{ The shared-worker mark lives in async.fibers (the scheduler loops set it and
  async.wait depends on async.fibers, not the reverse). }
function IsSharedWorkerThread(): Boolean;
begin
  Result := FiberSharedWorker();
end;

procedure SetSharedWorkerThread(AValue: Boolean);
begin
  SetFiberSharedWorker(AValue);
end;

function SharedWorkerBlockCount: Int64;
begin
  Result := Int64(_AtomicAddInt32(@GSharedWorkerBlocks, 0));
end;

procedure CheckBlockingWait;
begin
  if IsSharedWorkerThread() then
  begin
    if SharedWorkerRaises() then
      raise EBlockingWaitError.Create(
        'blocking OS-thread wait on a shared-pool worker thread');
    _AtomicAddInt32(@GSharedWorkerBlocks, 1);
  end;
end;

procedure SetOsCancelToken(AToken: TOsCancelToken);
begin
  GOsToken := Pointer(AToken);
end;

function OsCancelToken(): TOsCancelToken;
begin
  Result := TOsCancelToken(GOsToken);
end;

{ Sleep on AWord while it still equals ASeen, for at most ANs nanoseconds. }
procedure ParkFor(AWord: Pointer; ASeen: Int32; ANs: Int64);
var
  Ts: TWaitTimeSpec;
begin
  if ANs < 1 then
    ANs := 1;
  if ANs > PARK_CAP_NS then
    ANs := PARK_CAP_NS;
  Ts.Sec := ANs div Int64(1000000000);
  Ts.NSec := ANs mod Int64(1000000000);
  _ParkWait(AWord, ASeen, @Ts);
end;

function FibreCancelPending(ATask: TFiberTask): Boolean;
begin
  Result := ATask.Cancelled and (not ATask.CancelDelivered) and
            (ATask.NoCancelDepth = 0);
end;

{ --- TOsCancelToken --------------------------------------------------------- }

constructor TOsCancelToken.Create;
begin
  pthread_mutex_init(@Self.FMtx[0], nil);
  Self.FRequested := False;
  Self.FDelivered := False;
  Self.FNoCancelDepth := 0;
  Self.FPolls := False;
  Self.FWaiter := nil;
end;

destructor TOsCancelToken.Destroy;
begin
  pthread_mutex_destroy(@Self.FMtx[0]);
  inherited Destroy();
end;

procedure TOsCancelToken.RequestCancel;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FRequested := True;
  if (Self.FWaiter <> nil) and (Self.FNoCancelDepth = 0) then
  begin
    _AtomicAddInt32(@Self.FWaiter.FWord, 1);
    _ParkWake(@Self.FWaiter.FWord, 1);
  end;
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

function TOsCancelToken.Pending: Boolean;
begin
  Result := Self.FRequested and (not Self.FDelivered) and
            (Self.FNoCancelDepth = 0);
end;

function TOsCancelToken.Requested: Boolean;
begin
  Result := Self.FRequested;
end;

procedure TOsCancelToken.SetPolls;
begin
  Self.FPolls := True;
end;

function TOsCancelToken.Polls: Boolean;
begin
  Result := Self.FPolls;
end;

function TOsCancelToken.TakeCancel: Boolean;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Result := Self.FRequested and (not Self.FDelivered) and
            (Self.FNoCancelDepth = 0);
  if Result then
    Self.FDelivered := True;
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

procedure TOsCancelToken.EnterNonCancellable;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FNoCancelDepth := Self.FNoCancelDepth + 1;
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

procedure TOsCancelToken.LeaveNonCancellable;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FNoCancelDepth := Self.FNoCancelDepth - 1;
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

{ --- TWaiter ---------------------------------------------------------------- }

constructor TWaiter.Create(AQueue: TWaitQueue; ATask: TFiberTask;
  AToken: Pointer);
begin
  Self.FQueue := AQueue;
  Self.FTask := ATask;
  Self.FToken := AToken;
  Self.FState := WS_WAITING;
  Self.FSignalled := False;
  Self.FSignalDone := 0;
  Self.FWord := 0;
  Self.FDeadlineNs := 0;
  Self.FNext := nil;
  Self.FPrev := nil;
  Self.FLinked := False;
end;

function TWaiter.CancelPending: Boolean;
begin
  if Self.FTask <> nil then
    Result := FibreCancelPending(Self.FTask)
  else if Self.FToken <> nil then
    Result := TOsCancelToken(Self.FToken).Pending()
  else
    Result := False;
end;

{ Issue the signal for a state change this thread made (queue lock already
  released). }
procedure TWaiter.Signal;
begin
  if Self.FTask <> nil then
  begin
    FiberResume(Self.FTask);
    _AtomicAddInt32(@Self.FSignalDone, 1);
  end
  else
  begin
    _AtomicAddInt32(@Self.FWord, 1);
    _ParkWake(@Self.FWord, 1);
  end;
end;

{ A fibre left the wait because another thread changed its state: wait for
  that thread's FiberResume to have been issued, then clear a notification
  that arrived after the fibre had stopped parking (PK_NOTIFIED = 3), so it
  cannot make a later park return early. }
procedure TWaiter.AwaitSignal;
begin
  while _AtomicAddInt32(@Self.FSignalDone, 0) = 0 do
    FiberYield();
  _AtomicCASPtr(@Self.FTask.ParkState, Pointer(3), Pointer(0));
end;

procedure TWaiter.DeliverCancel;
var
  Tok: TOsCancelToken;
begin
  if Self.FTask <> nil then
    Self.FTask.CancelDelivered := True
  else if Self.FToken <> nil then
  begin
    Tok := TOsCancelToken(Self.FToken);
    pthread_mutex_lock(@Tok.FMtx[0]);
    Tok.FDelivered := True;
    pthread_mutex_unlock(@Tok.FMtx[0]);
  end;
  raise EFiberCancelled.Create('fiber cancelled');
end;

{ The fibre was resumed by FiberCancel (FiberParkCurrent raised): leave the
  queue, and hand a wakeup that had already chosen this waiter to the next. }
procedure TWaiter.SettleAfterCancel;
var
  HandOn, Sig: Boolean;
begin
  Self.FQueue.Lock();
  HandOn := False;
  if Self.FState = WS_WAITING then
  begin
    Self.FQueue.RemoveLocked(Self);
    Self.FState := WS_CANCELLED;
  end
  else
    HandOn := Self.FState = WS_WOKEN;
  Sig := Self.FSignalled;
  Self.FQueue.Unlock();
  if Sig then
    Self.AwaitSignal();
  if HandOn then
    Self.FQueue.WakeOne();
end;

function TWaiter.WaitFibre(AMs: Int64): TWaitResult;
var
  T: TFiberTask;
  S: Int32;
  Rem: Int64;
begin
  T := Self.FTask;
  if AMs > 0 then
    Self.FDeadlineNs := MonotonicNowNs() + AMs * Int64(1000000);
  begin
    while True do
    begin
      Self.FQueue.Lock();
      if Self.FState <> WS_WAITING then
      begin
        Self.FQueue.Unlock();
        Break;
      end;
      if FibreCancelPending(T) then
      begin
        Self.FQueue.RemoveLocked(Self);
        Self.FState := WS_CANCELLED;
        Self.FQueue.Unlock();
        Break;
      end;
      Rem := 0;
      if AMs > 0 then
        Rem := Self.FDeadlineNs - MonotonicNowNs();
      if (AMs = 0) or ((AMs > 0) and (Rem <= 0)) then
      begin
        { The deadline passed with the waiter still waiting: leave the queue
          here, under the lock, so a Wake cannot choose it afterwards.  A Wake
          that chose it first left FState <> WS_WAITING (handled above). }
        Self.FQueue.RemoveLocked(Self);
        Self.FState := WS_TIMEDOUT;
        Self.FQueue.Unlock();
        Break;
      end;
      Self.FQueue.Unlock();
      try
        if AMs > 0 then
          FiberParkCurrentTimed((Rem + Int64(999999)) div Int64(1000000))
        else if Self.FGrantWins then
          FiberParkShielded()
        else
          FiberParkCurrent();
      except
        on E: EFiberCancelled do
        begin
          Self.SettleAfterCancel();
          raise;
        end;
      end;
    end;
    { FState is final.  Another thread's change must be signalled first. }
    if Self.FSignalled then
      Self.AwaitSignal();
    S := Self.FState;
    if S = WS_CANCELLED then
      Self.DeliverCancel();
    if FibreCancelPending(T) and not (Self.FGrantWins and (S = WS_WOKEN)) then
    begin
      if S = WS_WOKEN then
        Self.FQueue.WakeOne();
      Self.DeliverCancel();
    end;
    if S = WS_WOKEN then
      Result := wrWoken
    else
      Result := wrTimedOut;
  end;
end;

function TWaiter.WaitOs(AMs: Int64): TWaitResult;
var
  Tok: TOsCancelToken;
  Seen: Int32;
  DeadlineNs, Rem: Int64;
  S: Int32;
begin
  if IsSharedWorkerThread() then
  begin
    if SharedWorkerRaises() then
    begin
      Self.FQueue.Lock();
      if Self.FState = WS_WAITING then
      begin
        Self.FQueue.RemoveLocked(Self);
        Self.FState := WS_CANCELLED;
      end;
      Self.FQueue.Unlock();
      raise EBlockingWaitError.Create(
        'blocking OS-thread wait on a shared-pool worker thread');
    end;
    { Release build: count the wait and let it proceed. }
    _AtomicAddInt32(@GSharedWorkerBlocks, 1);
  end;
  Tok := TOsCancelToken(Self.FToken);
  DeadlineNs := 0;
  if AMs > 0 then
    DeadlineNs := MonotonicNowNs() + AMs * Int64(1000000);
  if Tok <> nil then
  begin
    pthread_mutex_lock(@Tok.FMtx[0]);
    Tok.FWaiter := Self;
    pthread_mutex_unlock(@Tok.FMtx[0]);
  end;
  try
    while True do
    begin
      Seen := _AtomicAddInt32(@Self.FWord, 0);
      Self.FQueue.Lock();
      if Self.FState <> WS_WAITING then
      begin
        Self.FQueue.Unlock();
        Break;
      end;
      if (Tok <> nil) and Tok.Pending() then
      begin
        Self.FQueue.RemoveLocked(Self);
        Self.FState := WS_CANCELLED;
        Self.FQueue.Unlock();
        Break;
      end;
      Rem := PARK_CAP_NS;
      if AMs = 0 then
        Rem := 0
      else if AMs > 0 then
        Rem := DeadlineNs - MonotonicNowNs();
      if (AMs >= 0) and (Rem <= 0) then
      begin
        Self.FQueue.RemoveLocked(Self);
        Self.FState := WS_TIMEDOUT;
        Self.FQueue.Unlock();
        Break;
      end;
      Self.FQueue.Unlock();
      ParkFor(@Self.FWord, Seen, Rem);
    end;
  finally
    if Tok <> nil then
    begin
      pthread_mutex_lock(@Tok.FMtx[0]);
      Tok.FWaiter := nil;
      pthread_mutex_unlock(@Tok.FMtx[0]);
    end;
  end;
  S := Self.FState;
  if S = WS_CANCELLED then
    Self.DeliverCancel();
  if (Tok <> nil) and Tok.Pending() and
     not (Self.FGrantWins and (S = WS_WOKEN)) then
  begin
    if S = WS_WOKEN then
      Self.FQueue.WakeOne();
    Self.DeliverCancel();
  end;
  if S = WS_WOKEN then
    Result := wrWoken
  else
    Result := wrTimedOut;
end;

function TWaiter.Wait(AMs: Int64): TWaitResult;
begin
  if Self.FTask <> nil then
    Result := Self.WaitFibre(AMs)
  else
    Result := Self.WaitOs(AMs);
end;

{ --- TWaitQueue ------------------------------------------------------------- }

constructor TWaitQueue.Create;
begin
  pthread_mutex_init(@Self.FMtx[0], nil);
  Self.FHead := nil;
  Self.FTail := nil;
  Self.FCount := 0;
end;

destructor TWaitQueue.Destroy;
var
  W: TWaiter;
begin
  { unlink iteratively: dropping the head would otherwise release the whole
    chain recursively }
  while Self.FHead <> nil do
  begin
    W := Self.FHead;
    Self.FHead := W.FNext;
    W.FNext := nil;
    W.FPrev := nil;
    W.FLinked := False;
  end;
  Self.FTail := nil;
  pthread_mutex_destroy(@Self.FMtx[0]);
  inherited Destroy();
end;

procedure TWaitQueue.Lock;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
end;

procedure TWaitQueue.Unlock;
begin
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

procedure TWaitQueue.RemoveLocked(AWaiter: TWaiter);
var
  P, N: TWaiter;
begin
  if not AWaiter.FLinked then Exit;
  P := AWaiter.FPrev;
  N := AWaiter.FNext;
  if P <> nil then
    P.FNext := N
  else
    Self.FHead := N;
  if N <> nil then
    N.FPrev := P
  else
    Self.FTail := P;
  AWaiter.FNext := nil;
  AWaiter.FPrev := nil;
  AWaiter.FLinked := False;
  Self.FCount := Self.FCount - 1;
end;

function TWaitQueue.Enqueue(AWaiter: TWaiter): TWaiter;
var
  W: TWaiter;
  Tok: TOsCancelToken;
begin
  W := AWaiter;
  if W = nil then
    W := TWaiter.Create(Self, CurrentFiberTask(), nil);
  if W.FTask = nil then
  begin
    { through a local: a call result cast straight to Pointer is never
      released, which leaked a count on the thread's token per wait }
    Tok := OsCancelToken();
    W.FToken := Pointer(Tok);
  end;
  Self.Lock();
  W.FPrev := Self.FTail;
  if Self.FTail <> nil then
    Self.FTail.FNext := W
  else
    Self.FHead := W;
  Self.FTail := W;
  W.FLinked := True;
  Self.FCount := Self.FCount + 1;
  Self.Unlock();
  Result := W;
end;

function TWaitQueue.Wait(AMs: Int64): TWaitResult;
var
  W: TWaiter;
begin
  W := Self.Enqueue();
  Result := W.Wait(AMs);
end;

function TWaitQueue.ClaimWake: TWaiter;
begin
  while True do
  begin
    Self.Lock();
    Result := Self.FHead;
    if Result = nil then
    begin
      Self.Unlock();
      Exit;
    end;
    Self.RemoveLocked(Result);
    if not Result.CancelPending() then
      Exit;
    Result.FState := WS_CANCELLED;
    Result.FSignalled := True;
    Self.Unlock();
    Result.Signal();
  end;
end;

procedure TWaitQueue.FinishWake(AWaiter: TWaiter);
begin
  AWaiter.FState := WS_WOKEN;
  AWaiter.FSignalled := True;
  Self.Unlock();
  AWaiter.Signal();
end;

function TWaitQueue.WakeOne: Boolean;
var
  W: TWaiter;
begin
  W := Self.ClaimWake();
  Result := W <> nil;
  if Result then
    Self.FinishWake(W);
end;

function TWaitQueue.WakeAll: Int;
begin
  Result := 0;
  while Self.WakeOne() do
    Result := Result + 1;
end;

function TWaitQueue.Count: Int;
begin
  Self.Lock();
  Result := Self.FCount;
  Self.Unlock();
end;

end.
