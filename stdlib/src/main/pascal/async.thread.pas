{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ IThread: the one handle for a fibre or an OS thread, plus the free
  functions CurrentThread and DetachCurrentThread.

  OWNER: card C1 fills in the bodies (B5 later wires Bind and Unbind, in this
  file).  FROZEN by card P0-3: the declarations below are the contract in
  docs/concurrency-api.adoc; no card changes a signature.  Until then every
  routine raises ENotImplemented.

  The TThread facade (CancelOnTerminate) lives in classes.pas and is added
  by cards C2 and C3; it is documented in docs/concurrency-api.adoc only. }

unit async.thread;

interface

uses
  SysUtils, async.errors;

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

implementation

function CurrentThread(): IThread;
begin
  Result := nil;
  raise ENotImplemented.Create('CurrentThread: owner card C1');
end;

procedure DetachCurrentThread();
begin
  raise ENotImplemented.Create('DetachCurrentThread: owner card C1');
end;

end.
