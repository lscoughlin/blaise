{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ IThread: the one handle for a fibre or an OS thread, plus the free
  functions CurrentThread and DetachCurrentThread.

  OWNER: card C1 (card C2 added the facade kind below; card B5 wired Bind
  and Unbind, in this file).  FROZEN by
  card P0-3: IThread, CurrentThread and DetachCurrentThread are the contract
  in docs/concurrency-api.adoc; no card changes a signature.

  FIVE KINDS OF HANDLE, ONE CLASS (TThreadHandle, exported only so that
  Classes.TThread can be one):
    * a scheduled fibre started through the handle (NewFiberThread): Start
      spawns the workload on a pool (the pool current at Start unless one is
      given); Terminate calls FiberCancel, which wakes a parked fibre, and the
      interrupted wait raises EFiberCancelled once in it;
    * a scheduled fibre the library did not start (CurrentThread() inside a
      fibre that came from SpawnFiber): a wrapper around its TFiberTask with
      the same Terminate.  It has no completion hook, so Finished reads the
      task's state and WaitFor re-checks it on a short timed wait;
    * a dedicated context (NewDedicatedThread): an OS thread of its own,
      started by Start.  The handle owns the thread's TOsCancelToken and
      installs it on the thread, so Terminate (RequestCancel) interrupts the
      thread's waits;
    * a facade (tkFacade): Classes.TThread itself.  It is a handle, so
      CurrentThread() inside Execute returns the TThread object as an IThread.
      It starts its own OS thread (RunFacade, run as a method so the worker
      borrows Self), which is joined, not detached, by WaitFor.  It has a cancel
      token only under CancelOnTerminate (set before start; created by
      SetCancelOnTerminate, installed by RunFacade).  Without it Terminate only
      sets the flag and interrupts no wait; with it Terminate requests
      cancellation and an unhandled EFiberCancelled ends the thread.  The
      running thread holds a counted reference to the object only under
      FreeOnTerminate; the registry holds the object without one, so the
      owner's last reference still terminates and joins a running thread;
    * a root context: the context an OS thread attaches lazily.  CurrentThread()
      creates the handle on first use, installs a TOsCancelToken on the thread
      unless one is already installed, and finishes the handle when the thread
      calls DetachCurrentThread or exits.
  NewFiberThread and NewDedicatedThread are the smallest internal
  constructors the other kinds need while the executors (C5, C6) do not
  exist.  They are not part of the frozen contract; later cards replace them.

  IDENTITY.  Handles for the same context compare equal: a registry keyed by
  the fibre's task (fibre kinds) or by the context's Id (dedicated and root
  kinds; ids are never reused) hands back the one object while the context
  lives.  After DetachCurrentThread the next CurrentThread() attaches a fresh
  root context and creates a fresh handle.  The registry holds raw pointers;
  every registered handle owns one counted reference (the context's own, see
  FREEONTERMINATE), released when the handle leaves the registry.  A wrapper
  made by CurrentThread() inside a fibre the library did not start is dropped
  by the first registry lookup after its task has finished.  A facade is
  registered without a counted reference and removes itself when its
  workload ends.

  WAITFOR.  The caller's context decides how it waits, whatever kind or pool
  the target is: a scheduled fibre parks through the wait queue (async.wait);
  any other caller (a dedicated or root context) blocks its OS thread in an
  interruptible wait.  A caller that is not a fibre gets a root handle (and
  its cancel token) first, so its own wait can be cancelled.  Joining oneself
  raises EThreadError.  WaitFor on a handle that has not started returns at
  once (as TThread does).  A cancelled wait raises EFiberCancelled once.

  FREEONTERMINATE.  (A facade differs: see above.)  The workload of a handle started here touches the handle
  while it runs (it sets Finished and wakes the joiners), so the running
  context holds a counted reference to the handle from Start until the
  workload ends, whether or not FreeOnTerminate is set; the flag is validated
  as documented (setting it after start raises EThreadError) and the owner may
  drop its reference at once.  A fibre or thread that never finishes is
  therefore never freed: Terminate is how to end it.  The same holds for a
  root handle until its thread detaches or exits.  The root context of a main
  thread that a static build ends without running thread-exit handlers is not
  finished by exit; it is released with the process.

  BIND AND UNBIND (card B5).  Each context binds and unbinds its own handle:
  a call on a handle that is not the caller's own raises EThreadError.  On a
  scheduled fibre (tkFiber, tkFiberWrap) Bind is FiberBind: the fibre then
  resumes only on the worker thread that ran it, after yield, sleep, socket,
  lock and event waits and after a cancellation wake (where EFiberCancelled is
  raised on that thread), until the outermost Unbind; see async.fibers for the
  pinned queue, the starvation case (a bound fibre waits for a worker that is
  running a non-yielding fibre; counted by BoundDelayedCount; a deadlock if
  that fibre waits on the bound one) and the fibre-table fields.  A dedicated
  context, a facade and a root context already own their OS thread, so Bind
  and Unbind only count and enforce the pairing.  Bindings nest on every kind;
  an Unbind without a Bind raises EThreadError. }

unit async.thread;

interface

uses
  SysUtils, async.errors, async.fibers, async.fibers.context, async.wait;

type
  IThread = interface
    { Make the workload eligible to run.  No effect on a running context. }
    procedure Start;
    { Request termination.  See docs/concurrency-api.adoc for which handle
      kinds also wake a parked wait. }
    procedure Terminate;
    { Wait for the target to finish; the caller's own context decides how
      it waits.  Raises EThreadError when joining oneself. }
    procedure WaitFor;
    { Tie the calling fibre to its OS thread until the matching Unbind;
      bindings nest.  Unmatched Unbind raises EThreadError. }
    procedure Bind;
    procedure Unbind;

    function GetFinished: Boolean;
    function GetTerminated: Boolean;
    function GetFreeOnTerminate: Boolean;
    { Raises EThreadError once the workload has started. }
    procedure SetFreeOnTerminate(AValue: Boolean);

    property Finished: Boolean read GetFinished;
    property Terminated: Boolean read GetTerminated;
    property FreeOnTerminate: Boolean
      read GetFreeOnTerminate write SetFreeOnTerminate;
  end;

{ The calling context's handle: the active fibre's, else a root context
  attached to this OS thread.  The same handle is returned on every call
  until DetachCurrentThread. }
function CurrentThread(): IThread;

{ Finalise this OS thread's root context now instead of at thread exit. }
procedure DetachCurrentThread();

type
  TThreadKind = (tkFiber, tkFiberWrap, tkDedicated, tkRoot, tkFacade);

  { The one handle class.  Exported only so that Classes.TThread can be a
    handle itself (kind tkFacade); nothing else derives from it, and its
    members are not an API. }
  TThreadHandle = class(IThread)
  private
    Kind: TThreadKind;
    Done: TWaitQueue;
    FStarted: Int32;       { atomic: 0 / 1 }
    FFinished: Int32;      { atomic: 0 / 1 }
    FTerminated: Int32;    { atomic: 0 / 1 }
    FFreeOnTerm: Int32;
    FJoinClaim: Int32;     { atomic: the facade's OS-thread join, once }
    FOsThread: Int64;      { the facade's pthread, joined not detached }
    FBindCount: Int32;     { Bind depth of the own-thread kinds; only the
                             owning thread touches it }
    KeyTask: Pointer;      { the fibre's task, fibre kinds }
    KeyCtx: UInt64;        { the context's Id, dedicated, facade and root kinds }
    Task: TFiberTask;      { keeps the task alive }
    Pool: TSchedPool;
    Proc: TFiberProc;
    Arg: Pointer;
    Token: TOsCancelToken;
    OwnsToken: Boolean;
    function IsSelf: Boolean;
    procedure MarkFinished;
  public
    constructor CreateHandle(AKind: TThreadKind);
    destructor Destroy; override;
    procedure Start;
    procedure Terminate;
    procedure WaitFor;
    procedure Bind;
    procedure Unbind;
    function GetFinished: Boolean;
    function GetTerminated: Boolean;
    function GetFreeOnTerminate: Boolean;
    procedure SetFreeOnTerminate(AValue: Boolean);
    { Facade support (Classes.TThread).  RunWorkload is what the facade's own
      OS thread runs between registering and finishing its context. }
    procedure RunWorkload; virtual;
    { The facade thread's start routine; a method so that the worker borrows
      Self instead of holding a counted reference (see Classes.TThread). }
    procedure RunFacade;
    function Started: Boolean;
    { The facade's pthread, once, for a joiner (0 when already claimed). }
    function TakeOsThread: Int64;
    { CancelOnTerminate of a facade (Classes.TThread).  True makes Terminate
      also request cancellation of the facade's OS thread: its cancel token is
      created here and installed by RunFacade.  Setting it after start raises
      EThreadError. }
    procedure SetCancelOnTerminate(AValue: Boolean);
    function GetCancelOnTerminate: Boolean;
  end;

{ Internal constructors (not part of the frozen contract; see the unit
  header).  The handle is not started: call Start.  AProc(AArg) is the
  workload.  APool nil means the pool current at Start. }
function NewFiberThread(AProc: TFiberProc; AArg: Pointer;
  APool: TSchedPool): IThread;
function NewDedicatedThread(AProc: TFiberProc; AArg: Pointer): IThread;

{ A cancellation point for a wait that parks outside TWaitQueue (TEvent).  If
  the calling OS thread has a cancel token with a pending request, raises
  EFiberCancelled once (later calls do not raise).  Does nothing without a
  token. }
procedure OsCancelPoint;
{ True when the calling OS thread's cancel token is one made for a
  CancelOnTerminate facade.  Only such a wait polls the token; any other
  thread (a root context, a dedicated handle) keeps its park unchanged. }
function OsCancelWatched: Boolean;

implementation

uses
  runtime.atomic, runtime.thread, runtime.arc, runtime.context, async.wait;

function pthread_detach(Thread: Int64): Int32;
  external 'pthread' name 'pthread_detach';
function _BlaiseThreadAtExit(Fn, Arg: Pointer): Int32;
  external name '_BlaiseThreadAtExit';

const
  WAIT_POLL_MS = 2;

type
  TThreadRunMethod = procedure of object;

var
  GRegMtx: array[0..7] of Int64;
  GReg: array of Pointer;      { raw TThreadHandle pointers }
  GRegN: Int;

{ --- the registry ----------------------------------------------------------- }

function TaskFinal(ATask: TFiberTask): Boolean;
begin
  Result := (ATask.State = fsDone) or (ATask.State = fsFailed) or
            (ATask.State = fsCancelled);
end;

procedure RegAdd(AHandle: TThreadHandle);
begin
  pthread_mutex_lock(@GRegMtx[0]);
  if GRegN >= Length(GReg) then
    SetLength(GReg, GRegN * 2 + 8);
  GReg[GRegN] := Pointer(AHandle);
  GRegN := GRegN + 1;
  pthread_mutex_unlock(@GRegMtx[0]);
end;

{ Remove AHandle; True if it was registered.  The caller then drops the
  registry's counted reference. }
function RegRemove(AHandle: TThreadHandle): Boolean;
var
  I: Int;
begin
  Result := False;
  pthread_mutex_lock(@GRegMtx[0]);
  I := 0;
  while I < GRegN do
  begin
    if GReg[I] = Pointer(AHandle) then
    begin
      GReg[I] := GReg[GRegN - 1];
      GReg[GRegN - 1] := nil;
      GRegN := GRegN - 1;
      Result := True;
      Break;
    end;
    I := I + 1;
  end;
  pthread_mutex_unlock(@GRegMtx[0]);
end;

{ The handle of a fibre task, or nil.  Wrappers of finished tasks are dropped
  on the way. }
function RegFindTask(ATask: TFiberTask): TThreadHandle;
var
  I: Int;
  H: TThreadHandle;
  Dead: Pointer;
begin
  Result := nil;
  while True do
  begin
    Dead := nil;
    pthread_mutex_lock(@GRegMtx[0]);
    I := 0;
    while I < GRegN do
    begin
      H := TThreadHandle(GReg[I]);
      if (H.Kind = tkFiberWrap) and (H.KeyTask <> Pointer(ATask)) and
         TaskFinal(H.Task) then
      begin
        Dead := GReg[I];
        GReg[I] := GReg[GRegN - 1];
        GReg[GRegN - 1] := nil;
        GRegN := GRegN - 1;
        Break;
      end;
      if ((H.Kind = tkFiber) or (H.Kind = tkFiberWrap)) and
         (H.KeyTask = Pointer(ATask)) then
      begin
        Result := H;
        Break;
      end;
      I := I + 1;
    end;
    H := nil;
    pthread_mutex_unlock(@GRegMtx[0]);
    if Dead = nil then
      Exit;
    _ClassRelease(Dead);
  end;
end;

function RegFindCtx(AId: UInt64): TThreadHandle;
var
  I: Int;
  H: TThreadHandle;
begin
  Result := nil;
  pthread_mutex_lock(@GRegMtx[0]);
  I := 0;
  while I < GRegN do
  begin
    H := TThreadHandle(GReg[I]);
    if ((H.Kind = tkDedicated) or (H.Kind = tkRoot) or (H.Kind = tkFacade)) and
       (H.KeyCtx = AId) then
    begin
      Result := H;
      Break;
    end;
    I := I + 1;
  end;
  H := nil;
  pthread_mutex_unlock(@GRegMtx[0]);
end;

{ --- TThreadHandle ---------------------------------------------------------- }

constructor TThreadHandle.CreateHandle(AKind: TThreadKind);
begin
  Self.Kind := AKind;
  Self.Done := TWaitQueue.Create();
  Self.FStarted := 0;
  Self.FFinished := 0;
  Self.FTerminated := 0;
  Self.FFreeOnTerm := 0;
  Self.KeyTask := nil;
  Self.KeyCtx := 0;
  Self.Task := nil;
  Self.Pool := nil;
  Self.Proc := nil;
  Self.Arg := nil;
  Self.Token := nil;
  Self.OwnsToken := False;
  Self.FJoinClaim := 0;
  Self.FOsThread := 0;
  Self.FBindCount := 0;
end;

destructor TThreadHandle.Destroy;
begin
  if Self.OwnsToken and (Self.Token <> nil) then
    Self.Token.Free();
  Self.Done.Free();
  inherited Destroy();
end;

procedure TThreadHandle.MarkFinished;
begin
  _AtomicAddInt32(@Self.FFinished, 1);
  Self.Done.WakeAll();
end;

function TThreadHandle.GetFinished: Boolean;
begin
  if Self.Kind = tkFiberWrap then
    Result := TaskFinal(Self.Task)
  else
    Result := _AtomicAddInt32(@Self.FFinished, 0) <> 0;
end;

function TThreadHandle.GetTerminated: Boolean;
begin
  Result := _AtomicAddInt32(@Self.FTerminated, 0) <> 0;
  if (not Result) and (Self.Task <> nil) then
    Result := Self.Task.Cancelled;
end;

function TThreadHandle.GetFreeOnTerminate: Boolean;
begin
  Result := Self.FFreeOnTerm <> 0;
end;

procedure TThreadHandle.SetFreeOnTerminate(AValue: Boolean);
begin
  if _AtomicAddInt32(@Self.FStarted, 0) <> 0 then
    raise EThreadError.Create(
      'FreeOnTerminate must be set before the thread starts');
  if AValue then
    Self.FFreeOnTerm := 1
  else
    Self.FFreeOnTerm := 0;
end;

procedure TThreadHandle.Bind;
begin
  if not Self.IsSelf() then
    raise EThreadError.Create(
      'Bind: a context binds only its own handle');
  if (Self.Kind = tkFiber) or (Self.Kind = tkFiberWrap) then
    FiberBind()
  else
    Self.FBindCount := Self.FBindCount + 1;
end;

procedure TThreadHandle.Unbind;
begin
  if not Self.IsSelf() then
    raise EThreadError.Create(
      'Unbind: a context unbinds only its own handle');
  if (Self.Kind = tkFiber) or (Self.Kind = tkFiberWrap) then
  begin
    if not FiberUnbind() then
      raise EThreadError.Create('Unbind without a matching Bind');
  end
  else
  begin
    if Self.FBindCount <= 0 then
      raise EThreadError.Create('Unbind without a matching Bind');
    Self.FBindCount := Self.FBindCount - 1;
  end;
end;

function TThreadHandle.IsSelf: Boolean;
var
  T: TFiberTask;
  C: PSlotContext;
begin
  T := CurrentFiberTask();
  if (Self.Kind = tkFiber) or (Self.Kind = tkFiberWrap) then
  begin
    Result := (Self.KeyTask <> nil) and (Pointer(T) = Self.KeyTask);
    Exit;
  end;
  Result := False;
  if T <> nil then
    Exit;
  if Self.KeyCtx = 0 then
    Exit;
  C := CtxActive();
  Result := (C <> nil) and (C^.Id = Self.KeyCtx);
end;

procedure TThreadHandle.Terminate;
begin
  _AtomicAddInt32(@Self.FTerminated, 1);
  if (Self.Kind = tkFiber) or (Self.Kind = tkFiberWrap) then
  begin
    if Self.Task <> nil then
      FiberCancel(Self.Task);
  end
  else if Self.Token <> nil then
    Self.Token.RequestCancel();
end;

procedure TThreadHandle.WaitFor;
var
  W: TWaiter;
  Ms: Int64;
  Me: IThread;
  Th: Int64;
begin
  if _AtomicAddInt32(@Self.FStarted, 0) = 0 then
    Exit;
  if Self.IsSelf() then
    raise EThreadError.Create('WaitFor: a thread cannot wait for itself');
  { an OS-thread caller gets a root handle, and with it a cancel token, so
    that its wait is interruptible }
  if CurrentFiberTask() = nil then
    Me := CurrentThread();
  Ms := -1;
  if Self.Kind = tkFiberWrap then
    Ms := WAIT_POLL_MS;
  while not Self.GetFinished() do
  begin
    W := Self.Done.Enqueue();
    if Self.GetFinished() then
    begin
      W.Wait(0);
      Break;
    end;
    W.Wait(Ms);
  end;
  { the facade's thread is joined, not detached: when WaitFor returns the OS
    thread is gone and its resources are freed }
  if Self.Kind = tkFacade then
  begin
    Th := Self.TakeOsThread();
    if Th <> 0 then
      pthread_join(Th, nil);
  end;
end;

function TThreadHandle.Started: Boolean;
begin
  Result := _AtomicAddInt32(@Self.FStarted, 0) <> 0;
end;

function TThreadHandle.TakeOsThread: Int64;
begin
  Result := 0;
  if _AtomicAddInt32(@Self.FJoinClaim, 1) = 0 then
    Result := Self.FOsThread;
end;

procedure TThreadHandle.SetCancelOnTerminate(AValue: Boolean);
begin
  if Self.Started() then
    raise EThreadError.Create(
      'CancelOnTerminate must be set before the thread starts');
  if AValue then
  begin
    if Self.Token = nil then
    begin
      Self.Token := TOsCancelToken.Create();
      Self.Token.SetPolls();
      Self.OwnsToken := True
    end
  end
  else if Self.Token <> nil then
  begin
    if Self.OwnsToken then
      Self.Token.Free();
    Self.Token := nil;
    Self.OwnsToken := False
  end;
end;

function TThreadHandle.GetCancelOnTerminate: Boolean;
begin
  Result := Self.Token <> nil;
end;

procedure OsCancelPoint;
var
  Tok: TOsCancelToken;
begin
  Tok := OsCancelToken();
  if Tok = nil then
    Exit;
  if Tok.TakeCancel() then
    raise EFiberCancelled.Create('fiber cancelled');
end;

function OsCancelWatched: Boolean;
var
  Tok: TOsCancelToken;
begin
  Tok := OsCancelToken();
  Result := (Tok <> nil) and Tok.Polls();
end;

procedure TThreadHandle.RunWorkload;
begin
  if Self.Proc <> nil then
    Self.Proc(Self.Arg);
end;

{ --- workloads -------------------------------------------------------------- }

{ The end of a started workload: leave the registry, mark the handle finished
  (joiners wake) and drop the context's reference.  The caller's own local
  reference keeps the handle valid until after this. }
procedure FinishWorkload(AHandle: TThreadHandle);
var
  Was: Boolean;
begin
  Was := RegRemove(AHandle);
  AHandle.MarkFinished();
  if Was then
    _ClassRelease(Pointer(AHandle));
end;

procedure FiberEntry(AArg: Pointer);
var
  H: TThreadHandle;
  T: TFiberTask;
begin
  H := TThreadHandle(AArg);
  T := CurrentFiberTask();
  H.KeyTask := Pointer(T);
  RegAdd(H);
  try
    H.Proc(H.Arg);
  finally
    FinishWorkload(H);
  end;
end;

procedure DedicatedEntry(AArg: Pointer);
var
  H: TThreadHandle;
  C: PSlotContext;
begin
  H := TThreadHandle(AArg);
  C := CtxCurrent();
  H.KeyCtx := C^.Id;
  RegAdd(H);
  SetOsCancelToken(H.Token);
  try
    try
      H.Proc(H.Arg);
    except
      { the exception does not outlive the thread; a cancelled workload ends
        here as well }
    end;
  finally
    SetOsCancelToken(nil);
    FinishWorkload(H);
  end;
end;

{ The facade's whole life on its own OS thread: register the thread's
  context, run the workload, then finish (leave the registry, mark finished,
  drop the FreeOnTerminate reference).  Run as a method: a call on Self takes
  no reference, so a running facade does not pin its owner's instance. }
procedure TThreadHandle.RunFacade;
var
  C: PSlotContext;
  Pinned: Boolean;
  Installed: Boolean;
begin
  C := CtxCurrent();
  Self.KeyCtx := C^.Id;
  RegAdd(Self);
  Installed := Self.Token <> nil;
  if Installed then
    SetOsCancelToken(Self.Token);
  try
    try
      Self.RunWorkload();
    except
      { a cancellation that Execute did not catch ends the thread here: the
        handle is finished below, as for a normal return }
      on E: EFiberCancelled do
      begin
      end
    end
  finally
    if Installed and (OsCancelToken() = Self.Token) then
      SetOsCancelToken(nil);
    Pinned := Self.FFreeOnTerm <> 0;
    RegRemove(Self);
    Self.MarkFinished();
    { the last touch of the instance: this release may destroy it }
    if Pinned then
      _ClassRelease(Pointer(Self));
  end;
end;

procedure TThreadHandle.Start;
var
  T: TFiberTask;
  P: TSchedPool;
  Th: Int64;
  Entry: TThreadRunMethod;
begin
  if (Self.Kind = tkFiberWrap) or (Self.Kind = tkRoot) then
    Exit;
  if _AtomicAddInt32(@Self.FStarted, 1) <> 0 then
    Exit;
  { the running context's reference.  A facade (TThread) holds one only
    under FreeOnTerminate: its owner's reference is what keeps the thread
    alive, and releasing the last one terminates and joins it. }
  if (Self.Kind <> tkFacade) or (Self.FFreeOnTerm <> 0) then
    _ClassAddRef(Pointer(Self));
  if Self.Kind = tkFacade then
  begin
    Entry := @Self.RunFacade;
    if pthread_create(@Self.FOsThread, nil, PPointer(@Entry)^, Pointer(Self)) <> 0 then
    begin
      _AtomicSubInt32(@Self.FStarted, 1);
      if Self.FFreeOnTerm <> 0 then
        _ClassRelease(Pointer(Self));
    end;
    Exit;
  end;
  if Self.Kind = tkFiber then
  begin
    try
      P := Self.Pool;
      if P = nil then
        P := CurrentPool();
      T := P.Spawn(@FiberEntry, Pointer(Self), 0);
    except
      _AtomicSubInt32(@Self.FStarted, 1);
      _ClassRelease(Pointer(Self));
      raise;
    end;
    Self.Task := T;
    Self.KeyTask := Pointer(T);
    if _AtomicAddInt32(@Self.FTerminated, 0) <> 0 then
      FiberCancel(T);
  end
  else
  begin
    Th := 0;
    if pthread_create(@Th, nil, Pointer(@DedicatedEntry), Pointer(Self)) <> 0 then
    begin
      _AtomicSubInt32(@Self.FStarted, 1);
      _ClassRelease(Pointer(Self));
      raise EThreadError.Create('Start: cannot create the OS thread');
    end;
    pthread_detach(Th);
  end;
end;

function NewFiberThread(AProc: TFiberProc; AArg: Pointer;
  APool: TSchedPool): IThread;
var
  H: TThreadHandle;
begin
  H := TThreadHandle.CreateHandle(tkFiber);
  H.Proc := AProc;
  H.Arg := AArg;
  H.Pool := APool;
  Result := H;
end;

function NewDedicatedThread(AProc: TFiberProc; AArg: Pointer): IThread;
var
  H: TThreadHandle;
begin
  H := TThreadHandle.CreateHandle(tkDedicated);
  H.Proc := AProc;
  H.Arg := AArg;
  H.Token := TOsCancelToken.Create();
  H.OwnsToken := True;
  Result := H;
end;

{ --- CurrentThread and DetachCurrentThread ---------------------------------- }

{ The root's end (detach, or thread exit): the handle is finished and the
  registry's reference released, after the thread's token is uninstalled. }
procedure FinishRoot(AId: UInt64);
var
  H: TThreadHandle;
  Was: Boolean;
begin
  H := RegFindCtx(AId);
  if H = nil then
    Exit;
  if H.Kind <> tkRoot then
    Exit;
  if (H.Token <> nil) and (OsCancelToken() = H.Token) then
    SetOsCancelToken(nil);
  Was := RegRemove(H);
  H.MarkFinished();
  if Was then
    _ClassRelease(Pointer(H));
end;

procedure RootExitHook(AArg: Pointer);
begin
  FinishRoot(UInt64(Int64(AArg)));
end;

function CurrentThread(): IThread;
var
  T: TFiberTask;
  C: PSlotContext;
  H: TThreadHandle;
begin
  T := CurrentFiberTask();
  if T <> nil then
  begin
    H := RegFindTask(T);
    if H = nil then
    begin
      H := TThreadHandle.CreateHandle(tkFiberWrap);
      H.Task := T;
      H.KeyTask := Pointer(T);
      H.FStarted := 1;
      _ClassAddRef(Pointer(H));
      RegAdd(H);
    end;
    Result := H;
    Exit;
  end;
  C := CtxCurrent();
  H := RegFindCtx(C^.Id);
  if H = nil then
  begin
    H := TThreadHandle.CreateHandle(tkRoot);
    H.KeyCtx := C^.Id;
    H.FStarted := 1;
    H.Token := OsCancelToken();
    if H.Token = nil then
    begin
      H.Token := TOsCancelToken.Create();
      H.OwnsToken := True;
      SetOsCancelToken(H.Token);
    end;
    _ClassAddRef(Pointer(H));
    RegAdd(H);
    _BlaiseThreadAtExit(Pointer(@RootExitHook), Pointer(Int64(C^.Id)));
  end;
  Result := H;
end;

procedure DetachCurrentThread();
var
  C: PSlotContext;
  Id: UInt64;
begin
  C := CtxRoot();
  Id := 0;
  if C <> nil then
    Id := C^.Id;
  if _CtxDetachCurrentThread() then
    FinishRoot(Id);
end;

initialization
  pthread_mutex_init(@GRegMtx[0], nil);
  GRegN := 0;

end.
