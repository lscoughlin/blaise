{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ IExecutor, TThreadPool (1:1, dedicated) and TFiberPool (M:N, shared).

  OWNERS: card C5 fills IExecutor and TThreadPool, card C6 fills TFiberPool.
  FROZEN by card P0-3 (docs/concurrency-api.adoc).  Until then every method
  raises ENotImplemented.

  Contract: Execute, Enqueue and Submit raise EExecutorRejected when the executor is
  shutting down or full; TrySubmit returns False instead.  Shutdown stops
  admission and lets accepted work drain.  AwaitTermination waits for that
  drain and returns False on timeout.  A submission's failure reaches only
  its own promise.  A TFiberPool owns the TThreadPool it is constructed with
  and nobody else may use that pool. }

unit async.executors;

interface

uses
  SysUtils, async.errors, async.promise;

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

  { 1:1: every submission runs as a dedicated fibre on its own OS thread.
    AWorkers is the worker count (> 0); AQueueBound is the number of
    accepted submissions that may wait for a worker (0 = unbounded). }
  TThreadPool = class(IExecutor)
  public
    constructor Create(AWorkers: Int32; AQueueBound: Int32);
    destructor Destroy; override;
    procedure Execute(AProc: TTaskProc);
    function Enqueue(AProc: TTaskProc): ISubmission;
    function TrySubmit(AProc: TTaskProc): Boolean;
    procedure Shutdown;
    function AwaitTermination(ATimeoutMs: Int32): Boolean;
    function GetShutdown: Boolean;
    property IsShutdown: Boolean read GetShutdown;
  end;

  { M:N: many live fibres share the OS threads of AThreads, which the pool
    owns exclusively from construction on.  AQueueBound as for TThreadPool. }
  TFiberPool = class(IExecutor)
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

function Submit<T>(const AExecutor: IExecutor; AFunc: TTaskFunc<T>): IPromise<T>;
begin
  Result := nil;
  raise ENotImplemented.Create('Submit: owner card C5');
end;

constructor TThreadPool.Create(AWorkers: Int32; AQueueBound: Int32);
begin
  inherited Create();
end;

destructor TThreadPool.Destroy;
begin
  inherited Destroy();
end;

procedure TThreadPool.Execute(AProc: TTaskProc);
begin
  raise ENotImplemented.Create('TThreadPool.Execute: owner card C5');
end;

function TThreadPool.Enqueue(AProc: TTaskProc): ISubmission;
begin
  Result := nil;
  raise ENotImplemented.Create('TThreadPool.Enqueue: owner card C5');
end;

function TThreadPool.TrySubmit(AProc: TTaskProc): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TThreadPool.TrySubmit: owner card C5');
end;

procedure TThreadPool.Shutdown;
begin
  raise ENotImplemented.Create('TThreadPool.Shutdown: owner card C5');
end;

function TThreadPool.AwaitTermination(ATimeoutMs: Int32): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TThreadPool.AwaitTermination: owner card C5');
end;

function TThreadPool.GetShutdown: Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TThreadPool.GetShutdown: owner card C5');
end;

constructor TFiberPool.Create(AThreads: TThreadPool; AQueueBound: Int32);
begin
  inherited Create();
end;

destructor TFiberPool.Destroy;
begin
  inherited Destroy();
end;

procedure TFiberPool.Execute(AProc: TTaskProc);
begin
  raise ENotImplemented.Create('TFiberPool.Execute: owner card C6');
end;

function TFiberPool.Enqueue(AProc: TTaskProc): ISubmission;
begin
  Result := nil;
  raise ENotImplemented.Create('TFiberPool.Enqueue: owner card C6');
end;

function TFiberPool.TrySubmit(AProc: TTaskProc): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TFiberPool.TrySubmit: owner card C6');
end;

procedure TFiberPool.Shutdown;
begin
  raise ENotImplemented.Create('TFiberPool.Shutdown: owner card C6');
end;

function TFiberPool.AwaitTermination(ATimeoutMs: Int32): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TFiberPool.AwaitTermination: owner card C6');
end;

function TFiberPool.GetShutdown: Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TFiberPool.GetShutdown: owner card C6');
end;

end.
