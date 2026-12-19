{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

unit async.mutex;

interface

uses
  SysUtils, generics.collections, async.errors, async.wait;

type
  TMutex = class
  private
    FMtx: array[0..7] of Int64;     { guards FHeld, FOwner, FIn, enqueueing }
    FHeld: Boolean;
    FOwner: Pointer;                { owning context; nil while handed off }
    FQueue: TWaitQueue;
    FIn: TList<TWaiter>;            { waiters between Enqueue and leaving }
    function Acquire(AMs: Int64): Boolean;
    procedure Depart(AWaiter: TWaiter);
    procedure ReleaseLocked;
  public
    constructor Create;
    destructor Destroy; override;
    { Block until the mutex is held by the caller. }
    procedure Lock; overload;
    { As Lock, giving up after ATimeoutMs milliseconds; True when the mutex
      is now held, False on timeout. }
    function Lock(ATimeoutMs: Int32): Boolean; overload;
    { Take the mutex if free, without waiting. }
    function TryLock: Boolean;
    procedure Unlock;
  end;

implementation

uses
  runtime.context, runtime.thread;

const
  WS_WOKEN = 1;     { TWaiter.FState: Unlock (or a hand-on) chose this waiter }

constructor TMutex.Create;
begin
  inherited Create();
  pthread_mutex_init(@Self.FMtx[0], nil);
  Self.FHeld := False;
  Self.FOwner := nil;
  Self.FQueue := TWaitQueue.Create();
  Self.FIn := TList<TWaiter>.Create();
end;

destructor TMutex.Destroy;
begin
  Self.FIn.Free();
  Self.FQueue.Free();
  pthread_mutex_destroy(@Self.FMtx[0]);
  inherited Destroy();
end;

{ Give the mutex up (FMtx held): to the first waiter, else free. }
procedure TMutex.ReleaseLocked;
begin
  Self.FOwner := nil;
  if not Self.FQueue.WakeOne() then
    Self.FHeld := False;
end;

{ AWaiter leaves without owning the mutex (timeout or an exception).  If the
  wakeup had chosen it, ownership is in flight: unless another waiter now
  holds that wakeup (async.wait passed it on), release the mutex here. }
procedure TMutex.Depart(AWaiter: TWaiter);
var
  I: Int;
  W: TWaiter;
  InFlight: Boolean;
  Granted: Boolean;
begin
  pthread_mutex_lock(@Self.FMtx[0]);
  Self.FQueue.Lock();
  Granted := AWaiter.FState = WS_WOKEN;
  Self.FQueue.Unlock();
  I := 0;
  while I < Self.FIn.Count do
  begin
    if Pointer(Self.FIn.Get(I)) = Pointer(AWaiter) then
    begin
      Self.FIn.Delete(I);
      Break;
    end;
    I := I + 1;
  end;
  if Granted and Self.FHeld and (Self.FOwner = nil) then
  begin
    InFlight := False;
    Self.FQueue.Lock();
    I := 0;
    while I < Self.FIn.Count do
    begin
      W := Self.FIn.Get(I);
      if W.FState = WS_WOKEN then
        InFlight := True;
      I := I + 1;
    end;
    Self.FQueue.Unlock();
    if not InFlight then
      Self.ReleaseLocked();
  end;
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

{ AMs < 0: no deadline; 0: poll. }
function TMutex.Acquire(AMs: Int64): Boolean;
var
  Me: Pointer;
  W: TWaiter;
  R: TWaitResult;
  Claimed: Boolean;
begin
  Me := Pointer(CtxCurrent());
  pthread_mutex_lock(@Self.FMtx[0]);
  if not Self.FHeld then
  begin
    Self.FHeld := True;
    Self.FOwner := Me;
    pthread_mutex_unlock(@Self.FMtx[0]);
    Result := True;
    Exit;
  end;
  if AMs = 0 then
  begin
    pthread_mutex_unlock(@Self.FMtx[0]);
    Result := False;
    Exit;
  end;
  if Self.FOwner = Me then
  begin
    pthread_mutex_unlock(@Self.FMtx[0]);
    raise EMutexError.Create('TMutex.Lock: the mutex is not recursive');
  end;
  W := nil;
  Claimed := False;
  try
    W := Self.FQueue.Enqueue();
    Self.FIn.Add(W);
    pthread_mutex_unlock(@Self.FMtx[0]);
    R := W.Wait(AMs);
    pthread_mutex_lock(@Self.FMtx[0]);
    if R = wrWoken then
    begin
      { Unlock handed ownership to us (FHeld stayed True). }
      Self.FOwner := Me;
      Claimed := True;
      Self.FIn.Delete(Self.FIn.IndexOf(W));
    end;
    pthread_mutex_unlock(@Self.FMtx[0]);
    Result := Claimed;
  finally
    if (W <> nil) and (not Claimed) then
      Self.Depart(W);
  end;
end;

procedure TMutex.Lock;
begin
  Self.Acquire(-1);
end;

function TMutex.Lock(ATimeoutMs: Int32): Boolean;
begin
  if ATimeoutMs < 0 then
    ATimeoutMs := 0;
  Result := Self.Acquire(ATimeoutMs);
end;

function TMutex.TryLock: Boolean;
begin
  Result := Self.Acquire(0);
end;

procedure TMutex.Unlock;
var
  Me: Pointer;
begin
  Me := Pointer(CtxCurrent());
  pthread_mutex_lock(@Self.FMtx[0]);
  if (not Self.FHeld) or (Self.FOwner <> Me) then
  begin
    pthread_mutex_unlock(@Self.FMtx[0]);
    raise EMutexError.Create('TMutex.Unlock: the caller does not own the mutex');
  end;
  Self.ReleaseLocked();
  pthread_mutex_unlock(@Self.FMtx[0]);
end;

end.
