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
// An event or join wake tells the waiter to re-check the state protected by
// the object's lock. A channel grant commits the transfer under that lock.
// If a cancellation raced with a completed grant, the next cancellation
// point delivers it.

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
    RawProc: TFiberProc;
    Arg: Pointer;
  end;

  TTaskGroup = class
  private
    FMtx: array[0..7] of Int64;
    FChildren: TList<TFiberTask>;
    FBoxes: TList<TSpawnBox>;     { closure children's boxes — retained until Destroy }
    FRemaining: Int;          { real children not yet finished }
    FDone: TWaitQueue;
    FDeadlineMs: Int64;           { 0 = no deadline }
    FCancelling: Boolean;
    FFailed: Boolean;
    FFailMessage: string;
    function SpawnChild(ABox: TSpawnBox): TFiberTask;
    function JoinChildren(AInterval: Int64; AFailAtDeadline: Boolean): Boolean;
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

  TChannelWaiter<T> = class(TWaiter)
  public
    Value: T;
    Ok: Boolean;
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

{ Children report completion as their final access to the group. The group
  retains each box and joins its children before freeing that storage. }
procedure TaskGroupChildEntry(AArg: Pointer);
var
  Box: TSpawnBox;
  Failed: Boolean;
  Msg: string;
begin
  Box := TSpawnBox(AArg);
  Failed := False;
  Msg := '';
  { blaise-guard: ignore BL-2005 - a cancelled fiber ends here by design. }
  try
    if Box.Proc <> nil then
      Box.Proc()
    else
      Box.RawProc(Box.Arg);
  except
    on E: EFiberCancelled do
      ;
    on E: Exception do
    begin
      Failed := True;
      Msg := E.Message;
    end;
  end;
  Box.Group.ChildFinished(Failed, Msg);
end;

constructor TTaskGroup.Create(ADeadlineMs: Int64);
begin
  pthread_mutex_init(@Self.FMtx[0], nil);
  Self.FChildren := TList<TFiberTask>.Create();
  Self.FBoxes := TList<TSpawnBox>.Create();
  Self.FDone := TWaitQueue.Create();
  Self.FDeadlineMs := ADeadlineMs;
end;

destructor TTaskGroup.Destroy;
var
  GroupPtr: Pointer;
begin
  Self.CancelAll();
  GroupPtr := Pointer(Self);
  NonCancellable(procedure
    begin
      TTaskGroup(GroupPtr).JoinChildren(10, False);
    end);
  Self.FDone.Free();
  Self.FChildren.Free();
  Self.FBoxes.Free();
  pthread_mutex_destroy(@Self.FMtx[0]);
  inherited Destroy();
end;

function TTaskGroup.SpawnChild(ABox: TSpawnBox): TFiberTask;
var
  Cancel: Boolean;
begin
  ABox.Group := Self;
  pthread_mutex_lock(@Self.FMtx[0]);
  try
    Result := SpawnFiber(@TaskGroupChildEntry, Pointer(ABox));
    Self.FBoxes.Add(ABox);
    Self.FChildren.Add(Result);
    Self.FRemaining := Self.FRemaining + 1;
    Cancel := Self.FCancelling;
  finally
    pthread_mutex_unlock(@Self.FMtx[0]);
  end;
  if Cancel then
    FiberCancel(Result);
end;

function TTaskGroup.Spawn(AProc: TFiberProc; AArg: Pointer): TFiberTask;
var
  Box: TSpawnBox;
begin
  Box := TSpawnBox.Create();
  Box.RawProc := AProc;
  Box.Arg := AArg;
  Result := Self.SpawnChild(Box);
end;

function TTaskGroup.Spawn(AProc: TSpawnProc): TFiberTask;
var
  Box: TSpawnBox;
begin
  Box := TSpawnBox.Create();
  Box.Proc := AProc;
  Result := Self.SpawnChild(Box);
end;

{ A repeated request delivers cancellation again to a child that already
  caught the first request and kept running. }
procedure TTaskGroup.CancelAll;
var
  I: Int;
  Snapshot: TList<TFiberTask>;
begin
  Snapshot := TList<TFiberTask>.Create();
  pthread_mutex_lock(@Self.FMtx[0]);
  try
    Self.FCancelling := True;
    for I := 0 to Self.FChildren.Count - 1 do
      Snapshot.Add(Self.FChildren[I]);
  finally
    pthread_mutex_unlock(@Self.FMtx[0]);
  end;
  for I := 0 to Snapshot.Count - 1 do
  begin
    FiberCancel(Snapshot[I]);
    FiberCancelAgain(Snapshot[I]);
  end;
end;

procedure TTaskGroup.ChildFinished(AFailed: Boolean; const AMsg: string);
var
  DoCancel: Boolean;
begin
  if AFailed then
  begin
    pthread_mutex_lock(@Self.FMtx[0]);
    DoCancel := not Self.FFailed;
    if DoCancel then
    begin
      Self.FFailed := True;
      Self.FFailMessage := AMsg;
    end;
    pthread_mutex_unlock(@Self.FMtx[0]);
    if DoCancel then
      Self.CancelAll();
  end;
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FRemaining := Self.FRemaining - 1;
  if Self.FRemaining = 0 then
    Self.FDone.WakeAll();
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

function TTaskGroup.JoinChildren(AInterval: Int64; AFailAtDeadline: Boolean): Boolean;
var
  W: TWaiter;
begin
  while True do
  begin
    pthread_mutex_lock(@Self.FMtx[0]);
    if Self.FRemaining = 0 then
    begin
      Result := not Self.FFailed;
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit;
    end;
    W := Self.FDone.Enqueue();
    pthread_mutex_unlock(@Self.FMtx[0]);
    if W.Wait(AInterval) = wrTimedOut then
    begin
      if AFailAtDeadline then
      begin
        pthread_mutex_lock(@Self.FMtx[0]);
        if (Self.FRemaining > 0) and not Self.FFailed then
        begin
          Self.FFailed := True;
          Self.FFailMessage := 'task group deadline elapsed';
        end;
        pthread_mutex_unlock(@Self.FMtx[0]);
      end;
      Self.CancelAll();
    end;
  end;
end;

function TTaskGroup.Wait: Boolean;
begin
  Result := Self.Wait(0);
end;

function TTaskGroup.Wait(ATimeoutMs: Int64): Boolean;
begin
  if CurrentFiberTask() = nil then
    Exit(not Self.FFailed);
  if Self.FDeadlineMs > 0 then
    Exit(Self.JoinChildren(Self.FDeadlineMs, True));
  if ATimeoutMs <= 0 then
    ATimeoutMs := -1;
  Result := Self.JoinChildren(ATimeoutMs, False);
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

function TChannel<T>.Send(const AValue: T): Boolean;
var
  W: TChannelWaiter<T>;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  if Self.FClosed then
  begin
    pthread_mutex_unlock(@Self.FMtx[0]);
    Exit(False);
  end;
  W := TChannelWaiter<T>(Self.FReceivers.ClaimWake());
  if W <> nil then
  begin
    W.Value := AValue;
    W.Ok := True;
    Self.FReceivers.FinishWake(W);
    pthread_mutex_unlock(@Self.FMtx[0]);
    Exit(True);
  end;
  if (Self.FCap < 0) or (Self.FBuf.Count < Self.FCap) then
  begin
    Self.FBuf.Enqueue(AValue);
    pthread_mutex_unlock(@Self.FMtx[0]);
    Exit(True);
  end;
  W := TChannelWaiter<T>.Create(Self.FSenders, CurrentFiberTask(), nil);
  W.FGrantWins := True;
  W.Value := AValue;
  Self.FSenders.Enqueue(W);
  pthread_mutex_unlock(@Self.FMtx[0]);
  W.Wait(-1);
  Result := W.Ok;
end;

function TChannel<T>.Recv(out AValue: T): Boolean;
var
  W: TChannelWaiter<T>;
  Buffered: Boolean;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Buffered := Self.FBuf.Count > 0;
  if Buffered then
    AValue := Self.FBuf.Dequeue();
  W := TChannelWaiter<T>(Self.FSenders.ClaimWake());
  if W <> nil then
  begin
    if Buffered then
      Self.FBuf.Enqueue(W.Value)
    else
      AValue := W.Value;
    W.Ok := True;
    Self.FSenders.FinishWake(W);
    pthread_mutex_unlock(@Self.FMtx[0]);
    Exit(True);
  end;
  if Buffered or Self.FClosed then
  begin
    pthread_mutex_unlock(@Self.FMtx[0]);
    Exit(Buffered);
  end;
  W := TChannelWaiter<T>.Create(Self.FReceivers, CurrentFiberTask(), nil);
  W.FGrantWins := True;
  Self.FReceivers.Enqueue(W);
  pthread_mutex_unlock(@Self.FMtx[0]);
  W.Wait(-1);
  if W.Ok then
    AValue := W.Value;
  Result := W.Ok;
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
