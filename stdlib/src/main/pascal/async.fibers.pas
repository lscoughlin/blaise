{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit async.fibers;

// L1 of the fiber runtime (docs/async-networking-design.adoc, [#scheduler]):
// the single-worker scheduler and its intrinsic structures — the intrusive
// FIFO run queue and the 4-ary timer min-heap keyed by absolute monotonic
// deadline.
//
// The worker state (run queue, timer heap, current task, the scheduler's own
// L0 context) lives in a TWorker object so the multicore step (N workers,
// Chase-Lev work-stealing deques, a global injector queue) extends this
// module by adding workers rather than reworking it; at L1 there is exactly
// one worker, driven by RunScheduler on the calling thread.
//
// Per the design, the run queue link (NextReady) and the timer-heap slot
// (HeapIndex) are intrusive fields on the task itself — no per-operation
// allocation on the scheduling hot path.  The heap is 4-ary: shallower than
// a binary heap for the same size, and sift-down touches one cache line of
// children per level.
//
// POOLS (card B0, decision Y3a): the scheduler's state is instance state of a
// TSchedPool, not process-wide.  A default pool always exists (DefaultPool);
// an application may create further pools with TSchedPool.Create, so several
// pools coexist in one process.  Each pool owns its workers, global injector,
// stop and shutdown flags, task registry and live count, cancel generation and
// multicore flag.  A TWorker points back to its pool and a TFiberTask to the
// pool that owns it: FiberResume and FiberCancel route to the task's own pool,
// SpawnFiber spawns on the pool of the worker the caller runs on (the default
// pool on any thread that is not a worker).  The legacy API (RunScheduler,
// RunSchedulerMC, FiberPoolStart, FiberPoolRun, FiberPoolShutdown,
// FiberPoolIsActive, SchedulerLiveCount, SchedulerIsMulticore, ResetScheduler)
// drives the default pool and keeps its rules (card C7): each is a thin wrapper
// over the DefaultPool object (FiberPoolStart = Start(n, False), FiberPoolRun =
// Run, FiberPoolShutdown = Shutdown, RunSchedulerMC = those three in one call),
// so there is a single scheduler.  The default pool counts the caller as
// worker 0 and marks it a shared worker while FiberPoolRun drives it, and a
// second FiberPoolStart while it is active raises.  A pool started with
// StartExternal has no threads of its own: RunWorker(I) runs worker I's loop on
// a thread the caller supplies, which is how TFiberPool (async.executors) runs
// its workers on the threads of its TThreadPool.  Still process-wide: the
// per-thread current worker and single-runner flag ([NativeTLS], they describe
// the OS thread), the reactor and its single-poller flag, the leak-tracker
// suspension count (shared by every active pool) and the fibre table and
// per-thread table (runtime.fibretable; docs/runtime-abi.adoc): one of each for
// all pools.  This unit feeds them: SchedFiberEntry, FiberSleep and
// FiberParkCurrent set TFiber.ParkAs (the state the next switch publishes),
// SpawnFiber records the task's entry, FiberCancel mirrors Cancelled into the
// entry's cancel-pending flag (cleared when CancelDelivered is set), and a
// multicore worker marks its thread as a pool worker.
//
// BIND (card B5): FiberBind ties the calling fibre to the OS thread (worker)
// running it; FiberUnbind releases it.  A bound task is never put on a
// stealable queue.  Every route that makes it ready again goes to its bound
// worker's PINNED queue (a mutex-guarded FIFO only that worker drains, ahead
// of or alternating with its deque): the worker's own re-enqueues after a
// yield, a park settled during the switch, a timer or a swept cancel, and
// ScheduleRunnable (FiberResume, FiberCancel, reactor wakes), which also wakes
// that worker.  Work stealing therefore never sees a bound task.  A bound
// fibre that becomes ready while its worker is running another fibre waits in
// the pinned queue until that fibre switches out; BoundDelayedCount counts
// those occasions.  If that fibre never yields and waits on the bound one, it
// is a true deadlock the scheduler cannot break (it compensates nothing).
//
// NATIVE BACKEND ONLY: this unit uses async.fibers.context, whose
// context-switch leaf is inline asm; the QBE backend rejects it with a clear
// diagnostic (the design's compile-time guard).
//
// Clock and idle-sleep bindings are portable libc calls
// (clock_gettime/nanosleep); the OS-specific pieces — the park/wake
// primitive and the monotonic clockid — come from the link-time seam in
// rtl.platform.layout.<os>, same posture as the context unit's mmap flag.

interface

uses
  SysUtils, generics.collections, async.fibers.context,
  async.deque, runtime.fibretable;

type
  TSchedPool = class;     { forward: workers and tasks point back to their pool }
  TWorker = class;        { forward: a bound task points to its worker }

  { Raised at a suspension point inside a fiber that has been cancelled via
    FiberCancel, so cleanup runs through normal try/finally on the fiber's
    own stack (design [#scheduler-cancellation]). }
  EFiberCancelled = class(Exception)
  end;

  { Lifecycle of a scheduled fiber.
      fsReady     — in the run queue, waiting for the worker
      fsRunning   — currently executing on the worker
      fsSleeping  — parked in the timer heap (FiberSleep)
      fsDone      — entry procedure returned normally
      fsFailed    — entry procedure left via an unhandled exception; the
                    root frame contained it (FailMessage holds the message)
      fsCancelled — unwound via an unhandled EFiberCancelled }
  TFiberState = (fsReady, fsRunning, fsSleeping, fsDone, fsFailed,
    fsCancelled, fsBlocked);

  { A fiber body as a closure (SpawnFiber's closure overload). }
  TFiberClosure = reference to procedure;

  { Told when a fiber becomes ready outside a run (SetFiberReadyHook). }
  TFiberReadyHook = reference to procedure;

  TFiberTask = class;

  { Told of a fiber that failed in a FiberRunReady (SetFiberFailedHook). }
  TFiberFailedHook = reference to procedure(ATask: TFiberTask);

  { Control block of one scheduled fiber.  Returned by SpawnFiber as the
    fiber's handle; remains valid (queryable) after the fiber completes,
    until ResetScheduler.  NextReady and HeapIndex are the intrusive run-
    queue link and timer-heap slot. }
  TFiberTask = class
  public
    Fib: PFiber;             { L0 control block; nil once the fiber is done }
    Proc: TFiberProc;
    Arg: Pointer;
    { The body when spawned as a closure (Proc is then unused); dropped once
      the fiber finishes, so a handle kept afterwards keeps no captures. }
    Closure: TFiberClosure;
    State: TFiberState;
    { Intrusive FIFO link (run queue / injector).  NON-OWNING: the sole owner
      of every task is its pool's AllTasks (multicore) or the worker's Tasks list (single
      worker).  A RETAINING intrusive link would form ARC retains between tasks
      and with the injector head/tail cursors that never balance cleanly, so a
      task's refcount never returns to the owner-only count and it is never
      freed — a per-fiber leak that creeps the arena registry ~one arena per
      few-thousand-fiber batch on a persistent pool. }
    [Unretained] NextReady: TFiberTask;
    Deadline: Int64;         { absolute CLOCK_MONOTONIC ns, when fsSleeping }
    HeapIndex: Int32;      { slot in the timer heap; -1 when not queued }
    Cancelled: Boolean;      { FiberCancel was called; stays True (for polling) }
    FCancelDelivered: Boolean; { backs CancelDelivered }
    NoCancelDepth: Int32;    { > 0 inside NonCancellable (nested blocks count) }
    FailMessage: string;     { set by the root frame on fsFailed/fsCancelled }
    { Park handshake word (async.sync park/resume): PK_RUNNING/PK_PARKING/
      PK_PARKED/PK_NOTIFIED.  POINTER-WIDTH (Int64) because the atomic CAS on it
      goes through _AtomicCASPtr, which operates on a full 64-bit word — a
      32-bit field would let the adjacent field's bytes into the comparison and
      the CAS would never match (a real bug that caused a hot-spin livelock). }
    ParkState: Int64;
    OwnerIndex: Int;          { slot in the scheduler's live-task list }
    { The pool that owns this task (set by SpawnFiber).  FiberResume and
      FiberCancel route through it.  NON-OWNING: the pool owns its tasks, and a
      retaining back-pointer would form a cycle.  A handle must not be resumed
      or cancelled after its pool has been freed. }
    [Unretained] Pool: TSchedPool;
    { The task's entry in the published fibre table (runtime.fibretable) and
      the id it had when it was spawned; nil / 0 when the table was full.  The
      entry array is never freed and an id is never reused, so these stay safe
      to use from any thread after the fibre is gone (FiberEntryFlag checks the
      id).  FiberCancel sets the entry's cancel-pending flag through them. }
    TabEntry: PFibreEntry;
    TabId: UInt64;
    { Timed park (FiberParkCurrentTimed).  TimedPark is nonzero while the task
      sits in its worker's timer heap as a timed park; only the heap's owning
      worker writes it.  TimedOut is set by that worker when the deadline, not
      a FiberResume, ended the park. }
    TimedPark: Int32;
    TimedOut: Boolean;
    { Bind nesting depth (card B5), written only by the fibre itself while it
      runs.  BoundWorker is the worker the outermost FiberBind ran on, nil
      while unbound.  NON-OWNING: the pool owns its workers. }
    BindCount: Int32;
    [Unretained] BoundWorker: TWorker;
    constructor Create;
    procedure SetCancelDelivered(AValue: Boolean);
    { EFiberCancelled was already raised once.  Setting it also clears the
      entry's cancel-pending flag (cancellation was requested and is now
      delivered); every writer, including async.wait's, goes through here. }
    property CancelDelivered: Boolean read FCancelDelivered
      write SetCancelDelivered;
  end;

  { Intrusive FIFO run queue: the single worker pushes woken/spawned tasks at
    the tail and pops at the head.  The multicore step replaces this with a
    Chase-Lev deque per worker; the interface (Push/Pop) is the part the
    scheduler loop depends on. }
  TRunQueue = class
  private
    { RAW cursors into the owner-held task chain (NextReady is [Unretained]).
      ARC-typed head/tail here would leave a dangling retain on drain and leak
      the task — the same non-owning-cursor discipline the injector uses. }
    FHead: Pointer;
    FTail: Pointer;
    FCount: Int32;
  public
    procedure Push(ATask: TFiberTask);
    function Pop: TFiberTask;
    property Count: Int32 read FCount;
  end;

  { 4-ary min-heap over TFiberTask.Deadline (absolute monotonic ns).  Serves
    FiberSleep now, I/O deadlines and scope timeouts later.  Remove supports
    cancellation of a sleeping fiber in O(depth) via the intrusive
    HeapIndex. }
  TTimerHeap = class
  private
    FItems: TList<TFiberTask>;
    procedure SiftUp(AIdx: Int);
    procedure SiftDown(AIdx: Int);
    function GetCount: Int;
  public
    constructor Create;
    procedure Push(ATask: TFiberTask);
    function PeekMin: TFiberTask;
    function PopMin: TFiberTask;
    procedure Remove(ATask: TFiberTask);
    { Raw heap-array access (unordered) — used by the multicore worker loop to
      scan for cancelled sleepers.  0 <= AIdx < Count. }
    function HeapItem(AIdx: Int): TFiberTask;
    property Count: Int read GetCount;
  end;

  { Per-worker scheduler state.  L1 has exactly one worker, driven by
    RunScheduler on the calling thread; the multicore step adds N of these
    (each on its own OS thread, with a stealing deque and a shared injector
    queue) without changing the fields the loop depends on. }
  TWorker = class
  public
    RunQ: TRunQueue;
    Timers: TTimerHeap;
    SchedFib: PFiber;         { the scheduler loop's own L0 context }
    Current: TFiberTask;      { task executing on this worker; nil in the loop }
    Tasks: TList<TFiberTask>; { every spawned task; keeps handles valid }
    LiveCount: Int32;       { spawned and not yet finished }
    PollTick, NextPoll: Int64;
    Running: Boolean;         { re-entrancy guard for RunScheduler }

    { --- multicore fields (L1 multicore; single-worker path ignores them) --- }
    Id: Int32;              { index into the pool's Workers }
    Deque: TWorkStealDeque;   { per-worker Chase-Lev run queue (owner = this) }
    Handoff: TFiberTask;      { LIFO hand-off slot for a just-woken fiber }
    ParkWord: Int32;        { futex word: 0 = may sleep, 1 = wake pending }
    { Pinned queue (card B5): ready tasks bound to THIS worker.  A raw,
      non-owning intrusive FIFO (NextReady) guarded by PinnedMtx; only this
      worker pops it, any thread may push.  PickTick alternates the preference
      between it and the deque. }
    PinnedHead: Pointer;
    PinnedTail: Pointer;
    PinnedMtx: array[0..7] of Int64;
    PickTick: Int32;
    { The pool this worker belongs to.  NON-OWNING (the pool owns its workers). }
    [Unretained] Pool: TSchedPool;
    constructor Create;
  end;

  TWorkerArray = array of TWorker;

  { One scheduler instance (card B0, decision Y3a): everything that used to be
    process-wide scheduler state.  Several pools coexist in one process.

    A pool is either DEFAULT-STYLE (AOwnThreads = False; the legacy model:
    worker 0 is the thread that calls Run, workers 1..N-1 are pthreads that
    park between batches, and a Run returns when the batch's fibers have all
    finished) or OWN-THREADS (AOwnThreads = True: all N workers are pthreads
    started by Start; there is no batch, the pool runs fibers as they are
    spawned until Shutdown, and no caller drives it).  Before Start, only the
    default pool accepts fibers: it has the single-worker mode RunScheduler
    drives.  Any other pool raises from Spawn until it is started.

    The fields are public because the scheduler loop (free procedures in the
    implementation) works on them; application code uses the methods.  Fields
    are not thread-safe to read except where the implementation says so. }
  TSchedPool = class
  public
    IsDefault: Boolean;       { the process's default pool }
    { Single-worker state (RunScheduler path; default pool, before Start). }
    SingleWorker: TWorker;
    { Multicore state (between Start and Shutdown). }
    Multicore: Boolean;
    Active: Boolean;          { Start has run and Shutdown has not }
    OwnThreads: Boolean;      { all workers on their own threads, no batches }
    ExternalThreads: Boolean; { the workers run on threads the caller supplies
                                (StartExternal / RunWorker), not on pthreads
                                this pool creates }
    ExtEntered: Int;          { atomic: RunWorker calls that have entered }
    ExtActive: Int;           { atomic: RunWorker calls still inside the loop }
    Workers: TWorkerArray;
    NumWorkers: Int;
    Threads: array of Int64;  { pthread handles, joined at Shutdown }
    GlobalLive: Int;          { atomic: fibers spawned and not yet finished }
    StopFlag: Int;            { atomic: 1 = current BATCH drained (worker 0's
                                drive loop returns; peers PARK, they do NOT exit
                                unless ShutdownFlag is also set) }
    ShutdownFlag: Int;        { atomic: 1 tells parked peer threads to LEAVE
                                their loop so they can be joined; only Shutdown
                                sets it }
    CancelGen: Int;           { atomic: bumped on every FiberCancel }
    { Global injector FIFO head/tail.  RAW Pointer, not TFiberTask: a NON-OWNING
      intrusive work list (the sole owner of every task is AllTasks).  ARC-typed
      head/tail would each hold a retain while a task is queued and leak a net
      +1 per task. }
    InjectorHead: Pointer;
    InjectorTail: Pointer;
    InjectorMtx: array[0..7] of Int64;   { guards the injector FIFO }
    AllTasks: TList<TFiberTask>; { keeps every handle alive; guarded by TaskMtx }
    TaskMtx: array[0..7] of Int64;       { pthread_mutex_t buffer }

    constructor Create;
    { Create the workers (and, for AOwnThreads, all their threads).
      ANumWorkers <= 0 defaults to GetCPUCount.  Raises if the pool is already
      active. }
    procedure Start(ANumWorkers: Int; AOwnThreads: Boolean);
    { As Start(ANumWorkers, True) except that the pool creates no threads: the
      caller supplies one thread per worker and runs RunWorker(I) on it for
      each I in 0..N-1 (TFiberPool runs them on the threads of its
      TThreadPool).  Every RunWorker must have been dispatched before Shutdown
      is called.  Raises if the pool is already active. }
    procedure StartExternal(ANumWorkers: Int);
    procedure StartPool(ANumWorkers: Int; AOwnThreads: Boolean;
      AExternal: Boolean);
    { Run worker AIndex's loop on the CALLING thread (a pool started by
      StartExternal): the thread is a marked shared-pool worker until the pool
      is shut down, then RunWorker returns and the thread is the caller's again.
      Raises if the pool is not an active external pool, the index is out of
      range or every worker is already running. }
    procedure RunWorker(AIndex: Int);
    { The number of RunWorker calls that have entered their loop. }
    function ExternalEntered: Int;
    { Default-style pools only: run the spawned fibers to completion with the
      calling thread as worker 0, then return; the peers park.  Raises on an
      own-threads pool or a pool that is not active. }
    procedure Run;
    { Stop the workers, join their threads and tear the workers down.  Fibers
      still live are abandoned.  Raises if the pool is not active. }
    procedure Shutdown;
    { Spawn AProc(AArg) on THIS pool (see SpawnFiber).  Thread-safe once the
      pool is started; single-worker mode is for the one thread that also runs
      RunScheduler. }
    function Spawn(AProc: TFiberProc; AArg: Pointer;
      AStackSize: Int64; AClosure: TFiberClosure = nil): TFiberTask;
    { Spawned and not yet finished fibers of this pool. }
    function LiveCount: Int;
  end;

{ The process's default pool: always exists, drives the legacy API, receives a
  SpawnFiber from any thread that is not a worker of another pool. }
function DefaultPool: TSchedPool;

{ The pool of the calling thread's worker; the default pool when the caller is
  not a worker. }
function CurrentPool: TSchedPool;

{ Spawn AProc(AArg) as a scheduled fiber on the caller's current pool (the pool
  of the worker the caller runs on; the default pool from any other thread).
  The fiber runs when RunScheduler drives the run queue (spawning never
  switches).  AStackSize is the usable stack in bytes (0 =
  FiberDefaultStackSize).  The returned handle stays valid after completion —
  State/FailMessage remain queryable until ResetScheduler. }
function SpawnFiber(AProc: TFiberProc; AArg: Pointer;
  AStackSize: Int64 = 0): TFiberTask; overload;

{ Spawn the closure AProc as a scheduled fiber, as above.  The task keeps
  the closure (and what it captured) alive until the fiber finishes. }
function SpawnFiber(AProc: TFiberClosure; AStackSize: Int64 = 0): TFiberTask; overload;

{ Run the DEFAULT pool's single-worker scheduler loop on the calling thread
  until every spawned fiber has finished (fsDone/fsFailed/fsCancelled).  When no fiber is ready the worker
  sleeps until the nearest timer deadline — it never busy-waits. }
procedure RunScheduler;

{ Cooperatively give up the worker: requeue the current fiber at the tail of
  the run queue and switch to the scheduler.  Off-scheduler (not inside a
  spawned fiber) it is a no-op. }
procedure FiberYield;

{ Park the current fiber in the timer heap for AMillis milliseconds; the
  scheduler runs other fibers meanwhile and requeues this one when the
  deadline fires.  Off-scheduler it degrades to a plain blocking OS sleep
  (the same blocking-fallback posture the design gives L3 fiber I/O). }
procedure FiberSleep(AMillis: Int64);

{ Request cancellation of a fiber (design [#scheduler-cancellation]), routed
  through the task's own pool.  Sets
  the task's Cancelled flag; if the fiber is parked in the timer heap it is
  woken immediately.  The fiber observes cancellation at its next (or
  current) suspension point, where EFiberCancelled is raised ONCE so cleanup
  runs through normal try/finally on its own stack; later waits during
  unwinding block normally and Cancelled stays True for polling (delivered-once,
  not sticky).  Inside NonCancellable delivery is deferred.  A fiber that never
  suspends again simply runs to completion.  Cancelling a finished fiber is a no-op. }
procedure FiberCancel(ATask: TFiberTask);

{ Request a SECOND delivery of an already-cancelled fibre's EFiberCancelled.
  For TTaskGroup's follow-up cancel: a child that swallowed the first
  EFiberCancelled and waits again is stopped only if the group asks again.
  Clears CancelDelivered so the next suspension point raises once more, then
  wakes the fibre the way FiberCancel does.  Does nothing unless the fibre is
  Cancelled, not yet finished, its delivery has already happened, and it is
  not inside NonCancellable (a pending cancellation there is delivered at the
  first wait after the block, as usual). }
procedure FiberCancelAgain(ATask: TFiberTask);

type
  TNonCancellableProc = reference to procedure;

{ Run AProc with cancellation deferred.  Waits inside are uninterruptible: a
  FiberCancel that arrives stays pending (Cancelled is set, delivery is not
  marked), does not wake a fibre parked inside, and EFiberCancelled raises at
  the first wait after the outermost block ends.  Nested blocks behave as one.
  I/O deadlines are unaffected (a timeout resumes the fibre; it never cancels
  it).  Off a scheduler it just calls AProc. }
procedure NonCancellable(AProc: TNonCancellableProc);

{ Number of spawned fibers that have not yet finished. }
function SchedulerLiveCount: Int;

{ Drop all task handles and the worker state so a fresh scheduling round
  starts clean.  Only legal when the scheduler is not running and no fiber
  is still live. }
procedure ResetScheduler;

{ Current CLOCK_MONOTONIC time in nanoseconds (the timer-heap key space). }
function MonotonicNowNs: Int64;

{ ------------------------------------------------------------------------- }
{ HOST EVENT LOOP                                                           }
{ ------------------------------------------------------------------------- }

{ A program that already runs an event loop of its own (a GUI toolkit's)
  drives the default pool's single worker from that loop instead of from
  RunScheduler, so fibers run on the loop's thread between its events and can
  touch what only that thread may.  The loop:

    * calls FiberRunReady when told a fiber is ready (the ready hook), when
      FiberNextDeadline passes, and when the reactor has I/O pending
      (TReactor.WaitPending, on a helper thread);
    * calls it again while FiberReadyCount is above zero, letting its own
      events in between: a fiber that yields lets the loop run.

  Fibers are resumed on the loop's thread only, as under RunScheduler; a
  thread wakes one through the reactor (a pipe), as ResolveHostFiber does. }

{ Run, on the calling thread, every fiber ready now: due sleepers and
  fibers whose I/O is ready included, each to its next suspension.  Never
  blocks; a fiber made ready meanwhile (one that yields, one spawned)
  waits for the next call.  Returns the number run.  Inside a fiber, or
  while RunScheduler runs, it does nothing and returns 0.  Finished fibers
  are dropped from the scheduler; a handle the program kept stays valid. }
function FiberRunReady: Int;

{ The number of fibers ready to run. }
function FiberReadyCount: Int;

{ When the nearest sleeping fiber is due (MonotonicNowNs time), or -1 when
  none sleeps. }
function FiberNextDeadline: Int64;

{ AHook is called, on the thread that made it ready, when a fiber becomes
  ready while no run is under way (spawned, or resumed by an event,
  mutex or channel), so a host loop can schedule a FiberRunReady.  nil
  removes it. }
procedure SetFiberReadyHook(AHook: TFiberReadyHook);

{ AHook is called by FiberRunReady, on its thread and off the fiber's
  stack, for each fiber that ended by an exception (State fsFailed, the
  message in FailMessage; a cancelled fiber has not failed), so a host can
  report it as it reports an exception escaping its own event handlers.
  An exception AHook raises leaves FiberRunReady; the fibers it had not
  run yet stay ready.  nil removes it. }
procedure SetFiberFailedHook(AHook: TFiberFailedHook);

{ ------------------------------------------------------------------------- }
{ L1 MULTICORE (docs/async-networking-design.adoc, [#scheduler])            }
{ ------------------------------------------------------------------------- }

{ Run the scheduler across ANumWorkers OS threads until every spawned fiber
  has finished.  ANumWorkers <= 0 defaults to GetCPUCount.  Worker 0 runs on
  the calling thread; workers 1..N-1 each get their own pthread.

  Scheduling per worker follows the design: LIFO hand-off slot -> local
  Chase-Lev deque (PopBottom) -> steal from a random peer -> global injector
  queue.  Idle workers PARK on a futex (never busy-wait) and are woken when a
  task is handed to them or spawned into the injector.

  INJECTOR FAIRNESS: the injector is consulted last in the order above, so on
  its own it would starve behind a worker whose deque never empties (fibres that
  only yield).  Every INJECTOR_EVERY-th pick of a worker therefore tries the
  pool's injector FIRST, ahead of the hand-off slot, deque and steals; a freshly
  injected fibre starts within INJECTOR_EVERY picks of some worker of its pool.
  The check peeks the injector head without the lock, so the common pick pays
  one counter increment and one load.

  Fibers spawned with SpawnFiber from inside a worker land on that worker's
  local deque; spawns from outside any worker go to the global injector.

  The leak tracker is a lockless global table and is SUSPENDED for the whole
  run (N>1), then restored — running it under concurrent create/release would
  corrupt it (design <<rtl-prerequisites>>).  Existing single-worker
  RunScheduler is unchanged and does not touch the tracker. }
procedure RunSchedulerMC(ANumWorkers: Int = 0);

{ True while the default pool is multicore (RunSchedulerMC is on the stack or
  a pool is started). }
function SchedulerIsMulticore: Boolean;

{ ------------------------------------------------------------------------- }
{ PERSISTENT WORKER-THREAD POOL (docs/async-networking-design.adoc,          }
{ [#scheduler])                                                              }
{ ------------------------------------------------------------------------- }

{ The per-call RunSchedulerMC creates and joins its N-1 peer OS threads on
  EVERY call.  That churns OS threads and — because a worker thread only hands
  its runtime.mem allocator arenas back at THREAD EXIT — makes the arena
  registry grow across repeated runs (thread-exit churn + lazy-reclaim lag).

  The pool separates POOL lifecycle from BATCH lifecycle: the peer threads are
  created ONCE (FiberPoolStart) and PARK between batches instead of exiting, so
  their arenas stay hot and are reused across every batch.  A batch is driven by
  FiberPoolRun (worker 0 runs on the calling thread, returns when the batch's
  fibers have all finished; the peers park for the next batch).  FiberPoolShutdown
  signals the peers to leave their loops, joins them, and tears the pool down.

  Fibers spawned between FiberPoolStart and a FiberPoolRun (and re-spawned for a
  SECOND FiberPoolRun on the same pool) route into the injector and run on the
  batch.  The leak tracker is suspended for the whole pool lifetime (across every
  batch), not toggled per batch. }

{ Legacy API on the DEFAULT pool (DefaultPool); the TSchedPool methods Start,
  Run and Shutdown do the work.  Create the pool once.  ANumWorkers <= 0
  defaults to GetCPUCount.  Worker 0
  drives on the calling thread during each FiberPoolRun; workers 1..N-1 live on
  their own pthreads, parked until the first batch.  Raises if a pool or a
  per-call RunSchedulerMC is already active. }
procedure FiberPoolStart(ANumWorkers: Int = 0);

{ Drive the currently-spawned fibers to completion on the pool.  Returns when
  every fiber of THIS batch has finished; the peer threads then park, ready for
  the next FiberPoolRun.  Legal to call repeatedly on the same pool. }
procedure FiberPoolRun;

{ Signal shutdown, wake and join the peer threads, destroy the workers and tear
  the pool down.  The leak tracker is restored here. }
procedure FiberPoolShutdown;

{ True while the default pool is active (between FiberPoolStart and
  FiberPoolShutdown). }
function FiberPoolIsActive: Boolean;

{ ------------------------------------------------------------------------- }
{ Park / resume — the primitive the fiber-aware sync objects build on        }
{ ------------------------------------------------------------------------- }

{ The task currently running on this worker (nil off any scheduler).  A
  fiber-aware sync primitive records this before parking so a waker can
  resume it. }
function CurrentFiberTask: TFiberTask;

{ Park the CURRENT fiber: mark it fsBlocked and switch to the scheduler
  WITHOUT enqueuing it anywhere.  It stays off every run queue until a
  matching FiberResume.  The caller (a sync primitive) must have already
  recorded the current task (CurrentFiberTask) on its wait list under its own
  lock, so a concurrent FiberResume can find it.  Off-scheduler it is a
  no-op (returns immediately) — callers must handle the non-fiber path
  themselves (e.g. a blocking OS wait).  Observes cancellation on resume:
  raises EFiberCancelled (once) if the task was cancelled while parked. }
procedure FiberParkCurrent;

{ Park without delivering cancellation. A pending cancellation leaves the
  fibre runnable so the caller can arbitrate against an already granted wait. }
procedure FiberParkShielded;

{ Park the CURRENT fibre like FiberParkCurrent, but also in the per-pool timer
  heap (the one FiberSleep uses) for at most AMillis milliseconds, so the
  scheduler sees the wait: a single-worker RunScheduler sleeps to the deadline
  instead of reporting a stall.  Returns True when a FiberResume (or a
  notification already pending) ended the park, False when the deadline did.
  A FiberResume racing the deadline resumes the fibre exactly once: both claim
  the park by a CAS on the task's park word.  Cancellation is observed exactly
  as FiberParkCurrent does (raises EFiberCancelled once; deferred inside
  NonCancellable, where FiberCancel does not wake the fibre).  The task is
  published as Blocked in the fibre table.  AMillis <= 0 returns False at once.
  Off-scheduler it is a no-op returning True.  As with FiberParkCurrent, the
  caller must have recorded the current task where a waker can find it. }
function FiberParkCurrentTimed(AMillis: Int64): Boolean;

{ Make a parked (fsBlocked) fiber runnable again: push it to a run queue of
  the pool that owns the task and wake a worker of that pool.  Safe to call from any worker thread or the main thread.  A
  task that is not fsBlocked is ignored (idempotent against double-resume). }
procedure FiberResume(ATask: TFiberTask);

{ Shared-pool worker mark of the calling OS thread (card B4).  A thread is
  marked while it runs a shared pool's worker loop (McWorkerLoop, RunScheduler)
  and the previous mark is restored on exit.  async.wait's IsSharedWorkerThread
  reads it.  A dedicated thread is never marked. }
function FiberSharedWorker: Boolean;
procedure SetFiberSharedWorker(AValue: Boolean);

{ Bind the CALLING fibre to the OS thread (worker) that is running it, until
  the matching FiberUnbind (card B5).  Bindings nest: only the outermost call
  records the worker; only the outermost FiberUnbind makes the fibre eligible
  to migrate again.  While bound, every resumption (after FiberYield,
  FiberSleep, an I/O or lock wait, a timed park or a cancellation wake) runs on
  that worker: a wake of a parked bound fibre goes to the worker's pinned
  queue, which only that worker drains, and work stealing never sees it.  The
  fibre table entry shows the Bound flag and BoundOsThread.  If the worker is
  busy running another fibre when a bound fibre becomes ready, the fibre waits
  in the pinned queue and BoundDelayedCount grows; a worker that never yields
  while it waits on the bound fibre deadlocks (documented, not compensated).
  Off a fibre (no current task) both calls do nothing. }
procedure FiberBind;
{ Undo one FiberBind of the calling fibre.  Returns False, changing nothing,
  when the fibre is not bound (an unmatched Unbind).  Off a fibre it returns
  True and does nothing. }
function FiberUnbind: Boolean;
{ The calling fibre's bind depth (0 when unbound or off a fibre). }
function FiberBindDepth: Int;
{ How many times a bound fibre became ready while its worker was running
  another fibre and had to wait in the pinned queue (process-wide, atomic). }
function BoundDelayedCount: Int64;

{ True (the default) makes a blocking OS-thread wait on a marked thread raise
  EBlockingWaitError.  A release build (no --debug leak tracker, detected when
  the first pool starts) sets it False: such a wait is counted and proceeds. }
function SharedWorkerRaises: Boolean;
procedure SetSharedWorkerRaises(AValue: Boolean);

implementation

uses
  runtime.atomic, runtime.thread, runtime.context, async.reactor,
  { The project's ONE target-driven conditional: pull in the reactor adapter
    for the RESOLVED --target (OS defines follow --target, not the build
    host, so cross-compilation picks the right adapter in both directions).
    The adapter's initialization registers itself in GReactorFactory. }
  {$IFDEF FREEBSD}
  async.reactor.kqueue;
  {$ELSE}
  {$IFDEF DARWIN}
  async.reactor.kqueue;
  {$ELSE}
  {$IFDEF WINDOWS}
  async.reactor.poll;
  {$ELSE}
  async.reactor.epoll;
  {$ENDIF}
  {$ENDIF}
  {$ENDIF}

{ Portable libc bindings — same names on Linux and FreeBSD. }
function _libc_clock_gettime(AClockId: Int32; ATs: Pointer): Int32;
  external name 'clock_gettime';
function _libc_nanosleep(AReq, ARem: Pointer): Int32;
  external name 'nanosleep';

{ Park/wake primitives for idle workers — the link-time per-OS seam from
  rtl.platform.layout.<os> (Linux: raw futex(2) private ops; FreeBSD:
  _umtx_op(2)).  _ParkWait blocks while the 32-bit word at AAddr equals
  AExpected, bounded by the RELATIVE timespec at ATs (never nil).  Results
  are ignored by the scheduler (a spurious wake just re-checks the queues). }
procedure _ParkWait(AAddr: Pointer; AExpected: Int32; ATs: Pointer);
  external name '_ParkWait';
procedure _ParkWake(AAddr: Pointer; ACount: Int32);
  external name '_ParkWake';

{ The target's CLOCK_MONOTONIC clockid (Linux 1, FreeBSD 4) — same seam. }
function _ClockMonotonicId: Int32; external name '_ClockMonotonicId';

{ Exception-state and leak-tracker hooks from the RTL. }
function _LeakTrackerSuspend: Boolean; external name '_LeakTrackerSuspend';
procedure _LeakTrackerResume(APrev: Boolean);
  external name '_LeakTrackerResume';
function _LeakTrackerIsEnabled: Boolean; external name '_LeakTrackerIsEnabled';

const
{ Park handshake states (async.sync park/resume).  A cross-thread waker must
  never enqueue a task while its fiber is still executing on its own stack
  (between committing to park and the FiberSwitch that saves the context) —
  that is two threads on one stack.  The four states serialise ownership of the
  wake:
    PK_RUNNING(0)  — not parking.
    PK_PARKING(1)  — the fiber set fsBlocked and is switching away; its context
                     is NOT yet safely saved.
    PK_PARKED(2)   — the owning worker confirmed the switch completed; the task
                     is off every run queue and safe to enqueue.
    PK_NOTIFIED(3) — a waker fired; whoever owns the transition enqueues it.
    PK_PARKED_TIMED(4) — PK_PARKED for a TIMED park (FiberParkCurrentTimed): the
                     task is also in its owning worker's timer heap, which only
                     that worker may touch.  A waker and the deadline both claim
                     the park with a CAS from this value to PK_RUNNING; exactly
                     one wins.  The waker then does NOT enqueue the task: it
                     bumps the pool's CancelGen and wakes the workers, and the
                     owning worker's sweep takes the claimed task out of its
                     heap and enqueues it.  The deadline's winner (the owner's
                     own drain) marks TimedOut and enqueues it directly. }
  PK_RUNNING  = 0;
  PK_PARKING  = 1;
  PK_PARKED   = 2;
  PK_NOTIFIED = 3;
  PK_PARKED_TIMED = 4;

type
  TTimeSpec = record
    Sec: Int64;
    NSec: Int64;
  end;

function MonotonicNowNs: Int64;
var
  Ts: TTimeSpec;
begin
  Ts.Sec := 0;
  Ts.NSec := 0;
  _libc_clock_gettime(_ClockMonotonicId(), @Ts);
  Result := Ts.Sec * Int64(1000000000) + Ts.NSec;
end;

{ ---------------------------------------------------------------------------
  TFiberTask
  --------------------------------------------------------------------------- }

constructor TFiberTask.Create;
begin
  Self.HeapIndex := -1;
  Self.State := fsReady;
  Self.ParkState := 0;
  Self.Cancelled := False;
  Self.FCancelDelivered := False;
  Self.NoCancelDepth := 0;
  Self.TabEntry := nil;
  Self.TabId := 0;
  Self.TimedPark := 0;
  Self.TimedOut := False;
  Self.BindCount := 0;
  Self.BoundWorker := nil;
end;

procedure TFiberTask.SetCancelDelivered(AValue: Boolean);
begin
  Self.FCancelDelivered := AValue;
  if AValue then
    FiberEntryFlag(Self.TabEntry, Self.TabId, FFLAG_CANCEL_PENDING, False);
end;

{ ---------------------------------------------------------------------------
  TRunQueue — intrusive FIFO
  --------------------------------------------------------------------------- }

procedure TRunQueue.Push(ATask: TFiberTask);
begin
  ATask.NextReady := nil;
  if Self.FTail = nil then
  begin
    Self.FHead := Pointer(ATask);
    Self.FTail := Pointer(ATask);
  end
  else
  begin
    TFiberTask(Self.FTail).NextReady := ATask;
    Self.FTail := Pointer(ATask);
  end;
  Self.FCount := Self.FCount + 1;
end;

function TRunQueue.Pop: TFiberTask;
var
  Head: Pointer;
begin
  { Navigate via a RAW pointer so only the single Result cast retains (a
    second `TFiberTask(FHead)` local would add an unbalanced phantom retain and
    leak the task — the deque/injector non-owning-cursor discipline). }
  Head := Self.FHead;
  if Head = nil then
    Exit(nil);
  Self.FHead := Pointer(TFiberTask(Head).NextReady);
  if Self.FHead = nil then
    Self.FTail := nil;
  TFiberTask(Head).NextReady := nil;
  Self.FCount := Self.FCount - 1;
  Result := TFiberTask(Head);
end;

{ ---------------------------------------------------------------------------
  TTimerHeap — 4-ary min-heap keyed by Deadline
  --------------------------------------------------------------------------- }

constructor TTimerHeap.Create;
begin
  Self.FItems := TList<TFiberTask>.Create();
end;

function TTimerHeap.GetCount: Int;
begin
  Result := Self.FItems.Count;
end;

function TTimerHeap.HeapItem(AIdx: Int): TFiberTask;
begin
  Result := Self.FItems[AIdx];
end;

procedure TTimerHeap.SiftUp(AIdx: Int);
var
  Item: TFiberTask;
  Parent: TFiberTask;
  ParentIdx: Int;
begin
  Item := Self.FItems[AIdx];
  while AIdx > 0 do
  begin
    ParentIdx := (AIdx - 1) div 4;
    Parent := Self.FItems[ParentIdx];
    if Parent.Deadline <= Item.Deadline then
      Break;
    Self.FItems[AIdx] := Parent;
    Parent.HeapIndex := AIdx;
    AIdx := ParentIdx;
  end;
  Self.FItems[AIdx] := Item;
  Item.HeapIndex := AIdx;
end;

procedure TTimerHeap.SiftDown(AIdx: Int);
var
  Item: TFiberTask;
  Child: TFiberTask;
  N, First, Best, I: Int;
begin
  Item := Self.FItems[AIdx];
  N := Self.FItems.Count;
  while True do
  begin
    First := AIdx * 4 + 1;
    if First >= N then
      Break;
    Best := First;
    I := First + 1;
    while (I < N) and (I <= First + 3) do
    begin
      if Self.FItems[I].Deadline < Self.FItems[Best].Deadline then
        Best := I;
      I := I + 1;
    end;
    Child := Self.FItems[Best];
    if Item.Deadline <= Child.Deadline then
      Break;
    Self.FItems[AIdx] := Child;
    Child.HeapIndex := AIdx;
    AIdx := Best;
  end;
  Self.FItems[AIdx] := Item;
  Item.HeapIndex := AIdx;
end;

procedure TTimerHeap.Push(ATask: TFiberTask);
begin
  Self.FItems.Add(ATask);
  ATask.HeapIndex := Self.FItems.Count - 1;
  Self.SiftUp(Self.FItems.Count - 1);
end;

function TTimerHeap.PeekMin: TFiberTask;
begin
  if Self.FItems.Count = 0 then
    Exit(nil);
  Result := Self.FItems[0];
end;

function TTimerHeap.PopMin: TFiberTask;
begin
  Result := Self.PeekMin();
  if Result <> nil then
    Self.Remove(Result);
end;

procedure TTimerHeap.Remove(ATask: TFiberTask);
var
  Idx, LastIdx: Int;
  Last: TFiberTask;
begin
  Idx := ATask.HeapIndex;
  if Idx < 0 then
    Exit;
  LastIdx := Self.FItems.Count - 1;
  Last := Self.FItems[LastIdx];
  Self.FItems.Delete(LastIdx);
  ATask.HeapIndex := -1;
  if Idx <= LastIdx - 1 then
  begin
    Self.FItems[Idx] := Last;
    Last.HeapIndex := Idx;
    Self.SiftDown(Idx);
    Self.SiftUp(Idx);
  end;
end;

{ ---------------------------------------------------------------------------
  The worker and the scheduler loop
  --------------------------------------------------------------------------- }

constructor TWorker.Create;
begin
  Self.RunQ := TRunQueue.Create();
  Self.Timers := TTimerHeap.Create();
  Self.Tasks := TList<TFiberTask>.Create();
  Self.Id := 0;
  Self.Deque := nil;         { created lazily by the multicore path }
  Self.Handoff := nil;
  Self.ParkWord := 0;
  Self.PinnedHead := nil;
  Self.PinnedTail := nil;
  { The pinned queue's mutex MUST be initialised: a zeroed pthread_mutex_t is a
    valid mutex on glibc but NOT on macOS (lock returns EINVAL and excludes
    nothing), which let two threads race PinnedPush/PinnedPop on the queue's
    head and tail (card B5c: EXC_BAD_ACCESS at 0x28, the NextReady store through
    a nil tail). }
  pthread_mutex_init(@Self.PinnedMtx[0], nil);
  Self.PickTick := 0;
end;

var
  { The default pool: created in the initialization section, never freed. }
  GDefaultPool: TSchedPool;

  { Leak-tracker suspension shared by every active multicore pool.  The tracker
    is a lockless global table that must not run under concurrent create/
    release, so it is suspended while ANY pool is active: the first pool to
    start suspends it and remembers the previous state, the last pool to shut
    down restores it.  GLeakMtx guards both words. }
  GLeakMtx: array[0..7] of Int64;
  GLeakUsers: Int;
  GLeakPrev: Boolean;

  { False once a release build is detected (card B4): a blocking OS-thread wait
    on a shared worker is then counted instead of raised.  Sticky. }
  GSharedWorkerRaises: Boolean;

  { Bound fibres that became ready while their worker ran another fibre (card
    B5).  Atomic. }
  GBoundDelayed: Int64;

var
  { Multicore reactor-poller flag (atomic, 0/1).  At most ONE worker (of any
    pool) blocks in GReactor.Wait at a time; the others use the futex idle-park.
    A single poller avoids the epoll thundering-herd and the ambiguity of the
    same edge-triggered event being observed by several workers.  The poller
    resumes tasks through FiberResume, which routes each to its own pool, so one
    process-wide poller serves every pool.  A cross-thread wake (a spawn/resume)
    additionally calls GReactor.Wake so the poller returns and re-derives its
    work.  POINTER-WIDTH (Int64): _AtomicCASPtr operates on a full 64-bit word,
    so a 32-bit field would drag the adjacent variable's bytes into the compare
    (the ParkState-width gotcha). }
  GReactorPolling: Int64;
  GReactorRetireMtx: array[0..7] of Int64;
  GReactorRetired: TList<TFiberTask>;

threadvar
  { The worker whose scheduler loop is running on THIS OS thread.  Set by each
    multicore worker thread at start-up; nil off any worker thread.  The single
    -worker RunScheduler path leaves this nil and uses the default pool's
    SingleWorker directly.  Native TLS: it describes the OS thread. }
  [NativeTLS] GTLWorker: TWorker;
  { True on the OS thread running the single-worker RunScheduler loop (the
    default pool's single worker): its fibers run on that thread and no other. }
  [NativeTLS] GTLSingleRunner: Boolean;
  { True while this OS thread acts as a shared-pool worker (card B4). }
  [NativeTLS] GFibreSharedWorker: Boolean;

function DefaultPool: TSchedPool;
begin
  Result := GDefaultPool;
end;

function CurrentPool: TSchedPool;
var
  W: TWorker;
begin
  W := GTLWorker;
  if W <> nil then
    Result := W.Pool
  else
    Result := GDefaultPool;
end;

{ The worker the fiber-facing calls act on: this thread's multicore worker if
  any, else the default pool's single worker. }
function CurrentWorker: TWorker;
begin
  if GTLWorker <> nil then
    Result := GTLWorker
  else
    Result := GDefaultPool.SingleWorker;
end;

{ The worker whose CURRENT fiber, if any, is the caller: this thread's
  multicore worker, or the single worker when this is the thread running
  RunScheduler.  nil on any other thread -- a plain thread working while
  another runs the scheduler is off-scheduler, not in a fiber.  Taking the
  single worker on every thread made such a thread's blocking I/O park the
  scheduler thread's running fiber and switch to a stack it does not own
  (EXC_BAD_ACCESS in FiberSwitch under THttpClient.Get from a TThread). }
function FiberWorker: TWorker;
begin
  if GTLWorker <> nil then
    Result := GTLWorker
  else if GTLSingleRunner then
    Result := GDefaultPool.SingleWorker
  else
    Result := nil;
end;

{ The single worker of pool APool, created on first use.  Single-worker mode
  belongs to ONE thread (the one that spawns and runs RunScheduler), whichever
  worker thread the caller may otherwise be. }
function NeedSingleWorker(APool: TSchedPool): TWorker;
begin
  if APool.SingleWorker = nil then
  begin
    APool.SingleWorker := TWorker.Create();
    APool.SingleWorker.Pool := APool;
  end;
  Result := APool.SingleWorker;
end;

{ Blocking OS sleep (nanosleep).  An early EINTR return is harmless: the
  scheduler loop re-derives the remaining wait from the timer heap. }
procedure OsSleepNs(ANs: Int64);
var
  Ts: TTimeSpec;
begin
  if ANs <= 0 then
    Exit;
  Ts.Sec := ANs div Int64(1000000000);
  Ts.NSec := ANs mod Int64(1000000000);
  _libc_nanosleep(@Ts, nil);
end;

{ Entry wrapper every spawned fiber runs — the ROOT EXCEPTION FRAME.  A
  fresh fiber starts with an empty exception chain (P1), so before this
  frame existed an unhandled raise on a fiber aborted the whole process;
  now it unwinds to here, is recorded on the task handle, and the
  scheduler carries on with the other fibers.  An unhandled
  EFiberCancelled is the normal end of a cancelled fiber and is recorded
  as fsCancelled rather than a failure.  The current task is read from
  the worker — the scheduler sets Current before switching in.

  The same frame releases the fibre's managed fibre-local slots
  (runtime.context _ContextFinalise) on all three exits, after the workload or
  its unwinding and before the state is set and the stack and context are
  freed.  The fibre's own slot context is still the ACTIVE one while the
  finalisers run, so they may allocate or read other fibre-local variables. }
{ Forward declarations for the multicore helpers used by the fiber-facing
  calls above their definitions in the MULTICORE section below. }
procedure McRegisterTask(AP: TSchedPool; ATask: TFiberTask); forward;
procedure McSubmitReady(AP: TSchedPool; AW: TWorker; ATask: TFiberTask); forward;
procedure McRequestCancelWake(AP: TSchedPool); forward;
procedure WakeWorker(AW: TWorker); forward;
procedure WakeAllWorkers(AP: TSchedPool); forward;
procedure InjectorPush(AP: TSchedPool; ATask: TFiberTask); forward;
function InjectorPopRaw(AP: TSchedPool): Pointer; forward;
procedure McPushOwn(AW: TWorker; ATask: TFiberTask); forward;
procedure PinnedPush(AW: TWorker; ATask: TFiberTask); forward;

{ Block in the reactor up to AMaxWaitNs (0/negative => poll) and resume the
  fiber parked on every ready fd.  Returns the number of fibers resumed.  Used
  by the idle-park path of both schedulers when fds are registered.  Defined
  after FiberResume below. }
function ServiceReactor(AMaxWaitNs: Int64): Int; forward;

var
  GReadyHook: TFiberReadyHook;
  GFailedHook: TFiberFailedHook;

{ A fiber became ready on the single worker: tell the host loop, unless a
  run is under way and will reach it. }
procedure NotifyReady(AW: TWorker);
begin
  if (AW <> nil) and not AW.Running and (GReadyHook <> nil) then
    GReadyHook();
end;

{ Enqueue a task on the calling (owning) worker's own run queue. }
procedure EnqueueOwn(AW: TWorker; ATask: TFiberTask);
begin
  if AW.Pool.Multicore then
    McPushOwn(AW, ATask)
  else
    AW.RunQ.Push(ATask);
end;

{ A deadline fired for ATask, which the owning worker has just popped from its
  timer heap.  A sleeper simply becomes ready.  A timed park first claims the
  park word (PK_PARKED_TIMED -> PK_RUNNING): winning it means the deadline ended
  the park (TimedOut); losing means a FiberResume claimed it first.  Either way
  the task is enqueued here, exactly once. }
procedure FireTimer(AW: TWorker; ATask: TFiberTask);
begin
  if ATask.TimedPark <> 0 then
  begin
    if _AtomicCASPtr(@ATask.ParkState, Pointer(PK_PARKED_TIMED),
         Pointer(PK_RUNNING)) then
      ATask.TimedOut := True;
    ATask.TimedPark := 0;
  end;
  ATask.State := fsReady;
  EnqueueOwn(AW, ATask);
end;

{ Take every timed park that a FiberResume has already claimed out of the
  owner's timer heap and enqueue it.  Owner-only: the heap is the owning
  worker's.  Run when the pool's CancelGen changed (FiberResume bumps it). }
procedure SweepClaimedTimed(AW: TWorker);
var
  I: Int;
  Victims: TList<TFiberTask>;
  T: TFiberTask;
begin
  if AW.Timers.Count = 0 then
    Exit;
  Victims := TList<TFiberTask>.Create();
  try
    for I := 0 to AW.Timers.Count - 1 do
    begin
      T := AW.Timers.HeapItem(I);
      if (T.TimedPark <> 0) and
         (_AtomicAddInt64(@T.ParkState, 0) <> PK_PARKED_TIMED) then
        Victims.Add(T);
    end;
    for I := 0 to Victims.Count - 1 do
    begin
      T := Victims[I];
      AW.Timers.Remove(T);
      T.TimedPark := 0;
      T.State := fsReady;
      EnqueueOwn(AW, T);
    end;
  finally
    Victims.Free();
  end;
end;

procedure SchedFiberEntry(AArg: Pointer);
var
  W: TWorker;
  T: TFiberTask;
  Outcome: TFiberState;
begin
  { Grab the running task ONCE at entry.  The task is migration-stable (the
    same object whichever worker runs it), so holding it across the Proc call —
    which may park and resume on a different worker under work-stealing — is
    correct.  Read it via a WORKER LOCAL first (W := CurrentWorker(); T :=
    W.Current) rather than the chained CurrentWorker().Current: a class field
    read off a FUNCTION-CALL RESULT leaks the call's owned result on the native
    backend (the field-access-base release does not fire for this shape — see
    the call-result-field-read note in bugs.txt), which leaked one TFiberTask
    per fiber and crept the arena registry. }
  W := CurrentWorker();
  T := W.Current;
  Outcome := fsDone;
  try
    if T.Closure <> nil then
      T.Closure()
    else
      T.Proc(T.Arg);
  except
    on E: EFiberCancelled do
    begin
      Outcome := fsCancelled;
      T.FailMessage := E.Message;
    end;
    on E: Exception do
    begin
      Outcome := fsFailed;
      T.FailMessage := E.Message;
    end;
    else
    begin
      Outcome := fsFailed;
      T.FailMessage := 'unhandled exception (not an Exception descendant)';
    end;
  end;
  T.Closure := nil;
  { Managed fibre-local slots are released here, on the fibre's own stack,
    with its slot context still active, after the workload (or its unwinding)
    and before the state becomes Done/Failed/Cancelled and before the stack and
    context are freed.  Cancellation is delivered once and is deferred here, so
    a finaliser that waits is not cancelled again.  A finaliser that raises
    must not escape the root frame: the fibre's outcome stays as it was. }
  T.NoCancelDepth := T.NoCancelDepth + 1;
  try
    _ContextFinalise(CtxActive());
  except
  end;
  T.NoCancelDepth := T.NoCancelDepth - 1;
  { The outcome the fibre table shows once this fibre's final switch happens. }
  case Outcome of
    fsFailed:    T.Fib^.ParkAs := FST_FAILED;
    fsCancelled: T.Fib^.ParkAs := FST_CANCELLED;
  else
    T.Fib^.ParkAs := FST_DONE;
  end;
  T.State := Outcome;
end;

function SpawnFiber(AProc: TFiberProc; AArg: Pointer;
  AStackSize: Int64): TFiberTask;
begin
  Result := CurrentPool().Spawn(AProc, AArg, AStackSize);
end;

function SpawnFiber(AProc: TFiberClosure; AStackSize: Int64): TFiberTask;
begin
  Result := CurrentPool().Spawn(nil, nil, AStackSize, AProc);
end;

function TSchedPool.Spawn(AProc: TFiberProc; AArg: Pointer;
  AStackSize: Int64; AClosure: TFiberClosure): TFiberTask;
var
  W: TWorker;
  T: TFiberTask;
begin
  if (not Self.Multicore) and (not Self.IsDefault) then
    raise Exception.Create('SpawnFiber: pool is not started');
  T := TFiberTask.Create();
  T.Proc := AProc;
  T.Arg := AArg;
  T.Closure := AClosure;
  T.Pool := Self;
  T.Fib := FiberSpawn(@SchedFiberEntry, nil, AStackSize);
  if T.Fib = nil then
    raise Exception.Create('SpawnFiber: cannot map a fiber stack');
  T.TabEntry := T.Fib^.TabEntry;
  if T.TabEntry <> nil then
    T.TabId := T.TabEntry^.Id;

  if Self.Multicore then
  begin
    { Multicore: the task belongs to the whole run, not one worker.  Keep the
      handle alive on the pool's task list, bump the pool's live count, and
      hand the ready task to the current worker's deque (when the caller is a
      worker OF THIS POOL) or the pool's injector. }
    W := GTLWorker;
    if (W <> nil) and (W.Pool <> Self) then
      W := nil;
    McRegisterTask(Self, T);
    McSubmitReady(Self, W, T);
    Exit(T);
  end;

  W := NeedSingleWorker(Self);
  T.OwnerIndex := W.Tasks.Count;
  W.Tasks.Add(T);
  W.LiveCount := W.LiveCount + 1;
  W.RunQ.Push(T);
  Result := T;
  NotifyReady(W);
end;

{ Move the tasks other threads made ready (SingleWorkerEnqueue) from the pool's
  injector onto the single worker's own run queue.  Owner only. }
procedure EndReactorPoll;
var
  Retired: TList<TFiberTask>;
begin
  pthread_mutex_lock(@GReactorRetireMtx[0]);
  Retired := GReactorRetired;
  GReactorRetired := nil;
  _AtomicXchgPtr(@GReactorPolling, Pointer(0));
  pthread_mutex_unlock(@GReactorRetireMtx[0]);
  Retired := nil;
end;

{ A poll may still hold the raw event token of a descriptor the task removed
  before finishing. Keep the task alive until that poll consumed its events. }
procedure DropTask(ATasks: TList<TFiberTask>; ATask: TFiberTask);
var
  Last: TFiberTask;
  Slot: Int;
begin
  pthread_mutex_lock(@GReactorRetireMtx[0]);
  if _AtomicCASPtr(@GReactorPolling, Pointer(1), Pointer(1)) then
  begin
    if GReactorRetired = nil then
      GReactorRetired := TList<TFiberTask>.Create();
    GReactorRetired.Add(ATask);
  end;
  pthread_mutex_unlock(@GReactorRetireMtx[0]);
  Slot := ATask.OwnerIndex;
  Last := ATasks[ATasks.Count - 1];
  ATasks[Slot] := Last;
  Last.OwnerIndex := Slot;
  ATasks.Delete(ATasks.Count - 1);
  ATask.OwnerIndex := -1;
end;

procedure PollReactorPeriodically(AW: TWorker; AReady: Int);
begin
  AW.PollTick := AW.PollTick + 1;
  if AW.PollTick < AW.NextPoll then
    Exit;
  if AReady < 61 then
    AReady := 61;
  AW.NextPoll := AW.PollTick + AReady;
  if (ReactorFdCount() > 0) and
     _AtomicCASPtr(@GReactorPolling, Pointer(0), Pointer(1)) then
  begin
    try
      ServiceReactor(0);
    finally
      EndReactorPoll();
    end;
  end;
end;

procedure WakeReactor;
var
  R: TReactor;
begin
  R := ExistingReactor();
  if R <> nil then
    R.Wake();
end;

procedure SingleDrainInjector(AW: TWorker);
var
  P: Pointer;
  T: TFiberTask;
begin
  while AW.Pool.InjectorHead <> nil do      { unlocked peek: a missed push is woken for }
  begin
    P := InjectorPopRaw(AW.Pool);
    if P = nil then
      Exit;
    T := TFiberTask(P);
    AW.RunQ.Push(T);
  end;
end;

{ Switch to ATask on the single worker until it suspends or finishes, then
  settle it: a finished fiber releases its stack and leaves the worker's
  list; a parked one stays off every
  queue unless a resume raced in during the switch. }
procedure RunTask(AW: TWorker; ATask: TFiberTask);
var
  Settled: Boolean;
begin
  ATask.State := fsRunning;
  AW.Current := ATask;
  FiberSwitch(AW.SchedFib, ATask.Fib);
  AW.Current := nil;
  if FiberIsDone(ATask.Fib) then
  begin
    AW.LiveCount := AW.LiveCount - 1;
    FiberFree(ATask.Fib);       { stack back to the pool }
    ATask.Fib := nil;
    DropTask(AW.Tasks, ATask);
  end
  else if ATask.State = fsBlocked then
  begin
    { The fiber parked on a sync primitive.  Settle the handshake: if a
      resume fired during the switch (PK_NOTIFIED), re-enqueue; else it stays
      cleanly parked (PK_PARKED) until a later FiberResume. }
    if ATask.TimedPark <> 0 then
      Settled := _AtomicCASPtr(@ATask.ParkState, Pointer(PK_PARKING),
                               Pointer(PK_PARKED_TIMED))
    else
      Settled := _AtomicCASPtr(@ATask.ParkState, Pointer(PK_PARKING),
                               Pointer(PK_PARKED));
    if Settled then
      { cleanly parked, off queue }
    else
    begin
      if ATask.TimedPark <> 0 then
      begin
        AW.Timers.Remove(ATask);
        ATask.TimedPark := 0;
      end;
      ATask.ParkState := PK_RUNNING;
      ATask.State := fsReady;
      AW.RunQ.Push(ATask);
    end;
  end;
end;

{ The single worker's housekeeping before it picks a task: fire due timers,
  take the claimed timed parks out of the heap when a FiberResume bumped the
  pool's generation (ALastGen forces it when it differs), and adopt the tasks
  other threads made ready. }
procedure SinglePrepare(AW: TWorker; var ALastGen: Int);
var
  T: TFiberTask;
  NowNs: Int64;
  Gen: Int;
begin
  NowNs := MonotonicNowNs();
  while (AW.Timers.Count > 0) and (AW.Timers.PeekMin().Deadline <= NowNs) do
  begin
    T := AW.Timers.PopMin();
    FireTimer(AW, T);
  end;
  Gen := _AtomicAddInt32(@AW.Pool.CancelGen, 0);
  if Gen <> ALastGen then
  begin
    ALastGen := Gen;
    SweepClaimedTimed(AW);
  end;
  SingleDrainInjector(AW);
end;

procedure RunSchedulerBody;
var
  W: TWorker;
  T: TFiberTask;
  LastGen: Int;
  WaitNs: Int64;
begin
  W := NeedSingleWorker(GDefaultPool);
  if W.Running then
    raise Exception.Create('RunScheduler: scheduler already running');
  if W.SchedFib = nil then
  begin
    if CurrentFiber() <> nil then
      W.SchedFib := CurrentFiber()
    else
      W.SchedFib := FiberCreateMain();
  end;
  W.Running := True;
  GTLSingleRunner := True;
  LastGen := -1;
  while W.LiveCount > 0 do
  begin
    SinglePrepare(W, LastGen);
    PollReactorPeriodically(W, W.RunQ.Count);
    T := W.RunQ.Pop();
    if T = nil then
    begin
      { Nothing ready.  Where can a wake come from?
          * a due timer (timer heap), and/or
          * an fd becoming ready (the reactor), when L3 fiber I/O parked a
            fiber on a registered fd (fsBlocked, off every queue), and/or
          * another thread making a task ready (SingleWorkerEnqueue wakes
            ParkWord and the reactor).
        Park on whichever applies; if ALL are absent yet fibers are live,
        nothing can ever wake them on a single worker — a real stall. }
      if ReactorFdCount() > 0 then
      begin
        if W.Timers.Count > 0 then
        begin
          WaitNs := W.Timers.PeekMin().Deadline - MonotonicNowNs();
          if WaitNs <= 0 then
            Continue;                { a timer is due: re-loop and fire it }
        end
        else
          WaitNs := Int64(10) * Int64(1000000);
        { Never wait past the safety cap (as the multicore loop): a cross-thread
          wake normally arrives through ParkWord or the reactor wake, and the cap
          makes a lost one self-heal.  ServiceReactor treats a non-positive
          budget as a poll, so the no-timer case must not pass -1. }
        if WaitNs > Int64(10) * Int64(1000000) then
          WaitNs := Int64(10) * Int64(1000000);
        if (W.ParkWord = 0) and
           _AtomicCASPtr(@GReactorPolling, Pointer(0), Pointer(1)) then
        begin
          { The ONE reactor poller of the process (workers of other pools poll
            too, and the reactor's event buffer admits a single Wait at a time).
            Block bounded by the nearest timer deadline so our own sleepers
            still fire on time; a cross-thread resume posts the reactor's wake. }
          try
            ServiceReactor(WaitNs);
          finally
            EndReactorPoll();
          end;
        end
        else if W.ParkWord = 0 then
        begin
          { Another thread is the poller; it resumes our fibres through
            SingleWorkerEnqueue, which wakes ParkWord.  A finite cap makes any
            lost wake self-heal. }
          FutexWait(@W.ParkWord, 0, WaitNs);
        end;
        W.ParkWord := 0;
        Continue;
      end;
      if W.Timers.Count = 0 then
      begin
        { No ready fiber, no timer, no reactor fd, yet fibers are live: nothing
          can wake them on a single worker.  Guard it loudly. }
        W.Running := False;
        GTLSingleRunner := False;
        raise Exception.Create('RunScheduler: stalled - live fibers but ' +
          'nothing ready, no timers and no I/O');
      end;
      { Never busy-wait: sleep until the nearest deadline, or until another
        thread makes a task ready (SingleWorkerEnqueue wakes ParkWord). }
      WaitNs := W.Timers.PeekMin().Deadline - MonotonicNowNs();
      if WaitNs > Int64(10) * Int64(1000000) then
        WaitNs := Int64(10) * Int64(1000000);
      if (WaitNs > 0) and (W.ParkWord = 0) then
        FutexWait(@W.ParkWord, 0, WaitNs);
      W.ParkWord := 0;
      Continue;
    end;
    RunTask(W, T);
  end;
  W.Running := False;
  GTLSingleRunner := False;
end;

{ The single-worker scheduler on the calling thread, marked as a shared-pool
  worker while it runs (card B4); the previous mark is restored on exit. }
{ Release build check made by a single-worker run (card B4).  No pool is active
  (GLeakUsers = 0), so the leak tracker is not suspended by a pool and its state
  is the build's: a release build has it off.  True when the check was made. }
function LeakCaptureBuildMode: Boolean;
begin
  pthread_mutex_lock(@GLeakMtx[0]);
  Result := False;
  if GLeakUsers = 0 then
  begin
    Result := True;
    if not _LeakTrackerIsEnabled() then
      GSharedWorkerRaises := False;
  end;
  pthread_mutex_unlock(@GLeakMtx[0]);
end;

{ Mark the calling thread a shared-pool worker for a single-worker run (card
  B4), with the release-build leak check; LeaveSharedRun undoes it.  Shared by
  RunScheduler and FiberRunReady so both fail a blocking OS wait the same way. }
procedure EnterSharedRun(var APrev, ACaptured: Boolean);
begin
  APrev := FiberSharedWorker();
  SetFiberSharedWorker(True);
  ACaptured := LeakCaptureBuildMode();
end;

procedure LeaveSharedRun(APrev, ACaptured: Boolean);
begin
  SetFiberSharedWorker(APrev);
  if ACaptured then
    GSharedWorkerRaises := True;
end;

procedure RunScheduler;
var
  Prev, Captured: Boolean;
begin
  EnterSharedRun(Prev, Captured);
  try
    RunSchedulerBody();
  finally
    LeaveSharedRun(Prev, Captured);
  end;
end;

{ The default pool's single worker driven from a host event loop (see
  FiberRunReady in the interface).  Marks the thread a shared-pool worker for
  the run, as RunScheduler does, and restores the mark on exit. }
function FiberRunReady: Int;
var
  W: TWorker;
  T: TFiberTask;
  N, I, LastGen: Int;
  WasRunner, Prev, Captured: Boolean;
begin
  Result := 0;
  { Inside any fibre (of any pool) or a scheduler run: nothing to do. }
  if FiberWorker() <> nil then
    Exit;
  if GDefaultPool.Multicore then
    raise Exception.Create('FiberRunReady: a multicore scheduler is running');
  W := NeedSingleWorker(GDefaultPool);
  if W.Running then
    Exit;
  if W.SchedFib = nil then
  begin
    if CurrentFiber() <> nil then
      W.SchedFib := CurrentFiber()
    else
      W.SchedFib := FiberCreateMain();
  end;
  W.Running := True;
  WasRunner := GTLSingleRunner;
  GTLSingleRunner := True;
  EnterSharedRun(Prev, Captured);
  try
    LastGen := -1;
    SinglePrepare(W, LastGen);
    { Also with no fd registered: a wake left pending must be taken, or a
      helper thread in WaitPending would be told of it for ever. }
    { The reactor admits a single Wait at a time process-wide; if another
      pool's worker is polling, it hands ready fibres over through the
      injector, so skip the poll. }
    if (ExistingReactor() <> nil) and
       _AtomicCASPtr(@GReactorPolling, Pointer(0), Pointer(1)) then
    begin
      try
        ServiceReactor(0);
      finally
        EndReactorPoll();
      end;
    end;
    { Only those ready now: a fiber that yields or is spawned meanwhile
      waits for the next call, so the host loop gets its turn. }
    N := W.RunQ.Count;
    for I := 0 to N - 1 do
    begin
      T := W.RunQ.Pop();
      if T = nil then
        Break;
      RunTask(W, T);
      Result := Result + 1;
      if (T.State = fsFailed) and (GFailedHook <> nil) then
        GFailedHook(T);
    end;
  finally
    LeaveSharedRun(Prev, Captured);
    W.Running := False;
    GTLSingleRunner := WasRunner;
  end;
end;

function FiberReadyCount: Int;
var
  W: TWorker;
begin
  W := GDefaultPool.SingleWorker;
  if W = nil then
    Exit(0);
  { A read only: the injector is drained by the loop's thread in
    FiberRunReady, so count a non-empty one as ready work. }
  Result := W.RunQ.Count;
  if GDefaultPool.InjectorHead <> nil then
    Result := Result + 1;
end;

function FiberNextDeadline: Int64;
var
  W: TWorker;
begin
  W := GDefaultPool.SingleWorker;
  if (W = nil) or (W.Timers.Count = 0) then
    Exit(-1);
  Result := W.Timers.PeekMin().Deadline;
end;

procedure SetFiberReadyHook(AHook: TFiberReadyHook);
begin
  GReadyHook := AHook;
end;

procedure SetFiberFailedHook(AHook: TFiberFailedHook);
begin
  GFailedHook := AHook;
end;

procedure FiberYield;
var
  W: TWorker;
  T: TFiberTask;
  P: TSchedPool;
begin
  W := FiberWorker();
  if W = nil then
    Exit;
  T := W.Current;
  if T = nil then
    Exit;                     { off-scheduler: no-op }
  T.State := fsReady;
  P := W.Pool;
  if P.Multicore then
    { CRITICAL: do NOT enqueue the task here.  In multicore mode a thief could
      steal it and start resuming its context on ANOTHER worker before this
      FiberSwitch has finished saving the context off this stack — two threads
      on one fiber stack.  Instead switch to the scheduler and let the OWNING
      worker re-enqueue it (McWorkerLoop, after the switch returns) once the
      context is safely saved. }
    FiberSwitch(T.Fib, W.SchedFib)
  else
  begin
    { Single worker: no thief, so the original in-line enqueue is safe. }
    W.RunQ.Push(T);
    FiberSwitch(T.Fib, W.SchedFib);
  end;
end;

function CurrentFiberTask: TFiberTask;
var
  W: TWorker;
begin
  W := FiberWorker();
  if W = nil then
    Exit(nil);
  Result := W.Current;
end;

{ Enqueue a runnable task onto its OWN pool's run queue and wake a worker of
  that pool (multicore) or the pool's single worker's FIFO.  Used by
  FiberResume and, in multicore, from any thread: a resume from a fibre of one
  pool wakes a task parked in another on the other pool's workers. }
{ Make ATask runnable on the pool's SINGLE worker (the thread running
  RunScheduler).  That worker's run queue is owner-only, so the owner pushes
  straight to it; any other thread (a worker of another pool resuming a fibre
  parked on a socket, a plain thread) hands the task over through the pool's
  mutex-protected injector, which the single worker's loop drains, and wakes the
  worker wherever it is blocked: its futex park, or the reactor poll (which has
  no timeout when no timer is pending, so without this wake the worker would
  sleep on a ready task for good). }
procedure SingleWorkerEnqueue(P: TSchedPool; ATask: TFiberTask);
begin
  if GTLSingleRunner then
  begin
    P.SingleWorker.RunQ.Push(ATask);
    Exit;
  end;
  InjectorPush(P, ATask);
  WakeWorker(P.SingleWorker);
  WakeReactor();
  NotifyReady(P.SingleWorker);
end;

procedure ScheduleRunnable(ATask: TFiberTask);
var
  P: TSchedPool;
  BW: TWorker;
begin
  ATask.State := fsReady;
  P := ATask.Pool;
  if P.Multicore then
  begin
    { A bound fibre resumes only on its worker: its pinned queue, not the
      injector, so no other worker can take it.  BoundWorker is read ONCE: the
      fibre's own thread clears it in FiberUnbind, so a second read could see
      nil after the first saw the worker. }
    BW := ATask.BoundWorker;
    if BW <> nil then
    begin
      PinnedPush(BW, ATask);
      WakeWorker(BW);
      WakeReactor();
      Exit;
    end;
    { From any thread: the injector is the only run queue safe to push to from
      a non-owning thread.  Wake ONE worker to drain it; the finite park cap in
      the loop makes any missed wake self-heal within a cap, so a single wake
      is enough for both liveness and low overhead. }
    InjectorPush(P, ATask);
    WakeWorker(P.Workers[0]);
    { A worker may be blocked in the reactor poll rather than the futex; wake it
      too so it returns and drains the injector.  Harmless when no reactor
      exists or no worker is polling (a one-shot eventfd post). }
    WakeReactor();
  end
  else if P.SingleWorker <> nil then
    SingleWorkerEnqueue(P, ATask);
end;

{ True while a cancellation has been requested and not yet delivered, and the
  fibre is not inside NonCancellable. }
function CancelPending(ATask: TFiberTask): Boolean;
begin
  Result := ATask.Cancelled and (not ATask.CancelDelivered) and
            (ATask.NoCancelDepth = 0);
end;

{ The wait-side check: raise EFiberCancelled ONCE.  Later waits (during
  unwinding) return normally; Cancelled stays True for polling. }
procedure ObserveCancel(ATask: TFiberTask);
begin
  if CancelPending(ATask) then
  begin
    ATask.CancelDelivered := True;
    raise EFiberCancelled.Create('fiber cancelled');
  end;
end;

procedure NonCancellable(AProc: TNonCancellableProc);
var
  T: TFiberTask;
begin
  T := CurrentFiberTask();
  if T = nil then
  begin
    AProc();                 { not on a scheduler: no fibre wait to shield }
    Exit;
  end;
  T.NoCancelDepth := T.NoCancelDepth + 1;
  try
    AProc();
  finally
    T.NoCancelDepth := T.NoCancelDepth - 1;
  end;
end;

procedure ParkCurrent(AShielded: Boolean);
var
  W: TWorker;
  T: TFiberTask;
begin
  W := FiberWorker();
  if W = nil then
    Exit;                     { off-scheduler: caller handles the blocking path }
  T := W.Current;
  if T = nil then
    Exit;

  { Commit to parking.  If a waker already published NOTIFIED (raced in between
    the caller registering on its wait list and here), do NOT park — reset and
    carry on. }
  if not _AtomicCASPtr(@T.ParkState, Pointer(PK_RUNNING), Pointer(PK_PARKING)) then
  begin
    T.ParkState := PK_RUNNING;
    if not AShielded then
      ObserveCancel(T);
    Exit;
  end;

  { Re-check the cancel AFTER publishing PK_PARKING (card B5c).  The caller
    tested CancelPending before the commit; a FiberCancel in between saw
    State <> fsBlocked and relied on this re-check or on the PK_PARKING it
    finds (it resumes whenever ParkState <> PK_RUNNING).  Withdraw the park
    and raise rather than sleep on a wake nobody will send. }
  if CancelPending(T) then
  begin
    T.ParkState := PK_RUNNING;
    if not AShielded then
      ObserveCancel(T);
    Exit;
  end;

  T.State := fsBlocked;
  T.Fib^.ParkAs := FST_BLOCKED;
  FiberSwitch(T.Fib, W.SchedFib);
  { Resumed on some worker: reset for the next park. }
  T.ParkState := PK_RUNNING;
  if not AShielded then
    ObserveCancel(T);
end;

procedure FiberParkCurrent;
begin
  ParkCurrent(False);
end;

procedure FiberParkShielded;
begin
  ParkCurrent(True);
end;

function FiberParkCurrentTimed(AMillis: Int64): Boolean;
var
  W: TWorker;
  T: TFiberTask;
begin
  W := FiberWorker();
  if W = nil then
    Exit(True);               { off-scheduler: caller handles the blocking path }
  T := W.Current;
  if T = nil then
    Exit(True);
  if AMillis <= 0 then
    Exit(False);

  { Commit to parking exactly as FiberParkCurrent does; a notification that
    raced in ends the wait without parking (and without touching the heap). }
  if not _AtomicCASPtr(@T.ParkState, Pointer(PK_RUNNING), Pointer(PK_PARKING)) then
  begin
    T.ParkState := PK_RUNNING;
    ObserveCancel(T);
    Exit(True);
  end;

  { Re-check the cancel after publishing PK_PARKING; see FiberParkCurrent. }
  if CancelPending(T) then
  begin
    T.ParkState := PK_RUNNING;
    ObserveCancel(T);
    Exit(True);
  end;

  { Join this worker's timer heap (the heap FiberSleep uses; this worker is its
    owner) and park.  The owner settles PK_PARKING to PK_PARKED_TIMED after the
    switch, so a waker cannot enqueue the task before its context is saved. }
  T.TimedOut := False;
  T.Deadline := MonotonicNowNs() + AMillis * Int64(1000000);
  T.TimedPark := 1;
  T.State := fsBlocked;
  W.Timers.Push(T);
  T.Fib^.ParkAs := FST_BLOCKED;
  FiberSwitch(T.Fib, W.SchedFib);
  T.ParkState := PK_RUNNING;
  Result := not T.TimedOut;
  ObserveCancel(T);
end;

{ Called by the OWNING worker's loop immediately after a fiber's FiberSwitch
  returned with the fiber left fsBlocked.  The context is now saved off the
  fiber stack, so it is finally safe to make the task stealable.  Publish
  PK_PARKED; if a waker beat us to PK_NOTIFIED, enqueue the task right here.
  Returns True if the task was (re)made runnable and should NOT stay parked. }
function McSettlePark(AW: TWorker; ATask: TFiberTask): Boolean;
begin
  if ATask.TimedPark <> 0 then
  begin
    if _AtomicCASPtr(@ATask.ParkState, Pointer(PK_PARKING),
         Pointer(PK_PARKED_TIMED)) then
      Exit(False);            { cleanly parked, in the heap, still off-queue }
    AW.Timers.Remove(ATask);  { woken during the switch: leave the heap }
    ATask.TimedPark := 0;
  end
  else if _AtomicCASPtr(@ATask.ParkState, Pointer(PK_PARKING),
            Pointer(PK_PARKED)) then
    Exit(False);              { cleanly parked, still off-queue }
  { A waker published PK_NOTIFIED while we were switching: take ownership of the
    wake and enqueue on THIS worker's deque (context is saved; we are owner). }
  ATask.ParkState := PK_RUNNING;
  ATask.State := fsReady;
  McPushOwn(AW, ATask);
  Result := True;
end;

procedure FiberResume(ATask: TFiberTask);
var
  P: TSchedPool;
begin
  if ATask = nil then
    Exit;
  while True do
  begin
    { TIMED park: claim it (the deadline races this CAS; one wins).  The task is
      also in its owner's timer heap, which only the owner may touch, so do not
      enqueue: publish the claim through the pool's generation and wake the
      workers; the owner's sweep enqueues it. }
    if _AtomicCASPtr(@ATask.ParkState, Pointer(PK_PARKED_TIMED),
         Pointer(PK_RUNNING)) then
    begin
      P := ATask.Pool;
      _AtomicAddInt32(@P.CancelGen, 1);
      if P.Multicore then
        WakeAllWorkers(P);
      WakeReactor();
      Exit;
    end;
    { PARKED -> RUNNING + enqueue: the fiber is stably parked off every queue;
      we own the wake and schedule it. }
    if _AtomicCASPtr(@ATask.ParkState, Pointer(PK_PARKED), Pointer(PK_RUNNING)) then
    begin
      ScheduleRunnable(ATask);
      Exit;
    end;
    { PARKING -> NOTIFIED: the fiber is mid-switch; its owning worker will see
      NOTIFIED in McSettlePark and enqueue it.  We are done. }
    if _AtomicCASPtr(@ATask.ParkState, Pointer(PK_PARKING), Pointer(PK_NOTIFIED)) then
      Exit;
    { RUNNING -> NOTIFIED: the fiber has not parked yet; it will see NOTIFIED in
      FiberParkCurrent and skip the park entirely. }
    if _AtomicCASPtr(@ATask.ParkState, Pointer(PK_RUNNING), Pointer(PK_NOTIFIED)) then
      Exit;
    { Already NOTIFIED (a concurrent resume won): idempotent, nothing to do. }
    if _AtomicAddInt64(@ATask.ParkState, 0) = PK_NOTIFIED then
      Exit;
    { Otherwise the state changed under us (e.g. PARKING just became PARKED);
      loop and retry. }
  end;
end;

{ --- Bind / Unbind (card B5) ------------------------------------------------- }

procedure FiberBind;
var
  W: TWorker;
  T: TFiberTask;
begin
  W := FiberWorker();
  if W = nil then
    Exit;
  T := W.Current;
  if T = nil then
    Exit;
  if T.BindCount = 0 then
  begin
    { Outermost bind: pin to this worker.  Written while the fibre runs; a
      waker reads it only after the fibre has parked (the park CAS orders it). }
    T.BoundWorker := W;
    if (T.TabEntry <> nil) and (T.TabEntry^.Id = T.TabId) then
      T.TabEntry^.BoundOsThread := FibreOsThreadId();
    FiberEntryFlag(T.TabEntry, T.TabId, FFLAG_BOUND, True);
  end;
  T.BindCount := T.BindCount + 1;
end;

function FiberUnbind: Boolean;
var
  W: TWorker;
  T: TFiberTask;
begin
  W := FiberWorker();
  if W = nil then
    Exit(True);
  T := W.Current;
  if T = nil then
    Exit(True);
  if T.BindCount <= 0 then
    Exit(False);
  T.BindCount := T.BindCount - 1;
  if T.BindCount = 0 then
  begin
    FiberEntryFlag(T.TabEntry, T.TabId, FFLAG_BOUND, False);
    if (T.TabEntry <> nil) and (T.TabEntry^.Id = T.TabId) then
      T.TabEntry^.BoundOsThread := 0;
    { Cleared by the fibre itself while it runs.  A resumer reads BoundWorker
      only after winning the park CAS, i.e. while the fibre is parked, and reads
      it once (ScheduleRunnable, McPushOwn). }
    T.BoundWorker := nil;
  end;
  Result := True;
end;

function FiberBindDepth: Int;
var
  W: TWorker;
begin
  W := FiberWorker();
  if (W = nil) or (W.Current = nil) then
    Exit(0);
  Result := W.Current.BindCount;
end;

function BoundDelayedCount: Int64;
begin
  Result := _AtomicAddInt64(@GBoundDelayed, 0);
end;

{ Idle-park via the reactor.  Convert the ns budget to an epoll timeout in ms
  (rounding up so a sub-ms budget still yields a non-zero, promptly-returning
  wait; a non-positive budget polls), block in GReactor.Wait, then FiberResume
  the token of every ready fd.  The token IS a TFiberTask (what L3 registered
  via CurrentFiberTask), so a readiness directly wakes the parked fiber.
  Returns the number of fibers resumed. }
function ServiceReactor(AMaxWaitNs: Int64): Int;
var
  Ready: TReadyList;
  N, I, TimeoutMs: Int;
  R: TReactor;
begin
  R := ExistingReactor();
  if R = nil then
    Exit(0);
  if AMaxWaitNs <= 0 then
    TimeoutMs := 0
  else
  begin
    TimeoutMs := Int32((AMaxWaitNs + Int64(999999)) div Int64(1000000));
    if TimeoutMs <= 0 then
      TimeoutMs := 1;
  end;
  N := R.Wait(TimeoutMs, Ready);
  for I := 0 to N - 1 do
    FiberResume(TFiberTask(Ready[I].Token));
  Result := N;
end;

procedure FiberSleep(AMillis: Int64);
var
  W: TWorker;
  T: TFiberTask;
begin
  W := FiberWorker();
  if W <> nil then
    T := W.Current
  else
    T := nil;
  if T = nil then
  begin
    OsSleepNs(AMillis * Int64(1000000));   { blocking fallback off-scheduler }
    Exit;
  end;
  { A suspension point observes cancellation (design: the fiber-aware call
    raises EFiberCancelled at the suspension point, so cleanup runs through
    normal try/finally) — both when already flagged on entry and when
    cancelled while parked. }
  ObserveCancel(T);
  if AMillis <= 0 then
  begin
    FiberYield();
    Exit;
  end;
  T.Deadline := MonotonicNowNs() + AMillis * Int64(1000000);
  T.State := fsSleeping;
  W.Timers.Push(T);
  T.Fib^.ParkAs := FST_SLEEPING;
  FiberSwitch(T.Fib, W.SchedFib);
  ObserveCancel(T);
end;

procedure FiberCancel(ATask: TFiberTask);
var
  W: TWorker;
  P: TSchedPool;
begin
  if ATask = nil then
    Exit;
  if (ATask.State = fsDone) or (ATask.State = fsFailed) or
     (ATask.State = fsCancelled) then
    Exit;
  if ATask.Cancelled then
    Exit;
  ATask.Cancelled := True;
  { Mirror into the fibre table: cancellation requested, not yet delivered
    (cleared by CancelDelivered's setter). }
  FiberEntryFlag(ATask.TabEntry, ATask.TabId, FFLAG_CANCEL_PENDING, True);

  { Inside NonCancellable the request stays pending: do not wake the fiber (it
    is parked in an uninterruptible wait); the first wait after the block
    raises it. }
  if ATask.NoCancelDepth > 0 then
    Exit;

  { A fiber parked on a sync primitive (fsBlocked) must be woken so it observes
    the cancellation at its suspension point.  FiberResume is thread-safe and
    idempotent via the park handshake.

    A fibre may be committing to park right now: it checked CancelPending
    (clear) and has published PK_PARKING but not yet fsBlocked.  The state
    word, not fsBlocked, tells whether a park has been committed; resuming
    whenever it is not PK_RUNNING reaches that fibre, which re-checks the
    cancel after its commit (FiberParkCurrent*) and so cannot sleep on a lost
    wake.  The fence orders the Cancelled store before the ParkState load (a
    Dekker pair with the park CAS).  Card B5c. }
  _AtomicAddInt64(@ATask.ParkState, 0);
  if (ATask.State = fsBlocked) or (ATask.ParkState <> PK_RUNNING) then
  begin
    FiberResume(ATask);
    if not ATask.Pool.Multicore then
      Exit;
  end;

  { Route through the task's own pool: its timer heap, its workers. }
  P := ATask.Pool;
  if P.Multicore then
  begin
    { A sleeping fiber lives in ITS OWNING worker's timer heap, which only
      that worker may mutate.  Rather than reach across threads into the heap,
      flag the task (done above, observed at the suspension point) and wake
      every worker so the owner re-derives its timer wait and, on the next
      loop pass, its due-timer sweep will not fire this one early — instead
      the cancel is observed when the fiber is next scheduled.  To make it
      prompt, publish a global cancel-generation bump and wake all workers;
      the owning worker's loop pulls a flagged sleeper out of its own heap.
      (Correctness does not depend on promptness: a never-resuming sleeper is
      pulled when its own deadline fires or the run winds down.) }
    McRequestCancelWake(P);
    Exit;
  end;

  W := P.SingleWorker;
  if W = nil then
    Exit;
  { Wake a parked fiber immediately: pull it out of the timer heap and
    requeue it; its FiberSleep raises EFiberCancelled on resume. }
  if ATask.State = fsSleeping then
  begin
    W.Timers.Remove(ATask);
    ATask.State := fsReady;
    W.RunQ.Push(ATask);
    NotifyReady(W);
  end;
end;

procedure FiberCancelAgain(ATask: TFiberTask);
var
  W: TWorker;
  P: TSchedPool;
begin
  if ATask = nil then
    Exit;
  if (ATask.State = fsDone) or (ATask.State = fsFailed) or
     (ATask.State = fsCancelled) then
    Exit;
  if not ATask.Cancelled then
    Exit;                     { never cancelled: FiberCancel is the first delivery }
  if ATask.NoCancelDepth > 0 then
    Exit;                     { stays pending; delivered at the first wait after the block }
  if not ATask.CancelDelivered then
    Exit;                     { not delivered yet: the pending one is still to come }

  { Publish the re-arm before any wake, as FiberCancel publishes Cancelled. }
  ATask.CancelDelivered := False;

  { Same wake routes as FiberCancel (a fibre committing to park included): a
    fibre parked on a sync primitive is resumed; a sleeper is pulled from its
    owning worker's timer heap. }
  _AtomicAddInt64(@ATask.ParkState, 0);
  if (ATask.State = fsBlocked) or (ATask.ParkState <> PK_RUNNING) then
  begin
    FiberResume(ATask);
    if not ATask.Pool.Multicore then
      Exit;
  end;

  P := ATask.Pool;
  if P.Multicore then
  begin
    McRequestCancelWake(P);
    Exit;
  end;

  W := P.SingleWorker;
  if W = nil then
    Exit;
  if ATask.State = fsSleeping then
  begin
    W.Timers.Remove(ATask);
    ATask.State := fsReady;
    W.RunQ.Push(ATask);
    NotifyReady(W);
  end;
end;

function TSchedPool.LiveCount: Int;
begin
  if Self.Multicore then
    Exit(_AtomicAddInt32(@Self.GlobalLive, 0));
  if Self.SingleWorker = nil then
    Exit(0);
  Result := Self.SingleWorker.LiveCount;
end;

function SchedulerLiveCount: Int;
begin
  Result := GDefaultPool.LiveCount();
end;

procedure ResetScheduler;
var
  W: TWorker;
begin
  W := GDefaultPool.SingleWorker;
  if W = nil then
    Exit;
  if W.Running then
    raise Exception.Create('ResetScheduler: scheduler is running');
  if W.LiveCount > 0 then
    raise Exception.Create('ResetScheduler: fibers still live');
  W := nil;
  GDefaultPool.SingleWorker := nil;   { ARC cascades: task list, queue chain, heap entries }
end;

{ ===========================================================================
  L1 MULTICORE — N worker OS threads, work-stealing deques, global injector
  =========================================================================== }

{ --- futex park / wake ----------------------------------------------------- }

procedure FutexWait(AAddr: Pointer; AExpected: Int; ATimeoutNs: Int64);
var
  Ts: TTimeSpec;
begin
  { A finite timeout is ALWAYS used: a park with a NULL timeout blocks
    forever, so a single lost wake would hang the worker.  A non-positive
    request is coerced to a short bound (the caller already handles the
    "due now" case; this is a belt-and-braces floor). }
  if ATimeoutNs <= 0 then
    ATimeoutNs := Int64(1000000);   { 1 ms floor }
  Ts.Sec := ATimeoutNs div Int64(1000000000);
  Ts.NSec := ATimeoutNs mod Int64(1000000000);
  _ParkWait(AAddr, AExpected, @Ts);
end;

procedure FutexWake(AAddr: Pointer; ACount: Int);
begin
  _ParkWake(AAddr, ACount);
end;

{ Wake one specific worker: publish a pending-wake on its park word and futex
  -wake it.  Idempotent — a worker already awake just sees ParkWord = 1 and
  clears it before its next park. }
procedure WakeWorker(AW: TWorker);
begin
  if AW = nil then Exit;
  _AtomicAddInt32(@AW.ParkWord, 0);    { fence }
  AW.ParkWord := 1;
  FutexWake(@AW.ParkWord, 1);
end;

procedure WakeAllWorkers(AP: TSchedPool);
var
  I: Int;
begin
  for I := 0 to AP.NumWorkers - 1 do
    WakeWorker(AP.Workers[I]);
end;

{ --- global injector (Treiber stack) --------------------------------------- }

{ The global injector is a mutex-protected FIFO, not a lock-free Treiber stack:
  it is off the hot path (only off-worker spawns and cross-thread resumes push
  here), and a lock-free stack is ABA-prone when the SAME task is recycled
  through it (resume -> run -> re-park -> resume), which manifested as lost
  tasks and hot-spin livelocks.  A short critical section is correct and cheap
  here. }
procedure InjectorPush(AP: TSchedPool; ATask: TFiberTask);
begin
  pthread_mutex_lock(@AP.InjectorMtx[0]);
  ATask.NextReady := nil;
  if AP.InjectorTail = nil then
    AP.InjectorHead := Pointer(ATask)
  else
    TFiberTask(AP.InjectorTail).NextReady := ATask;
  AP.InjectorTail := Pointer(ATask);
  pthread_mutex_unlock(@AP.InjectorMtx[0]);
end;

{ --- task registration + ready submission ---------------------------------- }

{ Record a freshly spawned task so its handle stays alive and count it in the
  pool's live total.  Thread-safe (multiple workers spawn concurrently).  The
  live count is bumped under the task mutex so that the own-threads drain
  (McWorkerLoop) can clear the registry only when no task is registering. }
procedure McRegisterTask(AP: TSchedPool; ATask: TFiberTask);
begin
  pthread_mutex_lock(@AP.TaskMtx[0]);
  ATask.OwnerIndex := AP.AllTasks.Count;
  AP.AllTasks.Add(ATask);
  _AtomicAddInt32(@AP.GlobalLive, 1);
  pthread_mutex_unlock(@AP.TaskMtx[0]);
end;

{ Hand a ready task to a run queue: the spawning worker's own deque (hot in
  its cache) when on a worker of the pool, else the pool's injector plus a
  wake. }
procedure McSubmitReady(AP: TSchedPool; AW: TWorker; ATask: TFiberTask);
begin
  ATask.State := fsReady;
  if AW <> nil then
    AW.Deque.PushBottom(Pointer(ATask))
  else
  begin
    InjectorPush(AP, ATask);
    WakeWorker(AP.Workers[0]);
  end;
end;

{ Cross-thread cancel: the flag is already set on the task; bump the owning
  pool's cancel generation and wake every worker of that pool so the owning
  worker rescans its own timer heap and pulls the flagged sleeper (see
  McSweepCancelled). }
procedure McRequestCancelWake(AP: TSchedPool);
begin
  _AtomicAddInt32(@AP.CancelGen, 1);
  WakeAllWorkers(AP);
end;

{ --- per-worker scheduling loop -------------------------------------------- }

{ --- pinned queue (card B5) -------------------------------------------------- }

{ Queue a ready BOUND task on its worker's pinned queue.  Any thread may push.
  When the worker is running another fibre right now, the bound fibre has to
  wait for it: that is counted. }
procedure PinnedPush(AW: TWorker; ATask: TFiberTask);
begin
  if AW.Current <> nil then
    _AtomicAddInt64(@GBoundDelayed, 1);
  pthread_mutex_lock(@AW.PinnedMtx[0]);
  ATask.NextReady := nil;
  if AW.PinnedTail = nil then
    AW.PinnedHead := Pointer(ATask)
  else
    TFiberTask(AW.PinnedTail).NextReady := ATask;
  AW.PinnedTail := Pointer(ATask);
  pthread_mutex_unlock(@AW.PinnedMtx[0]);
end;

{ Pop the oldest task of AW's pinned queue as a RAW pointer (see
  InjectorPopRaw), or nil.  Owner-only. }
function PinnedPop(AW: TWorker): Pointer;
var
  T: TFiberTask;
begin
  if AW.PinnedHead = nil then
    Exit(nil);                 { unlocked peek: a missed push is woken for }
  pthread_mutex_lock(@AW.PinnedMtx[0]);
  T := TFiberTask(AW.PinnedHead);
  if T <> nil then
  begin
    AW.PinnedHead := Pointer(T.NextReady);
    if AW.PinnedHead = nil then
      AW.PinnedTail := nil;
    T.NextReady := nil;
  end;
  Result := Pointer(T);
  pthread_mutex_unlock(@AW.PinnedMtx[0]);
end;

{ Make a task ready on its OWNING worker AW (the caller is that worker's
  thread): a bound task goes to the pinned queue, any other to the stealable
  deque. }
procedure McPushOwn(AW: TWorker; ATask: TFiberTask);
var
  BW: TWorker;
begin
  BW := ATask.BoundWorker;
  if BW <> nil then
    PinnedPush(BW, ATask)
  else
    AW.Deque.PushBottom(Pointer(ATask));
end;

{ Move every timer whose deadline has passed onto the worker's own deque.
  Owner-only. }
procedure McDrainDueTimers(AW: TWorker; ANowNs: Int64);
var
  T: TFiberTask;
begin
  while (AW.Timers.Count > 0) and (AW.Timers.PeekMin().Deadline <= ANowNs) do
  begin
    T := AW.Timers.PopMin();
    FireTimer(AW, T);
  end;
end;

{ Pull any cancelled sleeper out of this worker's own timer heap and make it
  ready, so its FiberSleep resumes and raises EFiberCancelled promptly rather
  than waiting for a possibly-distant deadline.  Owner-only; O(heap) but only
  runs when the cancel generation advanced. }
procedure McSweepCancelled(AW: TWorker);
var
  I: Int;
  Victims: TList<TFiberTask>;
  T: TFiberTask;
begin
  if AW.Timers.Count = 0 then Exit;
  Victims := TList<TFiberTask>.Create();
  try
    { Snapshot the heap contents into Victims first, then Remove/requeue the
      cancelled ones (mutating the heap while iterating it is unsafe). }
    for I := 0 to AW.Timers.Count - 1 do
    begin
      T := AW.Timers.HeapItem(I);
      if CancelPending(T) and (T.TimedPark = 0) then
        Victims.Add(T);
    end;
    for I := 0 to Victims.Count - 1 do
    begin
      T := Victims[I];
      AW.Timers.Remove(T);
      T.State := fsReady;
      McPushOwn(AW, T);
    end;
  finally
    Victims.Free();
  end;
end;

{ Injector pop returning a RAW pointer (no retaining TFiberTask cast).  The
  deque/injector are NON-OWNING work lists; the retaining cast `TFiberTask(P)`
  adds an ARC retain with no matching release (the slot stored a raw Pointer),
  which leaks one ref per pop — a real per-fiber leak.  Popping as Pointer and
  casting ONCE in the worker-loop body keeps the retain balanced by that single
  typed local's release. }
function InjectorPopRaw(AP: TSchedPool): Pointer;
var
  T: TFiberTask;
begin
  pthread_mutex_lock(@AP.InjectorMtx[0]);
  T := TFiberTask(AP.InjectorHead);
  if T <> nil then
  begin
    AP.InjectorHead := Pointer(T.NextReady);
    if AP.InjectorHead = nil then
      AP.InjectorTail := nil;
    T.NextReady := nil;
  end;
  Result := Pointer(T);
  pthread_mutex_unlock(@AP.InjectorMtx[0]);
end;

const
  { Every INJECTOR_EVERY-th pick of a worker tries the injector first (a power
    of two; see "INJECTOR FAIRNESS" in the RunSchedulerMC header). }
  INJECTOR_EVERY = 16;

{ Take the next ready task for worker AW as a RAW pointer, or nil if none is
  available right now: LIFO hand-off slot -> local deque -> steal from a random
  peer of the SAME pool -> the pool's injector.  Returns Pointer so no
  retaining cast happens on the navigational reads; the caller casts once into
  its loop local. }
function McTakeNextRaw(AP: TSchedPool; AW: TWorker): Pointer;
var
  P: Pointer;
  Tries, Victim: Int;
begin
  { 0. Fairness: every INJECTOR_EVERY-th pick looks at the injector first, so a
       worker whose own queues never run dry still starts freshly injected
       fibres.  The unlocked peek is only a hint; a stale nil just defers the
       check to the next tick. }
  AW.PickTick := AW.PickTick + 1;
  if ((AW.PickTick and (INJECTOR_EVERY - 1)) = 0) and (AP.InjectorHead <> nil) then
  begin
    P := InjectorPopRaw(AP);
    if P <> nil then
      Exit(P);
  end;
  { A yielded fibre returns to the bottom of its owner's deque. Give an
    older runnable fibre a turn even when every worker is busy yielding and
    none can steal. Offset this pick from the injector fairness check. }
  if (AW.PickTick and (INJECTOR_EVERY - 1)) = 1 then
  begin
    P := AW.Deque.Steal();
    if P <> nil then
      Exit(P);
  end;
  { 1. LIFO hand-off slot (the just-woken fiber, kept hot on the waker). }
  if AW.Handoff <> nil then
  begin
    P := Pointer(AW.Handoff);
    AW.Handoff := nil;
    Exit(P);
  end;
  { 2. Bound fibres pinned to this worker and the local deque, alternating
       which is tried first so neither starves the other. }
  if (AW.PickTick and 1) = 0 then
  begin
    P := PinnedPop(AW);
    if P <> nil then
      Exit(P);
  end;
  P := AW.Deque.PopBottom();
  if P <> nil then
    Exit(P);
  P := PinnedPop(AW);
  if P <> nil then
    Exit(P);
  { 3. Steal from a random peer (a few attempts). }
  if AP.NumWorkers > 1 then
  begin
    Tries := 0;
    while Tries < AP.NumWorkers * 2 do
    begin
      { Round-robin victim starting from the next worker. }
      Victim := (AW.Id + 1 + Tries) mod AP.NumWorkers;
      if (Victim <> AW.Id) and (AP.Workers[Victim].Deque <> nil) then
      begin
        P := AP.Workers[Victim].Deque.Steal();
        if P <> nil then
          Exit(P);
      end;
      Tries := Tries + 1;
    end;
  end;
  { 4. The pool's injector. }
  Result := InjectorPopRaw(AP);
end;

{ The scheduler loop each worker OS thread runs. }
procedure McWorkerBatch(AW: TWorker);
var
  T: TFiberTask;
  NowNs, WaitNs: Int64;
  LastCancelGen, Gen: Int;
  P: TSchedPool;
begin
  P := AW.Pool;
  GTLWorker := AW;
  { Create the scheduler's own L0 context once per THREAD, not once per batch:
    a persistent peer re-enters this loop for every batch and must keep the same
    SchedFib (recreating it each batch would leak main-fiber contexts). }
  if AW.SchedFib = nil then
  begin
    AW.SchedFib := FiberCreateMain();
    { The thread table shows this thread as a shared-pool worker. }
    FibreThreadMarkPoolWorker();
  end;
  LastCancelGen := 0;
  while _AtomicAddInt32(@P.StopFlag, 0) = 0 do
  begin
    NowNs := MonotonicNowNs();
    McDrainDueTimers(AW, NowNs);

    { Rescan for cancelled sleepers only when a cancel happened. }
    Gen := _AtomicAddInt32(@P.CancelGen, 0);
    if Gen <> LastCancelGen then
    begin
      LastCancelGen := Gen;
      McSweepCancelled(AW);
      SweepClaimedTimed(AW);
    end;

    { Cast the raw work-list pointer into the loop's single typed local; its
      release on the next iteration balances this one retain (see McTakeNextRaw). }
    PollReactorPeriodically(AW, AW.Deque.ApproxCount());
    T := TFiberTask(McTakeNextRaw(P, AW));
    if T = nil then
    begin
      { Nothing ready.  Bound the park by the nearest local timer deadline so
        our own sleepers fire on time, and ALWAYS by a finite safety cap so a
        (theoretically) lost wake self-heals within one cap rather than
        hanging.  A zero/negative wait means there is due work now — do not
        park, just re-loop. }
      if _AtomicAddInt32(@P.StopFlag, 0) <> 0 then
        Break;
      if AW.Timers.Count > 0 then
        WaitNs := AW.Timers.PeekMin().Deadline - MonotonicNowNs()
      else
        WaitNs := Int64(10) * Int64(1000000);    { 10 ms safety cap }
      if WaitNs > Int64(10) * Int64(1000000) then
        WaitNs := Int64(10) * Int64(1000000);    { cap all parks at 10 ms }
      if WaitNs <= 0 then
      begin
        AW.ParkWord := 0;
        Continue;                { due timer now: re-loop without parking }
      end;
      { If fds are registered, exactly ONE worker (of any pool) becomes the
        reactor poller and blocks in GReactor.Wait (bounded by the same WaitNs),
        resuming the fibers whose fds are ready; every other worker keeps the
        futex park.  The poller flag is released before re-looping.  A pending
        local wake (ParkWord<>0) skips the reactor so this worker re-checks its
        queues promptly. }
      if (ReactorFdCount() > 0) and (AW.ParkWord = 0) and
         _AtomicCASPtr(@GReactorPolling, Pointer(0), Pointer(1)) then
      begin
        try
          ServiceReactor(WaitNs);
        finally
          EndReactorPoll();
        end;
        AW.ParkWord := 0;
        Continue;
      end;
      { Consume any pending wake without sleeping; else futex-wait on 0. }
      if AW.ParkWord <> 0 then
        AW.ParkWord := 0
      else
        FutexWait(@AW.ParkWord, 0, WaitNs);
      AW.ParkWord := 0;
      Continue;
    end;

    T.State := fsRunning;
    AW.Current := T;
    FiberSwitch(AW.SchedFib, T.Fib);
    AW.Current := nil;
    if FiberIsDone(T.Fib) then
    begin
      FiberFree(T.Fib);
      T.Fib := nil;
      pthread_mutex_lock(@P.TaskMtx[0]);
      DropTask(P.AllTasks, T);
      pthread_mutex_unlock(@P.TaskMtx[0]);
      if (_AtomicSubInt32(@P.GlobalLive, 1) = 1) and not P.OwnThreads then
      begin
        P.StopFlag := 1;
        _AtomicAddInt32(@P.StopFlag, 0);   { fence the publish }
        WakeAllWorkers(P);
      end;
    end
    else if T.State = fsReady then
      { The fiber yielded (FiberYield).  The context is now safely saved off
        the fiber's stack, so it is safe to make it stealable: re-enqueue it on
        THIS worker's deque.  (fsSleeping is handled by the timer heap; the
        fiber parked itself there before switching.) }
      McPushOwn(AW, T)
    else if T.State = fsBlocked then
      { The fiber parked on a sync primitive (FiberParkCurrent).  Settle the
        park handshake now that the context is saved: either it stays off-queue
        (cleanly parked) or, if a waker fired during the switch, it is
        re-enqueued here. }
      McSettlePark(AW, T);
  end;
end;

{ One batch on this OS thread, as a shared-pool worker (card B4): the thread is
  marked for the batch and the previous mark is restored on exit, so a nested
  run keeps the outer mark.  Peers run one batch per McPeerLoop pass; an
  own-threads pool's worker stays marked until Shutdown. }
procedure McWorkerLoop(AW: TWorker);
var
  Prev: Boolean;
begin
  Prev := FiberSharedWorker();
  SetFiberSharedWorker(True);
  try
    McWorkerBatch(AW);
  finally
    SetFiberSharedWorker(Prev);
  end;
end;

{ The OUTER loop a PERSISTENT peer thread runs.  It drives one batch
  (McWorkerLoop returns when StopFlag = 1, i.e. the batch drained), then PARKS
  until either the next batch is submitted (Run clears StopFlag and wakes all
  workers) or the pool is shut down (ShutdownFlag = 1).

  Wake-race safety: Run clears StopFlag to 0 and only THEN wakes every worker,
  so a peer that observes StopFlag = 0 after a wake re-enters McWorkerLoop for
  the new batch.  The park is capped at a finite bound (like the in-loop park)
  so a theoretically-lost wake self-heals within one cap rather than hanging.
  ShutdownFlag is checked before and after the park. }
procedure McPeerLoop(AW: TWorker);
var
  P: TSchedPool;
begin
  P := AW.Pool;
  { First batch: SchedFib is created inside McWorkerLoop's prologue. }
  while _AtomicAddInt32(@P.ShutdownFlag, 0) = 0 do
  begin
    { Drive one batch.  Returns when StopFlag = 1 (batch drained) — or
      immediately if StopFlag is already 1 (we are parked between batches). }
    if _AtomicAddInt32(@P.StopFlag, 0) = 0 then
      McWorkerLoop(AW);

    if _AtomicAddInt32(@P.ShutdownFlag, 0) <> 0 then
      Break;

    { Batch drained, pool still alive: PARK until the next batch or shutdown.
      Consume any pending wake without sleeping; else futex-wait on 0 with the
      finite safety cap so a lost wake self-heals. }
    if AW.ParkWord <> 0 then
      AW.ParkWord := 0
    else
      FutexWait(@AW.ParkWord, 0, Int64(10) * Int64(1000000));   { 10 ms cap }
    AW.ParkWord := 0;
    { Loop: re-check ShutdownFlag, then StopFlag.  A next-batch wake has cleared
      StopFlag, so McWorkerLoop runs; a shutdown wake sets ShutdownFlag, so we
      exit. }
  end;
end;

{ pthread entry trampoline: %rdi = the TWorker, cast from Pointer.  Peer threads
  run the PERSISTENT outer loop so they survive across batches. }
procedure McThreadEntry(Arg: Pointer);
begin
  McPeerLoop(TWorker(Arg));
end;

function SchedulerIsMulticore: Boolean;
begin
  Result := GDefaultPool.Multicore;
end;

{ Migrate any fibers already spawned on the pool's single worker into the
  multicore injector, returning the number moved.  This is the "spawn on the
  main thread, then run" carry-over; it runs at the start of every batch so a
  SECOND FiberPoolRun on the same pool picks up its freshly-spawned fibers. }
function McMigratePending(AP: TSchedPool): Int;
var
  MigI, Moved: Int;
  SW: TWorker;
begin
  Moved := 0;
  SW := AP.SingleWorker;
  if SW <> nil then
  begin
    { Iterate forward and clear once — NOT Delete(0) per item, which is O(n)
      each and makes migrating many pre-spawned tasks O(n^2). }
    for MigI := 0 to SW.Tasks.Count - 1 do
    begin
      SW.Tasks[MigI].OwnerIndex := AP.AllTasks.Count;
      AP.AllTasks.Add(SW.Tasks[MigI]);
      InjectorPush(AP, SW.Tasks[MigI]);
      Moved := Moved + 1;
    end;
    SW.Tasks.Clear();
    SW.LiveCount := 0;
    SW := nil;
    AP.SingleWorker := nil;
  end;
  Result := Moved;
end;

{ --- shared-worker mark and release decision (card B4) ---------------------- }

function FiberSharedWorker: Boolean;
begin
  Result := GFibreSharedWorker;
end;

procedure SetFiberSharedWorker(AValue: Boolean);
begin
  GFibreSharedWorker := AValue;
end;

function SharedWorkerRaises: Boolean;
begin
  Result := GSharedWorkerRaises;
end;

procedure SetSharedWorkerRaises(AValue: Boolean);
begin
  GSharedWorkerRaises := AValue;
end;

{ --- leak-tracker suspension shared by every active pool -------------------- }

procedure LeakSuspendEnter;
begin
  pthread_mutex_lock(@GLeakMtx[0]);
  if GLeakUsers = 0 then
  begin
    { Release build check (card B4), made before the suspension: a --debug build
      has the leak tracker enabled here, a release build does not. }
    if not _LeakTrackerIsEnabled() then
      GSharedWorkerRaises := False;
    GLeakPrev := _LeakTrackerSuspend();
  end;
  GLeakUsers := GLeakUsers + 1;
  pthread_mutex_unlock(@GLeakMtx[0]);
end;

procedure LeakSuspendLeave;
begin
  pthread_mutex_lock(@GLeakMtx[0]);
  GLeakUsers := GLeakUsers - 1;
  if GLeakUsers = 0 then
  begin
    _LeakTrackerResume(GLeakPrev);
    { The release decision (LeakSuspendEnter) applies only while a pool is
      active; outside one a blocking wait on a marked thread raises again. }
    GSharedWorkerRaises := True;
  end;
  pthread_mutex_unlock(@GLeakMtx[0]);
end;

{ --- pool primitives ------------------------------------------------------- }

constructor TSchedPool.Create;
begin
  Self.IsDefault := False;
  Self.Multicore := False;
  Self.Active := False;
  Self.OwnThreads := False;
  Self.ExternalThreads := False;
  Self.ExtEntered := 0;
  Self.ExtActive := 0;
  Self.NumWorkers := 0;
  Self.GlobalLive := 0;
  Self.StopFlag := 1;
  Self.ShutdownFlag := 0;
  Self.CancelGen := 0;
  Self.InjectorHead := nil;
  Self.InjectorTail := nil;
  { Valid from creation: the default pool's injector is used from other threads
    in single-worker mode (SingleWorkerEnqueue) before any pool is started.  A
    zero-filled pthread mutex only happens to work on Linux; on macOS locking it
    fails (EINVAL) and excludes nothing, so concurrent hand-overs corrupted the
    injector and lost resumed fibres. }
  pthread_mutex_init(@Self.InjectorMtx[0], nil);
  pthread_mutex_init(@Self.TaskMtx[0], nil);
end;

procedure TSchedPool.Start(ANumWorkers: Int; AOwnThreads: Boolean);
begin
  Self.StartPool(ANumWorkers, AOwnThreads, False);
end;

procedure TSchedPool.StartExternal(ANumWorkers: Int);
begin
  Self.StartPool(ANumWorkers, True, True);
end;

procedure TSchedPool.StartPool(ANumWorkers: Int; AOwnThreads: Boolean;
  AExternal: Boolean);
var
  N, I, First: Int;
  W: TWorker;
begin
  if Self.Multicore then
    raise Exception.Create('FiberPoolStart: a multicore run is already active');
  if Self.Active then
    raise Exception.Create('FiberPoolStart: pool already started');

  N := ANumWorkers;
  if N <= 0 then
    N := GetCPUCount();
  if N < 1 then
    N := 1;

  Self.AllTasks := TList<TFiberTask>.Create();
  Self.InjectorHead := nil;
  Self.InjectorTail := nil;
  Self.GlobalLive := 0;
  Self.OwnThreads := AOwnThreads;
  Self.ExternalThreads := AExternal;
  Self.ExtEntered := 0;
  Self.ExtActive := 0;
  { A default-style pool starts with StopFlag = 1 so freshly-launched peers see
    "batch drained" and PARK immediately in McPeerLoop, waiting for the first
    Run.  An own-threads pool has no batches: StopFlag stays 0 and its workers
    run until Shutdown.  ShutdownFlag = 0 keeps the threads alive. }
  if AOwnThreads then
    Self.StopFlag := 0
  else
    Self.StopFlag := 1;
  Self.ShutdownFlag := 0;
  Self.CancelGen := 0;
  Self.NumWorkers := N;
  SetLength(Self.Workers, N);
  for I := 0 to N - 1 do
  begin
    W := TWorker.Create();
    W.Id := I;
    W.Pool := Self;
    W.Deque := TWorkStealDeque.Create();
    Self.Workers[I] := W;
  end;

  { Suspend the lockless leak tracker for as long as any pool is active —
    across every batch, restored when the last pool shuts down. }
  LeakSuspendEnter();

  Self.Multicore := True;
  Self.Active := True;

  { Launch the persistent threads ONCE.  They run McPeerLoop and park until
    the first Run submits work and wakes them (default-style: workers 1..N-1,
    worker 0 is the caller; own-threads: every worker). }
  if AOwnThreads then
    First := 0
  else
    First := 1;
  SetLength(Self.Threads, N);
  if AExternal then
    Exit;                    { the caller supplies the threads (RunWorker) }
  for I := First to N - 1 do
  begin
    Self.Threads[I] := 0;
    pthread_create(@Self.Threads[I], nil, Pointer(@McThreadEntry),
      Pointer(Self.Workers[I]));
  end;
end;

procedure TSchedPool.Run;
var
  PrevTL: TWorker;
begin
  if not Self.Active then
    raise Exception.Create('FiberPoolRun: no pool started');
  if Self.OwnThreads then
    raise Exception.Create('FiberPoolRun: pool runs on its own threads');

  { Two spawn routes feed a batch:
      * spawns made BEFORE Multicore was set (the legacy RunSchedulerMC
        pattern: SpawnFiber -> single-worker mode) — migrated here, NOT yet
        counted in GlobalLive;
      * spawns made AFTER Start, while Multicore is already True — they went
        straight to the injector and ALREADY bumped GlobalLive in
        McRegisterTask.
    So ADD the migrated count to the already-published live total; never
    overwrite it (overwriting would drop the pool-path injector spawns). }
  _AtomicAddInt32(@Self.GlobalLive, McMigratePending(Self));

  if _AtomicAddInt32(@Self.GlobalLive, 0) = 0 then
    { Nothing to run this batch — return without touching the peers. }
    Exit;

  { Open the batch: clear StopFlag so McWorkerLoop runs, THEN wake every peer.
    The ordering is the wake-race guard — a peer woken here re-checks
    StopFlag = 0 in McPeerLoop and re-enters McWorkerLoop for this batch. }
  Self.StopFlag := 0;
  _AtomicAddInt32(@Self.StopFlag, 0);        { fence the publish before the wakes }
  WakeAllWorkers(Self);

  { Drive worker 0 on THIS (the calling) thread until the batch drains.  The
    last fiber to finish sets StopFlag = 1 and wakes all peers, so both worker 0
    here and the peers in McPeerLoop return / park. }
  PrevTL := GTLWorker;
  GTLWorker := Self.Workers[0];
  McWorkerLoop(Self.Workers[0]);
  GTLWorker := PrevTL;
  { StopFlag is now 1; peers have parked in McPeerLoop for the next batch. }


end;

procedure TSchedPool.RunWorker(AIndex: Int);
var
  W: TWorker;
  PrevTL: TWorker;
begin
  if (not Self.Active) or (not Self.ExternalThreads) then
    raise Exception.Create('RunWorker: not an active external-threads pool');
  if (AIndex < 0) or (AIndex >= Self.NumWorkers) then
    raise Exception.Create('RunWorker: worker index out of range');
  W := Self.Workers[AIndex];
  if _AtomicAddInt32(@Self.ExtEntered, 0) >= Self.NumWorkers then
    raise Exception.Create('RunWorker: every worker is already taken');
  _AtomicAddInt32(@Self.ExtActive, 1);
  _AtomicAddInt32(@Self.ExtEntered, 1);
  PrevTL := GTLWorker;
  try
    McPeerLoop(W);
  finally
    GTLWorker := PrevTL;
    _AtomicSubInt32(@Self.ExtActive, 1);
  end;
end;

function TSchedPool.ExternalEntered: Int;
begin
  Result := _AtomicAddInt32(@Self.ExtEntered, 0);
end;

procedure TSchedPool.Shutdown;
var
  I, First: Int;
begin
  if not Self.Active then
    raise Exception.Create('FiberPoolShutdown: no pool started');

  { Tell the peers to LEAVE their loop, then wake them out of their park. }
  Self.ShutdownFlag := 1;
  _AtomicAddInt32(@Self.ShutdownFlag, 0);      { fence }
  Self.StopFlag := 1;                          { ensure they do not re-drive a batch }
  _AtomicAddInt32(@Self.StopFlag, 0);
  WakeAllWorkers(Self);

  if Self.OwnThreads then
    First := 0
  else
    First := 1;
  if Self.ExternalThreads then
  begin
    { The loops run on the caller's threads: wait until every RunWorker has left
      its loop (they leave once ShutdownFlag is set) before the workers go. }
    while _AtomicAddInt32(@Self.ExtActive, 0) > 0 do
    begin
      WakeAllWorkers(Self);
      OsSleepNs(Int64(200000));
    end;
  end
  else
    for I := First to Self.NumWorkers - 1 do
      pthread_join(Self.Threads[I], nil);

  pthread_mutex_destroy(@Self.TaskMtx[0]);
  pthread_mutex_destroy(@Self.InjectorMtx[0]);
  { The pool object outlives its run: the default pool goes back to single-worker
    mode, where other threads hand resumed tasks over through this injector
    (SingleWorkerEnqueue).  A destroyed mutex excludes nothing (glibc: lock
    fails with EINVAL; the injector races and loses tasks), so make both valid
    again. }
  pthread_mutex_init(@Self.TaskMtx[0], nil);
  pthread_mutex_init(@Self.InjectorMtx[0], nil);

  Self.Multicore := False;
  Self.Active := False;
  Self.OwnThreads := False;
  Self.ExternalThreads := False;
  LeakSuspendLeave();

  for I := 0 to Self.NumWorkers - 1 do
  begin
    Self.Workers[I].Deque.Free();
    Self.Workers[I].Deque := nil;
  end;
  SetLength(Self.Workers, 0);
  SetLength(Self.Threads, 0);
  Self.NumWorkers := 0;
  Self.InjectorHead := nil;
  Self.InjectorTail := nil;
  Self.AllTasks := nil;   { ARC cascades the handles }
end;

function FiberPoolIsActive: Boolean;
begin
  Result := GDefaultPool.Active;
end;

procedure FiberPoolStart(ANumWorkers: Int);
begin
  GDefaultPool.Start(ANumWorkers, False);
end;

procedure FiberPoolRun;
begin
  GDefaultPool.Run();
end;

procedure FiberPoolShutdown;
begin
  GDefaultPool.Shutdown();
end;

{ The per-call multicore run: create the pool, drive one batch, tear it down.
  Preserves the exact create-run-teardown-per-call semantics existing callers
  depend on, while reusing the same worker loop as the persistent pool. }
procedure RunSchedulerMC(ANumWorkers: Int);
begin
  if GDefaultPool.Multicore then
    raise Exception.Create('RunSchedulerMC: already running');
  FiberPoolStart(ANumWorkers);
  FiberPoolRun();
  FiberPoolShutdown();
end;

initialization
  pthread_mutex_init(@GLeakMtx[0], nil);
  pthread_mutex_init(@GReactorRetireMtx[0], nil);
  GSharedWorkerRaises := True;
  GDefaultPool := TSchedPool.Create();
  GDefaultPool.IsDefault := True;

end.
