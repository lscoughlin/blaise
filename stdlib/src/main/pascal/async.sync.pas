{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit async.sync;

// L1 of the fiber runtime (docs/async-networking-design.adoc, [#scheduler],
// "Fiber-aware synchronisation").  Each object keeps its state under a BRIEF
// pthread_mutex that is never held across a suspension, and waits through the
// shared caller-aware wait queue (async.wait, card B2).  The caller decides how
// it waits:
//
//   * a scheduled fibre parks and frees its worker;
//   * any other caller (a dedicated fibre, an attached root context: an OS
//     thread that is not a scheduled fibre) blocks its OS thread.
//
// Every wait is a cancellation point: a pending cancellation raises
// EFiberCancelled once, at the wait that observes it (card B1, and the token
// of an OS context).  A waiter that is cancelled leaves the queue; the object's
// state, not the wakeup, is the truth, so the object stays usable.
//
//   * TFiberMutex      — mutual exclusion (a wrapper over TMutex, card B3).
//   * TFiberEvent      — a one-to-many signal (manual- or auto-reset).
//   * TFiberWaitGroup  — join on a dynamic set of callers (Add/Done/Wait).
//   * TChannel<T>      — a Go-style bounded/unbounded hand-off channel.
//   * TTaskGroup       — a nursery: children are cancelled on the first
//                        failure, and a deadline or a Wait timeout cancels the
//                        stragglers again at each expiry (card B7).  A group
//                        with neither a deadline nor a timeout still waits
//                        forever: Wait returns only when every child finishes.
//
// Wakeups are issued while the object's own lock is held, so a broadcast is
// atomic with the state it publishes.  A wakeup is only a hint to re-check
// that state: a waiter that is woken but finds nothing to take re-registers,
// and a wakeup handed on by a cancelled waiter is never lost, because the
// state remains set for the next waiter.
//
// NATIVE BACKEND ONLY (async.fibers pulls in the inline-asm context leaf).

interface

uses
  SysUtils, generics.collections, async.fibers, async.fibers.context,
  async.mutex, async.wait;

type
  { Former private FIFO of parked fibres (park/resume handshake).  No object in
    this unit uses it any more: every object waits through async.wait's
    TWaitQueue (card B6).  Kept declared so that the interface is unchanged. }
  TWaiterQueue = class
  private
    FItems: TQueue<TFiberTask>;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Push(ATask: TFiberTask);
    function Pop: TFiberTask;      { nil when empty }
    function Count: Int;
  end;

  { Fiber-aware mutual exclusion: a thin wrapper over async.mutex's TMutex
    (card B3).  Lock parks a fibre (or blocks an OS-thread caller) while the
    mutex is held; Unlock hands it to the first waiter, FIFO.  NOT recursive;
    a re-lock by the owner or an Unlock by a non-owner raises EMutexError. }
  TFiberMutex = class
  private
    FInner: TMutex;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Lock;
    procedure Unlock;
  end;

  { Event.  Wait blocks (parks a fibre, blocks an OS-thread caller) until a
    Signal.  With auto-reset, Signal releases exactly one waiter and the event
    stays unset; a Signal with no waiter is latched for the next Wait.
    Otherwise Signal releases all current waiters and latches set (Wait then
    returns immediately until Reset).  Wait raises EFiberCancelled when the
    caller is cancelled; the event stays usable. }
  TFiberEvent = class
  private
    FMtx: array[0..7] of Int64;
    FSet: Boolean;          { manual: latched; auto: a signal no waiter took }
    FHinted: Int;           { auto: wakeups handed to waiters, not yet taken }
    FGen: Int;              { manual: bumped by every Signal }
    FAutoReset: Boolean;
    FWaiters: TWaitQueue;
  public
    constructor Create(AAutoReset: Boolean = False);
    destructor Destroy; override;
    procedure Wait;
    procedure Signal;
    procedure Reset;
  end;

  { Wait group (Go sync.WaitGroup / a latch).  Add raises the counter, Done
    lowers it, Wait blocks until it reaches zero (parks a fibre, blocks an
    OS-thread caller).  Wait raises EFiberCancelled when the caller is
    cancelled. }
  TFiberWaitGroup = class
  private
    FMtx: array[0..7] of Int64;
    FCount: Int;
    FGen: Int;                    { bumped each time the count reaches zero }
    FWaiters: TWaitQueue;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Add(ADelta: Int);
    procedure Done;
    procedure Wait;
  end;

  { Structured-concurrency nursery (design [#scheduler-cancellation]).  Owns a
    dynamic set of child fibers; Wait joins them all, cancelling every child on
    the first failure or when the optional deadline elapses; Free joins and
    cancels any stragglers so no fiber leaks by construction.

    Spawn takes a plain procedure + an untyped Pointer argument, exactly like
    SpawnFiber; the overload that takes a closure (TSpawnProc) is the
    anonymous-method form (docs/anonymous-methods-design.adoc).  Intended use
    (30 s deadline, 0 = none):

      Group := TTaskGroup.Create(30000);
      try
        for I := 0 to N - 1 do
          Group.Spawn(AtFireOne, IntPtr I);
        Group.Wait;
      finally
        Group.Free;
      end;

    Must be driven from inside a fiber (it parks the caller in Wait). }
  { Closure-typed child entry for the anonymous-method Spawn overload
    (docs/anonymous-methods-design.adoc, Phase 7).  The closure's environment
    lives on the heap, so a loop that spawns with a BLOCK-SCOPED var captures
    a distinct per-iteration value; capturing the routine-level loop variable
    shares one env and every child observes its final value (the documented
    trap). }
  TSpawnProc = reference to procedure;

  TTaskGroup = class;   { forward — TSpawnBox back-references the group }

  { Heap box holding a closure child's fat value: the ARC-managed field keeps
    the closure's environment alive from Spawn until the group frees its box
    list (the group always outlives its children by construction). }
  TSpawnBox = class
  public
    [Unretained] Group: TTaskGroup;  { back-ref; the group owns the box }
    Proc: TSpawnProc;
  end;

  TTaskGroup = class
  private
    FMtx: array[0..7] of Int64;
    FChildren: TList<TFiberTask>;
    FBoxes: TList<TSpawnBox>;     { closure children's boxes — retained until Destroy }
    FRemaining: Int;          { real children not yet finished }
    FWaiter: TFiberTask;          { the fiber parked in Wait, or nil }
    FDeadlineMs: Int64;           { 0 = no deadline }
    FDeadlineTask: TFiberTask;    { the deadline watchdog fiber, or nil }
    FFailed: Boolean;
    FFailMessage: string;
    FWatchMs: Int64;              { watchdog interval: the deadline, else the Wait timeout; 0 = none }
    procedure ChildFinished(AFailed: Boolean; const AMsg: string);
    procedure CancelAll;
  public
    constructor Create(ADeadlineMs: Int64 = 0);
    destructor Destroy; override;
    { Spawn a child fiber running AProc(AArg) under this group. }
    function Spawn(AProc: TFiberProc; AArg: Pointer): TFiberTask; overload;
    { Spawn a child fiber running the closure AProc under this group.  The
      closure (and its captured environment) is kept alive by the group until
      the group is freed. }
    function Spawn(AProc: TSpawnProc): TFiberTask; overload;
    { Park until every child has finished, or cancel all children on the first
      failure or when the deadline elapses, then return.  Returns True if all
      children completed successfully, False if any failed or the deadline
      fired.  A group with no deadline waits without limit. }
    function Wait: Boolean; overload;
    { As Wait, with a timeout for a group with no deadline.  ATimeoutMs <= 0
      means no limit.  When the timeout expires with children still running,
      the group cancels them again (a second delivery) and keeps waiting; it
      does not fail the group.  A deadline, when set, takes precedence. }
    function Wait(ATimeoutMs: Int64): Boolean; overload;
    { True once a child failed (message in FailMessage) or the deadline fired. }
    property Failed: Boolean read FFailed;
    property FailMessage: string read FFailMessage;
  end;

  { Go-style channel of T.  Capacity 0 or more: Send blocks when the buffer is
    full (bounded backpressure), Recv blocks when it is empty.  A capacity of
    -1 means unbounded (Send never blocks).  Either side may be a fibre or an
    OS-thread caller; a blocked caller raises EFiberCancelled when cancelled.
    Close wakes every blocked sender and receiver. }
  TChannel<T> = class
  private
    FMtx: array[0..7] of Int64;
    FBuf: TQueue<T>;
    FCap: Int;                { >= 0 bounded, < 0 unbounded }
    FClosed: Boolean;
    FSenders: TWaitQueue;         { blocked because full }
    FReceivers: TWaitQueue;       { blocked because empty }
  public
    constructor Create(ACapacity: Int = 0);
    destructor Destroy; override;
    { Send AValue, parking while the channel is full.  Returns False if the
      channel is closed. }
    function Send(const AValue: T): Boolean;
    { Receive into AValue, parking while empty.  Returns False if the channel
      is closed AND drained. }
    function Recv(out AValue: T): Boolean;
    { Close the channel: wakes all parked senders/receivers.  Further Sends
      fail; Recv drains the buffer then fails. }
    procedure Close;
    function Count: Int;
  end;

implementation

uses
  runtime.thread;

{ --- TWaiterQueue --------------------------------------------------------- }

constructor TWaiterQueue.Create;
begin
  Self.FItems := TQueue<TFiberTask>.Create();
end;

destructor TWaiterQueue.Destroy;
begin
  Self.FItems.Free();
  inherited Destroy();
end;

procedure TWaiterQueue.Push(ATask: TFiberTask);
begin
  Self.FItems.Enqueue(ATask);
end;

function TWaiterQueue.Pop: TFiberTask;
begin
  if Self.FItems.Count = 0 then
    Exit(nil);
  Result := Self.FItems.Dequeue();
end;

function TWaiterQueue.Count: Int;
begin
  Result := Self.FItems.Count;
end;

{ --- TFiberMutex ---------------------------------------------------------- }

constructor TFiberMutex.Create;
begin
  Self.FInner := TMutex.Create();
end;

destructor TFiberMutex.Destroy;
begin
  Self.FInner.Free();
  inherited Destroy();
end;

procedure TFiberMutex.Lock;
begin
  Self.FInner.Lock();
end;

procedure TFiberMutex.Unlock;
begin
  Self.FInner.Unlock();
end;

{ --- TFiberEvent ---------------------------------------------------------- }

constructor TFiberEvent.Create(AAutoReset: Boolean);
begin
  pthread_mutex_init(@Self.FMtx[0], nil);
  Self.FSet := False;
  Self.FHinted := 0;
  Self.FGen := 0;
  Self.FAutoReset := AAutoReset;
  Self.FWaiters := TWaitQueue.Create();
end;

destructor TFiberEvent.Destroy;
begin
  pthread_mutex_destroy(@Self.FMtx[0]);
  Self.FWaiters.Free();
  inherited Destroy();
end;

{ Auto-reset: a waiter takes a latched signal (FSet) or a wakeup that was
  handed to a waiter and not yet taken (FHinted).  A waiter woken by a hint
  re-checks, so a hint taken by a barging caller sends it back to sleep.  A
  hint whose waiter was cancelled stays counted, so the next Wait takes it.
  Manual-reset: a waiter returns only when a Signal has bumped FGen since it
  registered; a wakeup that carries no Signal (handed on by a cancelled
  waiter) makes it register again. }
procedure TFiberEvent.Wait;
var
  W: TWaiter;
  Gen: Int;
begin
  while True do
  begin
    pthread_mutex_lock(@Self.FMtx[0]);
    if Self.FAutoReset then
    begin
      if Self.FSet then
      begin
        Self.FSet := False;
        pthread_mutex_unlock(@Self.FMtx[0]);
        Exit;
      end;
      if Self.FHinted > 0 then
      begin
        Self.FHinted := Self.FHinted - 1;
        pthread_mutex_unlock(@Self.FMtx[0]);
        Exit;
      end;
    end
    else if Self.FSet then
    begin
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit;
    end;
    Gen := Self.FGen;
    W := Self.FWaiters.Enqueue();
    pthread_mutex_unlock(@Self.FMtx[0]);
    W.Wait(-1);
    if not Self.FAutoReset then
    begin
      pthread_mutex_lock(@Self.FMtx[0]);
      if Self.FGen <> Gen then
      begin
        pthread_mutex_unlock(@Self.FMtx[0]);
        Exit;
      end;
      pthread_mutex_unlock(@Self.FMtx[0]);
    end;
  end;
end;

procedure TFiberEvent.Signal;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  if Self.FAutoReset then
  begin
    { Hand one wakeup to the first live waiter; with none, latch the signal.
      The count is taken under the lock, before any waiter can run again. }
    if Self.FWaiters.WakeOne() then
      Self.FHinted := Self.FHinted + 1
    else
      Self.FSet := True;
  end
  else
  begin
    Self.FSet := True;
    Self.FGen := Self.FGen + 1;
    Self.FWaiters.WakeAll();
  end;
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

procedure TFiberEvent.Reset;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FSet := False;
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

{ --- TFiberWaitGroup ------------------------------------------------------ }

constructor TFiberWaitGroup.Create;
begin
  pthread_mutex_init(@Self.FMtx[0], nil);
  Self.FCount := 0;
  Self.FGen := 0;
  Self.FWaiters := TWaitQueue.Create();
end;

destructor TFiberWaitGroup.Destroy;
begin
  pthread_mutex_destroy(@Self.FMtx[0]);
  Self.FWaiters.Free();
  inherited Destroy();
end;

procedure TFiberWaitGroup.Add(ADelta: Int);
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FCount := Self.FCount + ADelta;
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

procedure TFiberWaitGroup.Done;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FCount := Self.FCount - 1;
  if Self.FCount <= 0 then
  begin
    { Reached zero: release every waiter, under the lock, with the count. }
    Self.FGen := Self.FGen + 1;
    Self.FWaiters.WakeAll();
  end;
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

{ A waiter returns once the count has reached zero since it registered (FGen
  moved).  A wakeup without that change (handed on by a cancelled waiter) makes
  it register again. }
procedure TFiberWaitGroup.Wait;
var
  W: TWaiter;
  Gen: Int;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  if Self.FCount <= 0 then
  begin
    pthread_mutex_unlock(@Self.FMtx[0]);
    Exit;
  end;
  Gen := Self.FGen;
  W := Self.FWaiters.Enqueue();
  pthread_mutex_unlock(@Self.FMtx[0]);
  while True do
  begin
    W.Wait(-1);
    pthread_mutex_lock(@Self.FMtx[0]);
    if Self.FGen <> Gen then
    begin
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit;
    end;
    W := Self.FWaiters.Enqueue();
    pthread_mutex_unlock(@Self.FMtx[0]);
  end;
end;

{ --- TTaskGroup ----------------------------------------------------------- }

type
  { Per-child record captured for the plain-procedure trampoline (boxes the
    group + user proc + arg on the heap). }
  PTaskGroupChild = ^TTaskGroupChild;
  TTaskGroupChild = record
    Group: TTaskGroup;
    Proc: TFiberProc;
    Arg: Pointer;
  end;

{ Forward: the group marks a deadline internally. }
procedure TaskGroupTripDeadline(AGroup: TTaskGroup); forward;

{ The deadline watchdog fiber: sleep the interval, then trip (see
  TaskGroupTripDeadline), and repeat for as long as children remain.  The
  first trip is the first delivery; each later trip is a second delivery to
  any straggler that swallowed the previous one.  Cancelled (by the group
  completing first) it just unwinds. }
procedure TaskGroupDeadlineEntry(AArg: Pointer);
var
  G: TTaskGroup;
begin
  G := TTaskGroup(AArg);
  { blaise-guard: ignore BL-2005 - a cancelled fiber ends here by design. }
  try
    while True do
    begin
      FiberSleep(G.FWatchMs);
      TaskGroupTripDeadline(G);
    end;
  except
    on E: EFiberCancelled do
      ;   { the group finished first and cancelled us }
  end;
end;

{ The fiber body a CLOSURE child runs: AArg is the TSpawnBox (borrowed — the
  group's box list holds the strong reference).  Failure reporting mirrors
  TaskGroupChildEntry. }
procedure TaskGroupClosureEntry(AArg: Pointer);
var
  Box: TSpawnBox;
  G: TTaskGroup;
  Failed: Boolean;
  Msg: string;
begin
  Box := TSpawnBox(AArg);
  G := Box.Group;
  Failed := False;
  Msg := '';
  { blaise-guard: ignore BL-2005 - a cancelled fiber ends here by design. }
  try
    Box.Proc();
  except
    on E: EFiberCancelled do
      ;   { cancellation is a normal, non-failing end for a child }
    on E: Exception do
    begin
      Failed := True;
      Msg := E.Message;
    end;
  end;
  G.ChildFinished(Failed, Msg);
end;

{ The fiber body every child runs: invoke the user proc under a root frame,
  report success/failure to the group, and free the boxed child record.  A
  child cancelled via CancelAll unwinds through EFiberCancelled here and is
  reported as a (benign) completion, not a failure. }
procedure TaskGroupChildEntry(AArg: Pointer);
var
  C: PTaskGroupChild;
  G: TTaskGroup;
  UserProc: TFiberProc;
  UserArg: Pointer;
  Failed: Boolean;
  Msg: string;
begin
  C := PTaskGroupChild(AArg);
  G := C^.Group;
  UserProc := C^.Proc;
  UserArg := C^.Arg;
  Failed := False;
  Msg := '';
  { blaise-guard: ignore BL-2005 - a cancelled fiber ends here by design. }
  try
    UserProc(UserArg);
  except
    on E: EFiberCancelled do
      ;   { cancellation is a normal, non-failing end for a child }
    on E: Exception do
    begin
      Failed := True;
      Msg := E.Message;
    end;
  end;
  FreeMem(C);
  G.ChildFinished(Failed, Msg);
end;

constructor TTaskGroup.Create(ADeadlineMs: Int64);
begin
  pthread_mutex_init(@Self.FMtx[0], nil);
  Self.FChildren := TList<TFiberTask>.Create();
  Self.FBoxes := TList<TSpawnBox>.Create();
  Self.FRemaining := 0;
  Self.FWaiter := nil;
  Self.FDeadlineMs := ADeadlineMs;
  Self.FDeadlineTask := nil;
  Self.FFailed := False;
  Self.FWatchMs := 0;
end;

destructor TTaskGroup.Destroy;
begin
  { Free joins + cancels stragglers: cancel every unfinished child so the run
    can drain, then release.  Wait (if the caller used it) has usually already
    drained them; this is the belt-and-braces path for the try/finally idiom. }
  Self.CancelAll();
  pthread_mutex_destroy(@Self.FMtx[0]);
  Self.FChildren.Free();
  Self.FBoxes.Free();
  inherited Destroy();
end;

function TTaskGroup.Spawn(AProc: TFiberProc; AArg: Pointer): TFiberTask;
var
  C: PTaskGroupChild;
  T: TFiberTask;
begin
  C := GetMem(SizeOf(TTaskGroupChild));
  C^.Group := Self;
  C^.Proc := AProc;
  C^.Arg := AArg;
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FRemaining := Self.FRemaining + 1;
  pthread_mutex_unlock(@Self.FMtx[0]);
  T := SpawnFiber(@TaskGroupChildEntry, C);
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FChildren.Add(T);
  pthread_mutex_unlock(@Self.FMtx[0]);
  Result := T;
end;

function TTaskGroup.Spawn(AProc: TSpawnProc): TFiberTask;
var
  Box: TSpawnBox;
  T: TFiberTask;
begin
  Box := TSpawnBox.Create();
  Box.Group := Self;
  Box.Proc := AProc;
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FBoxes.Add(Box);
  Self.FRemaining := Self.FRemaining + 1;
  pthread_mutex_unlock(@Self.FMtx[0]);
  T := SpawnFiber(@TaskGroupClosureEntry, Pointer(Box));
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FChildren.Add(T);
  pthread_mutex_unlock(@Self.FMtx[0]);
  Result := T;
end;

{ Every call cancels every child.  FiberCancel is the first delivery (a no-op
  for a child already cancelled); FiberCancelAgain is the second delivery to a
  child that already took the first and is still running (a no-op for a child
  that has not yet been delivered, or is inside NonCancellable). }
procedure TTaskGroup.CancelAll;
var
  I: Int;
  Snapshot: TList<TFiberTask>;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Snapshot := TList<TFiberTask>.Create();
  try
    for I := 0 to Self.FChildren.Count - 1 do
      Snapshot.Add(Self.FChildren[I]);
    pthread_mutex_unlock(@Self.FMtx[0]);
    for I := 0 to Snapshot.Count - 1 do
    begin
      FiberCancel(Snapshot[I]);
      FiberCancelAgain(Snapshot[I]);
    end;
  finally
    Snapshot.Free();
  end;
end;

{ Called by the watchdog when the interval elapses with children still
  running.  For a group with a deadline the first trip marks the failure.
  Every trip cancels the remaining children again. }
procedure TaskGroupTripDeadline(AGroup: TTaskGroup);
var
  Active: Boolean;
begin
  pthread_mutex_lock(@AGroup.FMtx[0]);
  Active := AGroup.FRemaining > 0;
  if Active and (AGroup.FDeadlineMs > 0) and (not AGroup.FFailed) then
  begin
    AGroup.FFailed := True;
    AGroup.FFailMessage := 'task group deadline elapsed';
  end;
  pthread_mutex_unlock(@AGroup.FMtx[0]);
  if Active then
    AGroup.CancelAll();
end;

procedure TTaskGroup.ChildFinished(AFailed: Boolean; const AMsg: string);
var
  Waiter, DeadlineTask: TFiberTask;
  DoCancel: Boolean;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FRemaining := Self.FRemaining - 1;
  DoCancel := False;
  if AFailed and (not Self.FFailed) then
  begin
    Self.FFailed := True;
    Self.FFailMessage := AMsg;
    DoCancel := True;         { first failure cancels the siblings }
  end;
  Waiter := nil;
  DeadlineTask := nil;
  if Self.FRemaining <= 0 then
  begin
    { All real children done: wake the waiter and retire the deadline
      watchdog (if any) so it does not keep the run alive. }
    Waiter := Self.FWaiter;
    Self.FWaiter := nil;
    DeadlineTask := Self.FDeadlineTask;
    Self.FDeadlineTask := nil;
  end;
  pthread_mutex_unlock(@Self.FMtx[0]);

  if DoCancel then
    Self.CancelAll();
  if DeadlineTask <> nil then
    FiberCancel(DeadlineTask);
  if Waiter <> nil then
    FiberResume(Waiter);
end;

function TTaskGroup.Wait: Boolean;
begin
  Result := Self.Wait(0);
end;

function TTaskGroup.Wait(ATimeoutMs: Int64): Boolean;
var
  T: TFiberTask;
  Interval: Int64;
begin
  { A deadline (or, without one, the timeout) is enforced by a watchdog fiber
    (not a counted child) so a prompt success is not held back by the
    watchdog's sleep. }
  Interval := 0;
  if Self.FDeadlineMs > 0 then
    Interval := Self.FDeadlineMs
  else if ATimeoutMs > 0 then
    Interval := ATimeoutMs;
  if (Interval > 0) and (Self.FDeadlineTask = nil) then
  begin
    pthread_mutex_lock(@Self.FMtx[0]);
    if Self.FRemaining > 0 then
    begin
      Self.FWatchMs := Interval;
      Self.FDeadlineTask := SpawnFiber(@TaskGroupDeadlineEntry, Pointer(Self));
    end;
    pthread_mutex_unlock(@Self.FMtx[0]);
  end;

  pthread_mutex_lock(@Self.FMtx[0]);
  if Self.FRemaining <= 0 then
  begin
    pthread_mutex_unlock(@Self.FMtx[0]);
    Exit(not Self.FFailed);
  end;
  T := CurrentFiberTask();
  if T = nil then
  begin
    { Off-scheduler: cannot park.  Nothing sensible to wait on. }
    pthread_mutex_unlock(@Self.FMtx[0]);
    Exit(not Self.FFailed);
  end;
  Self.FWaiter := T;
  pthread_mutex_unlock(@Self.FMtx[0]);
  FiberParkCurrent();
  Result := not Self.FFailed;
end;

{ --- TChannel<T> ---------------------------------------------------------- }

constructor TChannel<T>.Create(ACapacity: Int);
begin
  pthread_mutex_init(@Self.FMtx[0], nil);
  Self.FBuf := TQueue<T>.Create();
  Self.FCap := ACapacity;
  Self.FClosed := False;
  Self.FSenders := TWaitQueue.Create();
  Self.FReceivers := TWaitQueue.Create();
end;

destructor TChannel<T>.Destroy;
begin
  pthread_mutex_destroy(@Self.FMtx[0]);
  Self.FBuf.Free();
  Self.FSenders.Free();
  Self.FReceivers.Free();
  inherited Destroy();
end;

{ Every state change (an item buffered, a slot freed, Close) is made under the
  channel's lock and hints one waiter, or every waiter for Close.  A woken
  caller re-checks the buffer and FClosed, so a hint that a barging caller
  already used sends it back to sleep, and a hint handed on by a cancelled
  waiter finds the state it needs still in place. }
function TChannel<T>.Send(const AValue: T): Boolean;
var
  W: TWaiter;
begin
  while True do
  begin
    pthread_mutex_lock(@Self.FMtx[0]);
    if Self.FClosed then
    begin
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit(False);
    end;
    { Room to buffer (unbounded when FCap < 0)? }
    if (Self.FCap < 0) or (Self.FBuf.Count < Self.FCap)
       or (Self.FReceivers.Count() > 0) then
    begin
      Self.FBuf.Enqueue(AValue);
      { A blocked receiver can now make progress. }
      Self.FReceivers.WakeOne();
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit(True);
    end;
    { Full and no receiver waiting: register and wait, then re-check. }
    W := Self.FSenders.Enqueue();
    pthread_mutex_unlock(@Self.FMtx[0]);
    W.Wait(-1);
  end;
end;

function TChannel<T>.Recv(out AValue: T): Boolean;
var
  W: TWaiter;
begin
  while True do
  begin
    pthread_mutex_lock(@Self.FMtx[0]);
    if Self.FBuf.Count > 0 then
    begin
      AValue := Self.FBuf.Dequeue();
      { A blocked sender now has room. }
      Self.FSenders.WakeOne();
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit(True);
    end;
    if Self.FClosed then
    begin
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit(False);          { closed and drained }
    end;
    { Empty: register and wait, then re-check. }
    W := Self.FReceivers.Enqueue();
    pthread_mutex_unlock(@Self.FMtx[0]);
    W.Wait(-1);
  end;
end;

procedure TChannel<T>.Close;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FClosed := True;
  Self.FSenders.WakeAll();
  Self.FReceivers.WakeAll();
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

function TChannel<T>.Count: Int;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Result := Self.FBuf.Count;
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

end.
