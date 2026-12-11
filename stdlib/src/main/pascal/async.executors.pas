{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ IExecutor, TThreadPool (1:1, dedicated) and TFiberPool (M:N, shared).

  Contract: docs/concurrency-api.adoc, section "IExecutor, TThreadPool,
  TFiberPool".

  CONTRACT.  Execute, Enqueue and Submit raise EExecutorRejected when the
  executor is shutting down; on a full bounded executor they WAIT for room
  (the wait is a cancellation point) and raise only when the executor shuts
  down meanwhile.  TrySubmit never waits and never raises for those two
  reasons: it returns False when the executor is full or shutting down.
  Shutdown stops admission and lets accepted work drain; it is idempotent.
  AwaitTermination waits for that drain (every accepted submission has ended
  and every worker has left) and returns False when the timeout expires first
  (a negative timeout waits without limit; it waits for ever when Shutdown was
  never called).  A submission's failure reaches only its own promise.  A
  TFiberPool owns the TThreadPool it is constructed with and nobody else may
  use that pool.

  SHARED HELPERS (for C6 as well).  TExecutorCore is the queue of one executor:
  a FIFO of TSubmission objects behind one pthread mutex, with the bound, the
  shutdown flag and three wait queues (workers waiting for work, producers
  waiting for room, AwaitTermination callers).  The mutex is never held across
  a wait.  TSubmission is the ISubmission handle; Cancel removes a queued
  submission (it never runs and the room is given back) and, for a running
  one, requests cancellation through the OS cancel token that the running
  context carries.  Nothing of this is TThreadPool-specific except the worker
  loop.

  TTHREADPOOL.  AWorkers dedicated contexts are started in the constructor
  (NewDedicatedThread: each is its own OS thread, kept for the pool's life).
  AQueueBound = 0 means the queue is unbounded; a positive value is the number
  of accepted submissions that may wait for a worker.  A worker that is idle
  and waiting counts as room, so a submission is never refused while a worker
  is free to take it.  Workers take submissions in FIFO order.

  FRESH FIBRE-LOCAL STATE.  A worker is one OS thread with one root context, so
  its fibre-local threadvar values would otherwise survive from one submission
  to the next.  Each submission therefore runs in a NEW slot context
  (CtxCreate / CtxInstall) that is installed for the duration of the task and
  then restored and freed (CtxFree runs the managed-slot finalisers, as at the
  end of a fibre).  Every submission starts from each fibre-local threadvar's
  declared initial value; a value it leaves behind is finalised and gone.  This
  holds where threadvars are fibre-local (the fibre-local sections of
  docs/native-target-architecture.adoc, for x86-64 and arm64); there the values
  of a worker thread do not persist from one submission to the next.  CurrentThread()
  called by a task attaches a root handle to that submission's context
  (kind tkRoot); that handle shares the worker's cancel token but its
  Terminated flag is not set by ISubmission.Cancel.

  CANCELLATION.  Every running submission has its own TOsCancelToken, installed
  on the worker thread while it runs.  ISubmission.Cancel requests it: the
  task's next blocking wait (a cancellation point) raises EFiberCancelled, which
  unwinds the task; a task that does not block may poll OsCancelToken().
  Requested (async.wait).  Submit<T> ends the promise as cancelled when the
  cancelled task ends.  A submission cancelled before it starts never runs.
  Cancel after the submission ended does nothing.

  FAILURE.  An exception that leaves a submission's procedure is caught on the
  worker: Submit<T> records it on the submission's own promise; for Execute it
  is dropped.  Neither cancels any other submission or ends the worker.

  DESTROY.  Destroying a TThreadPool shuts it down, lets accepted work finish
  and joins every worker; it blocks for as long as a task runs.  Do not destroy
  a pool from one of its own tasks.

  DEADLOCK.  A task that submits a child to the same saturated bounded pool and
  waits for it can wait for ever: the child needs a worker and the parent holds
  it.  Execute from a worker on a full queue blocks the worker in the same way.
  Use a separate pool for the children, or wait with a timeout.

  TFIBERPOOL (card C6).  M:N: every submission runs as a FIBRE of its own
  scheduler pool (a TSchedPool started with its own threads, so it is
  independent of the default pool and of every other TFiberPool; several coexist
  and none needs the default pool to be idle or active).  Many live fibres share
  the pool's workers; a fibre that parks (a fibre-aware wait, FiberSleep, a
  yield) frees its worker for another, and an unbound fibre may resume on a
  different worker (FiberBind keeps one on its worker).  The workers are marked
  shared workers, so a blocking OS-thread wait inside a task raises
  EBlockingWaitError (offload such a call to a separate TThreadPool).  The
  worker count is the worker count of the TThreadPool the constructor takes; the
  pool owns that TThreadPool exclusively (nobody else submits to it, and it is
  shut down and joined with the fibre pool).  The workers ARE the threads of
  that TThreadPool: the constructor submits one worker-loop task per thread
  (TSchedPool.StartExternal / RunWorker in async.fibers), each of which holds its
  thread until the fibre pool is shut down.  The TThreadPool is therefore fully
  occupied by the fibre pool and must not be used for anything else.

  Every submission is queued in a TExecutorCore (FIFO, bound, shutdown flag,
  drain) and one runner fibre is spawned for it; the runner's first act is to
  take the head of the queue, so submissions START in FIFO order and a runner
  whose submission was cancelled before it started takes the next one or ends.
  AQueueBound counts submissions that have been accepted and whose fibre has not
  started.  A worker counts as free while fewer fibres than workers are running
  (a parked fibre still counts as running, so a bounded fibre pool can refuse a
  little earlier than a thread pool would), and a submission is never refused
  while a worker is free.  Fresh fibre-local state is the fibre's own context.
  ISubmission.Cancel of a running submission is FiberCancel of its fibre
  (wake-and-raise, delivered once, as IThread.Terminate does for a fibre of a
  fibre pool); a task that does not wait never sees it and may poll
  CurrentFiberTask.Cancelled.  AwaitTermination waits until the executor is shut
  down and every accepted submission has ended and its runner has left.
  Destroying the pool shuts it down, waits for that, then stops the workers: it
  blocks for as long as a task runs, and must not be done from one of its own
  tasks.  A task that submits to its own saturated bounded pool and waits for
  the child parks its fibre (its worker is free), so the child can run when a
  worker is free, unlike the thread pool; only a bounded queue that stays full
  makes the Execute itself wait. }

unit async.executors;

interface

uses
  SysUtils, async.errors, async.promise, async.wait, async.thread,
  async.fibers;

type
  TTaskProc = reference to procedure;
  TTaskFunc<T> = reference to function: T;

  { One accepted submission.  Cancel removes it from the queue when it has
    not started, else requests cooperative cancellation of the fibre running
    it (as IThread.Terminate does for a fibre of a fibre pool). }
  ISubmission = interface
    procedure Cancel;
  end;

  IExecutor = interface
    { Queue AProc.  Raises EExecutorRejected on rejection. }
    procedure Execute(AProc: TTaskProc);
    { As Execute, returning the submission's handle.  The generic Submit
      below is built on this (an interface cannot carry a generic method). }
    function Enqueue(AProc: TTaskProc): ISubmission;
    { Queue AProc unless the executor is full or shutting down; True when
      accepted.  Never blocks. }
    function TrySubmit(AProc: TTaskProc): Boolean;
    procedure Shutdown;
    { Wait for accepted work to drain after Shutdown.  ATimeoutMs < 0 waits
      without limit.  True when drained, False on timeout. }
    function AwaitTermination(ATimeoutMs: Int32): Boolean;
    function GetShutdown: Boolean;
    property IsShutdown: Boolean read GetShutdown;
  end;

  TExecutorCore = class;

  { The ISubmission handle and the queue node of one accepted submission.
    The fields are the core's; they are public only because the core and the
    worker loop of another unit work on them.  State: 0 queued, 1 running,
    2 ended or cancelled. }
  TSubmission = class(ISubmission)
  public
    Core: TExecutorCore;
    Proc: TTaskProc;
    Next: TSubmission;
    [Unretained] Prev: TSubmission;
    State: Int32;
    Token: TOsCancelToken;       { the running submission's cancel token }
    Task: TFiberTask;            { fibre pool: the fibre running it }
    constructor Create(ACore: TExecutorCore; AProc: TTaskProc);
    procedure Cancel;
  end;

  { The queue, bound, shutdown flag and drain accounting of one executor,
    shared by TThreadPool and (card C6) TFiberPool.  AConsumers is the number
    of workers that will each call Take until it returns nil; AwaitTermination
    waits for all of them to have done so. }
  TExecutorCore = class
  private
    FMtx: array[0..7] of Int64;
    FItems: TWaitQueue;          { workers waiting for work }
    FSpace: TWaitQueue;          { producers waiting for room }
    FDrain: TWaitQueue;          { AwaitTermination callers }
    FHead: TSubmission;
    [Unretained] FTail: TSubmission;
    FBound: Int32;
    FConsumers: Int32;
    FPending: Int32;             { queued, not started }
    FIdle: Int32;                { workers blocked in Take }
    FExited: Int32;              { workers that have seen the end }
    FShutdown: Boolean;
    FWorkers: Int32;             { fibre pool: its worker count; 0 otherwise }
    FRunning: Int32;             { fibre pool: submissions started, not ended }
    FRunners: Int32;             { fibre pool: runner fibres spawned, not left }
    function HasRoomLocked: Boolean;
    function TerminatedLocked: Boolean;
  public
    constructor Create(AConsumers: Int32; AQueueBound: Int32);
    { Fibre-pool mode (card C6): there are no consumers that call Take; every
      accepted submission has one runner fibre that calls TryTake and then
      RunnerDone, and the executor is terminated when it is shut down and no
      runner is left.  AWorkers is the pool's worker count.  Call once, before
      the first Admit. }
    procedure EnableFibreMode(AWorkers: Int32);
    { The next submission for a runner fibre, marked running; nil when none is
      queued (the one it was spawned for was cancelled).  ATask is the fibre. }
    function TryTake(ATask: TFiberTask): TSubmission;
    { A runner fibre is about to leave. }
    procedure RunnerDone;
    destructor Destroy; override;
    { Accept AProc.  Shutting down: raises EExecutorRejected when AWait, else
      returns False.  Full: waits for room when AWait (a cancellation point),
      else returns False. }
    function Admit(AProc: TTaskProc; AWait: Boolean;
      out ASub: TSubmission): Boolean;
    { A worker's next submission, marked running with its own cancel token;
      blocks while the queue is empty; nil once the executor is shut down and
      the queue is empty (the worker is then counted as exited). }
    function Take: TSubmission;
    { The worker is done with ASub. }
    procedure FinishRun(ASub: TSubmission);
    procedure CancelSubmission(ASub: TSubmission);
    procedure Shutdown;
    function IsShutdown: Boolean;
    function AwaitTermination(ATimeoutMs: Int32): Boolean;
  end;

  { Shared by Submit<T>'s task and cancel hook: whichever claims it first
    decides whether the task runs or the promise ends as cancelled before
    the task starts. }
  TSubmitBox = class
  private
    Claim: Int32;                { atomic: 0 free, else taken }
  end;

  { The state of one Submit<T> call.  A class and not a closure-bearing free
    generic function, because the compiler does not emit the environment
    cleanup of a closure that a generic FREE function creates (it does for a
    generic class's methods). }
  TSubmitJob<T> = class
  private
    FPromise: TPromise<T>;
    FBox: TSubmitBox;
    FFunc: TTaskFunc<T>;
    FSub: ISubmission;
    function Launch(const AExecutor: IExecutor; AFunc: TTaskFunc<T>): IPromise<T>;
    { The task that runs on the executor. }
    procedure RunTask;
    { The promise's cancel hook. }
    procedure OnCancel;
  end;

  { 1:1: every submission runs as a dedicated context on its own OS thread.
    AWorkers is the worker count (> 0); AQueueBound is the number of
    accepted submissions that may wait for a worker (0 = unbounded). }
  TThreadPool = class(IExecutor)
  private
    FCore: TExecutorCore;
    FThreads: array of IThread;
    FStarted: Int32;
  public
    constructor Create(AWorkers: Int32; AQueueBound: Int32);
    destructor Destroy; override;
    procedure Execute(AProc: TTaskProc);
    function Enqueue(AProc: TTaskProc): ISubmission;
    { Nonblocking admission with a handle to cancel queued or running work. }
    function TryEnqueue(AProc: TTaskProc; out ASubmission: ISubmission): Boolean;
    function TrySubmit(AProc: TTaskProc): Boolean;
    procedure Shutdown;
    function AwaitTermination(ATimeoutMs: Int32): Boolean;
    function GetShutdown: Boolean;
    property IsShutdown: Boolean read GetShutdown;
    { The number of worker threads the pool was created with. }
    function WorkerCount: Int32;
  end;

  { M:N: many live fibres share the OS threads of AThreads, which the pool
    owns exclusively from construction on.  AQueueBound as for TThreadPool. }
  TFiberPool = class(IExecutor)
  private
    FCore: TExecutorCore;
    FSched: TSchedPool;
    FThreads: TThreadPool;
    procedure StartRunner(ASub: TSubmission);
  public
    constructor Create(AThreads: TThreadPool; AQueueBound: Int32);
    destructor Destroy; override;
    procedure Execute(AProc: TTaskProc);
    function Enqueue(AProc: TTaskProc): ISubmission;
    function TrySubmit(AProc: TTaskProc): Boolean;
    procedure Shutdown;
    function AwaitTermination(ATimeoutMs: Int32): Boolean;
    function GetShutdown: Boolean;
    property IsShutdown: Boolean read GetShutdown;
  end;

{ Queue AFunc on AExecutor and return the promise of its result.  Raises
  EExecutorRejected on rejection.  A failure of AFunc reaches only the
  returned promise.  Promise.Cancel cancels the submission. }
function Submit<T>(const AExecutor: IExecutor; AFunc: TTaskFunc<T>): IPromise<T>;

implementation

uses
  runtime.atomic, runtime.thread, runtime.context;

{ --- TSubmission ------------------------------------------------------------ }

constructor TSubmission.Create(ACore: TExecutorCore; AProc: TTaskProc);
begin
  inherited Create();
  Self.Core := ACore;
  Self.Proc := AProc;
  Self.Next := nil;
  Self.Prev := nil;
  Self.State := 0;
  Self.Token := nil;
  Self.Task := nil;
end;

procedure TSubmission.Cancel;
begin
  Self.Core.CancelSubmission(Self);
end;

{ --- TExecutorCore ---------------------------------------------------------- }

constructor TExecutorCore.Create(AConsumers: Int32; AQueueBound: Int32);
begin
  inherited Create();
  pthread_mutex_init(@Self.FMtx[0], nil);
  Self.FItems := TWaitQueue.Create();
  Self.FSpace := TWaitQueue.Create();
  Self.FDrain := TWaitQueue.Create();
  Self.FHead := nil;
  Self.FTail := nil;
  Self.FBound := AQueueBound;
  Self.FConsumers := AConsumers;
  Self.FPending := 0;
  Self.FIdle := 0;
  Self.FExited := 0;
  Self.FShutdown := False;
  Self.FWorkers := 0;
  Self.FRunning := 0;
  Self.FRunners := 0;
end;

procedure TExecutorCore.EnableFibreMode(AWorkers: Int32);
begin
  Self.FWorkers := AWorkers;
end;

{ FMtx held. }
function TExecutorCore.TerminatedLocked: Boolean;
begin
  if Self.FWorkers > 0 then
    Result := Self.FShutdown and (Self.FRunners = 0)
  else
    Result := Self.FExited >= Self.FConsumers;
end;

destructor TExecutorCore.Destroy;
var
  S: TSubmission;
begin
  { Break the chain iteratively: a long queue would otherwise release
    recursively. }
  while Self.FHead <> nil do
  begin
    S := Self.FHead;
    Self.FHead := S.Next;
    S.Next := nil;
  end;
  Self.FTail := nil;
  Self.FItems.Free();
  Self.FSpace.Free();
  Self.FDrain.Free();
  pthread_mutex_destroy(@Self.FMtx[0]);
  inherited Destroy();
end;

{ FMtx held.  A bounded queue has room while fewer than AQueueBound
  submissions wait, or while an idle worker is about to take the ones that
  wait. }
function TExecutorCore.HasRoomLocked: Boolean;
var
  Idle: Int32;
begin
  Idle := Self.FIdle;
  if Self.FWorkers > 0 then
  begin
    { fibre pool: a worker is free while fewer fibres than workers run }
    Idle := Self.FWorkers - Self.FRunning;
    if Idle < 0 then
      Idle := 0;
  end;
  Result := (Self.FBound <= 0) or (Self.FPending < Self.FBound) or
            (Self.FPending < Idle);
end;

function TExecutorCore.Admit(AProc: TTaskProc; AWait: Boolean;
  out ASub: TSubmission): Boolean;
var
  S: TSubmission;
  W: TWaiter;
begin
  ASub := nil;
  pthread_mutex_lock(@Self.FMtx[0]);
  while True do
  begin
    if Self.FShutdown then
    begin
      pthread_mutex_unlock(@Self.FMtx[0]);
      if AWait then
        raise EExecutorRejected.Create('the executor is shut down');
      Exit(False);
    end;
    if Self.HasRoomLocked() then
      Break;
    if not AWait then
    begin
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit(False);
    end;
    { Register under the lock so room given back after this check cannot be
      missed.  The wait is a cancellation point and holds no lock. }
    W := Self.FSpace.Enqueue();
    pthread_mutex_unlock(@Self.FMtx[0]);
    W.Wait(-1);
    pthread_mutex_lock(@Self.FMtx[0]);
  end;
  S := TSubmission.Create(Self, AProc);
  if Self.FTail = nil then
    Self.FHead := S
  else
  begin
    Self.FTail.Next := S;
    S.Prev := Self.FTail;
  end;
  Self.FTail := S;
  Self.FPending := Self.FPending + 1;
  if Self.FWorkers > 0 then
    Self.FRunners := Self.FRunners + 1
  else
    Self.FItems.WakeOne();
  pthread_mutex_unlock(@Self.FMtx[0]);
  ASub := S;
  Result := True;
end;

function TExecutorCore.Take: TSubmission;
var
  S: TSubmission;
  W: TWaiter;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  while Self.FHead = nil do
  begin
    if Self.FShutdown then
    begin
      Self.FExited := Self.FExited + 1;
      Self.FDrain.WakeAll();
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit(nil);
    end;
    Self.FIdle := Self.FIdle + 1;
    W := Self.FItems.Enqueue();
    pthread_mutex_unlock(@Self.FMtx[0]);
    W.Wait(-1);
    pthread_mutex_lock(@Self.FMtx[0]);
    Self.FIdle := Self.FIdle - 1;
  end;
  S := Self.FHead;
  Self.FHead := S.Next;
  if Self.FHead = nil then
    Self.FTail := nil
  else
    Self.FHead.Prev := nil;
  S.Next := nil;
  S.Prev := nil;
  Self.FPending := Self.FPending - 1;
  S.State := 1;
  S.Token := TOsCancelToken.Create();
  Self.FSpace.WakeOne();
  pthread_mutex_unlock(@Self.FMtx[0]);
  Result := S;
end;

function TExecutorCore.TryTake(ATask: TFiberTask): TSubmission;
var
  S: TSubmission;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  if Self.FHead = nil then
  begin
    pthread_mutex_unlock(@Self.FMtx[0]);
    Exit(nil);
  end;
  S := Self.FHead;
  Self.FHead := S.Next;
  if Self.FHead = nil then
    Self.FTail := nil
  else
    Self.FHead.Prev := nil;
  S.Next := nil;
  S.Prev := nil;
  Self.FPending := Self.FPending - 1;
  Self.FRunning := Self.FRunning + 1;
  S.State := 1;
  S.Task := ATask;
  Self.FSpace.WakeOne();
  pthread_mutex_unlock(@Self.FMtx[0]);
  Result := S;
end;

procedure TExecutorCore.RunnerDone;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FRunners := Self.FRunners - 1;
  if Self.TerminatedLocked() then
    Self.FDrain.WakeAll();
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

procedure TExecutorCore.FinishRun(ASub: TSubmission);
var
  Tok: TOsCancelToken;
begin
  { Cancel requests the token under this lock, so after this block nothing
    touches it. }
  pthread_mutex_lock(@Self.FMtx[0]);
  ASub.State := 2;
  Tok := ASub.Token;
  ASub.Token := nil;
  if Self.FWorkers > 0 then
  begin
    ASub.Task := nil;
    Self.FRunning := Self.FRunning - 1;
  end;
  pthread_mutex_unlock(@Self.FMtx[0]);
  if Tok <> nil then
    Tok.Free();
end;

procedure TExecutorCore.CancelSubmission(ASub: TSubmission);
var
  Dropped: TTaskProc;
  Fibre: TFiberTask;
begin
  Dropped := nil;
  Fibre := nil;
  pthread_mutex_lock(@Self.FMtx[0]);
  if ASub.State = 0 then
  begin
    { not started: unlink it, so it never runs and its room is free again }
    if ASub.Prev = nil then
      Self.FHead := ASub.Next
    else
      ASub.Prev.Next := ASub.Next;
    if ASub.Next = nil then
      Self.FTail := ASub.Prev
    else
      ASub.Next.Prev := ASub.Prev;
    ASub.Next := nil;
    ASub.Prev := nil;
    Self.FPending := Self.FPending - 1;
    ASub.State := 2;
    Dropped := ASub.Proc;
    ASub.Proc := nil;
    Self.FSpace.WakeOne();
  end
  else if (ASub.State = 1) and (ASub.Token <> nil) then
    ASub.Token.RequestCancel()
  else if (ASub.State = 1) and (ASub.Task <> nil) then
    Fibre := ASub.Task;
  pthread_mutex_unlock(@Self.FMtx[0]);
  Dropped := nil;
  { outside the lock: FiberCancel takes scheduler locks of its own }
  if Fibre <> nil then
    FiberCancel(Fibre);
end;

procedure TExecutorCore.Shutdown;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  if not Self.FShutdown then
  begin
    Self.FShutdown := True;
    Self.FItems.WakeAll();
    Self.FSpace.WakeAll();
    if Self.TerminatedLocked() then
      Self.FDrain.WakeAll();
  end;
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

function TExecutorCore.IsShutdown: Boolean;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Result := Self.FShutdown;
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

function TExecutorCore.AwaitTermination(ATimeoutMs: Int32): Boolean;
var
  W: TWaiter;
  Deadline, Rem: Int64;
  R: TWaitResult;
begin
  Deadline := 0;
  if ATimeoutMs > 0 then
    Deadline := MonotonicNowNs() + Int64(ATimeoutMs) * Int64(1000000);
  while True do
  begin
    pthread_mutex_lock(@Self.FMtx[0]);
    if Self.TerminatedLocked() then
    begin
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit(True);
    end;
    if ATimeoutMs = 0 then
    begin
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit(False);
    end;
    W := Self.FDrain.Enqueue();
    pthread_mutex_unlock(@Self.FMtx[0]);
    if ATimeoutMs < 0 then
      R := W.Wait(-1)
    else
    begin
      Rem := (Deadline - MonotonicNowNs()) div Int64(1000000);
      if Rem < 0 then
        Rem := 0;
      R := W.Wait(Rem);
    end;
    if R = wrTimedOut then
    begin
      pthread_mutex_lock(@Self.FMtx[0]);
      Result := Self.TerminatedLocked();
      pthread_mutex_unlock(@Self.FMtx[0]);
      Exit;
    end;
  end;
end;

{ --- Submit<T> -------------------------------------------------------------- }

procedure TSubmitJob<T>.RunTask;
begin
  { A cancel that claimed the box first already ended the promise. }
  if _AtomicAddInt32(@Self.FBox.Claim, 1) <> 0 then
    Exit;
  try
    Self.FPromise.SetResult(Self.FFunc());
  except
    on E: Exception do
      Self.FPromise.SetFailure(E.ClassName, E.Message);
  end;
  { drop the hook: it refers to the job and the promise }
  Self.FPromise.SetCancelHook(nil);
end;

procedure TSubmitJob<T>.OnCancel;
begin
  Self.FSub.Cancel();
  { Not started: the task will never complete the promise, so end it here;
    Cancel is already recorded, so the outcome is cancelled. }
  if _AtomicAddInt32(@Self.FBox.Claim, 1) = 0 then
  begin
    Self.FPromise.SetFailure('EFiberCancelled', 'cancelled before it started');
    Self.FPromise.SetCancelHook(nil);
  end;
end;

function TSubmitJob<T>.Launch(const AExecutor: IExecutor;
  AFunc: TTaskFunc<T>): IPromise<T>;
var
  Task: TTaskProc;
  Hook: TPromiseCancelHook;
begin
  Self.FPromise := TPromise<T>.Create();
  Self.FBox := TSubmitBox.Create();
  Self.FBox.Claim := 0;
  Self.FFunc := AFunc;
  Task := procedure
    begin
      Self.RunTask();
    end;
  Self.FSub := AExecutor.Enqueue(Task);
  Hook := procedure
    begin
      Self.OnCancel();
    end;
  Self.FPromise.SetCancelHook(Hook);
  if Self.FPromise.Done then
    Self.FPromise.SetCancelHook(nil);
  Result := Self.FPromise;
end;

function Submit<T>(const AExecutor: IExecutor; AFunc: TTaskFunc<T>): IPromise<T>;
var
  Job: TSubmitJob<T>;
begin
  Job := TSubmitJob<T>.Create();
  Result := Job.Launch(AExecutor, AFunc);
end;

{ --- TThreadPool ------------------------------------------------------------ }

{ Run one submission in a new slot context, so that its fibre-local
  threadvars start fresh whatever the worker ran before. }
procedure RunSubmission(ACore: TExecutorCore; ASub: TSubmission;
  AOwn: TOsCancelToken);
var
  Prev, Fresh: PSlotContext;
begin
  Prev := CtxCurrent();
  Fresh := CtxCreate();
  CtxInstall(Fresh);
  SetOsCancelToken(ASub.Token);
  try
    try
      ASub.Proc();
    except
      { the failure belongs to the submission (Submit<T> recorded it on its
        promise); it neither ends the worker nor touches another submission }
    end;
    ASub.Proc := nil;
  finally
    SetOsCancelToken(AOwn);
    CtxInstall(Prev);
    CtxFree(Fresh);
    ACore.FinishRun(ASub);
  end;
end;

{ The body of a worker's dedicated context. }
procedure ThreadPoolWorker(AArg: Pointer);
var
  Core: TExecutorCore;
  S: TSubmission;
  Own: TOsCancelToken;
begin
  Core := TExecutorCore(AArg);
  Own := OsCancelToken();
  while True do
  begin
    S := Core.Take();
    if S = nil then
      Exit;
    RunSubmission(Core, S, Own);
    S := nil;
  end;
end;

constructor TThreadPool.Create(AWorkers: Int32; AQueueBound: Int32);
var
  I: Int32;
  T: IThread;
begin
  inherited Create();
  if AWorkers <= 0 then
    raise EConcurrencyError.Create('TThreadPool: AWorkers must be greater than zero');
  Self.FCore := TExecutorCore.Create(AWorkers, AQueueBound);
  SetLength(Self.FThreads, AWorkers);
  Self.FStarted := 0;
  I := 0;
  while I < AWorkers do
  begin
    T := NewDedicatedThread(@ThreadPoolWorker, Pointer(Self.FCore));
    Self.FThreads[I] := T;
    T.Start();
    Self.FStarted := Self.FStarted + 1;
    I := I + 1;
  end;
end;

destructor TThreadPool.Destroy;
var
  I: Int32;
begin
  if Self.FCore <> nil then
  begin
    Self.FCore.Shutdown();
    { join: a worker leaves once the queue is empty and its last task ended }
    I := 0;
    while I < Self.FStarted do
    begin
      Self.FThreads[I].WaitFor();
      Self.FThreads[I] := nil;
      I := I + 1;
    end;
    Self.FCore := nil;
  end;
  inherited Destroy();
end;

procedure TThreadPool.Execute(AProc: TTaskProc);
var
  S: TSubmission;
begin
  Self.FCore.Admit(AProc, True, S);
end;

function TThreadPool.Enqueue(AProc: TTaskProc): ISubmission;
var
  S: TSubmission;
begin
  Self.FCore.Admit(AProc, True, S);
  Result := S;
end;

function TThreadPool.TryEnqueue(AProc: TTaskProc; out ASubmission: ISubmission): Boolean;
var
  S: TSubmission;
begin
  Result := Self.FCore.Admit(AProc, False, S);
  if Result then
    ASubmission := S
  else
    ASubmission := nil;
end;

function TThreadPool.TrySubmit(AProc: TTaskProc): Boolean;
var
  S: TSubmission;
begin
  Result := Self.FCore.Admit(AProc, False, S);
end;

procedure TThreadPool.Shutdown;
begin
  Self.FCore.Shutdown();
end;

function TThreadPool.AwaitTermination(ATimeoutMs: Int32): Boolean;
begin
  Result := Self.FCore.AwaitTermination(ATimeoutMs);
end;

function TThreadPool.GetShutdown: Boolean;
begin
  Result := Self.FCore.IsShutdown();
end;

function TThreadPool.WorkerCount: Int32;
begin
  Result := Self.FStarted;
end;

{ --- TFiberPool ------------------------------------------------------------- }

{ The body of a runner fibre: take the head of the queue and run it as this
  fibre.  The fibre's own slot context is the submission's fresh fibre-local
  state.  AArg is the pool's TExecutorCore, kept alive by the pool until every
  runner has left. }
procedure FiberPoolRunner(AArg: Pointer);
var
  Core: TExecutorCore;
  S: TSubmission;
begin
  Core := TExecutorCore(AArg);
  S := Core.TryTake(CurrentFiberTask());
  if S <> nil then
  begin
    try
      try
        S.Proc();
      except
        { the failure belongs to the submission (see RunSubmission) }
      end;
      S.Proc := nil;
    finally
      Core.FinishRun(S);
    end;
    S := nil;
  end;
  Core.RunnerDone();
end;

{ The task that runs worker AIndex's scheduler loop on a thread of the owned
  thread pool until the fibre pool is shut down.  A function of its own so that
  each task captures its own parameters. }
function MakeWorkerTask(ASched: TSchedPool; AIndex: Int32): TTaskProc;
begin
  Result := procedure begin ASched.RunWorker(AIndex); end;
end;

constructor TFiberPool.Create(AThreads: TThreadPool; AQueueBound: Int32);
var
  N, I, Sent: Int32;
begin
  inherited Create();
  if AThreads = nil then
    raise EConcurrencyError.Create('TFiberPool: AThreads must not be nil');
  Self.FThreads := AThreads;
  N := AThreads.WorkerCount();
  Self.FCore := TExecutorCore.Create(0, AQueueBound);
  Self.FCore.EnableFibreMode(N);
  Self.FSched := TSchedPool.Create();
  Self.FSched.StartExternal(N);
  { One worker loop per thread of the owned thread pool: each occupies its
    thread until the fibre pool is shut down.  Wait until every loop has
    entered, so a later Shutdown cannot pass a loop that has not started. }
  Sent := 0;
  try
    I := 0;
    while I < N do
    begin
      AThreads.Execute(MakeWorkerTask(Self.FSched, I));
      Sent := Sent + 1;
      I := I + 1;
    end;
    while Self.FSched.ExternalEntered() < N do
      Sleep(1);
  except
    while Self.FSched.ExternalEntered() < Sent do
      Sleep(1);
    Self.FSched.Shutdown();
    Self.FSched := nil;
    Self.FCore := nil;
    Self.FThreads := nil;
    raise;
  end;
end;

destructor TFiberPool.Destroy;
begin
  if Self.FCore <> nil then
  begin
    Self.FCore.Shutdown();
    { every accepted submission ends and every runner leaves }
    Self.FCore.AwaitTermination(-1);
    Self.FSched.Shutdown();     { the worker loops leave their threads }
    Self.FSched := nil;
    Self.FCore := nil;
    { the owned thread pool is shut down and joined by its destructor }
    Self.FThreads := nil;
  end;
  inherited Destroy();
end;

{ Spawn the runner fibre of an accepted submission. }
procedure TFiberPool.StartRunner(ASub: TSubmission);
begin
  try
    Self.FSched.Spawn(@FiberPoolRunner, Pointer(Self.FCore), 0);
  except
    { no runner will come: give the accepted submission back }
    Self.FCore.CancelSubmission(ASub);
    Self.FCore.RunnerDone();
    raise;
  end;
end;

procedure TFiberPool.Execute(AProc: TTaskProc);
var
  S: TSubmission;
begin
  Self.FCore.Admit(AProc, True, S);
  Self.StartRunner(S);
end;

function TFiberPool.Enqueue(AProc: TTaskProc): ISubmission;
var
  S: TSubmission;
begin
  Self.FCore.Admit(AProc, True, S);
  Self.StartRunner(S);
  Result := S;
end;

function TFiberPool.TrySubmit(AProc: TTaskProc): Boolean;
var
  S: TSubmission;
begin
  Result := Self.FCore.Admit(AProc, False, S);
  if Result then
    Self.StartRunner(S);
end;

procedure TFiberPool.Shutdown;
begin
  Self.FCore.Shutdown();
end;

function TFiberPool.AwaitTermination(ATimeoutMs: Int32): Boolean;
begin
  Result := Self.FCore.AwaitTermination(ATimeoutMs);
end;

function TFiberPool.GetShutdown: Boolean;
begin
  Result := Self.FCore.IsShutdown();
end;

end.
