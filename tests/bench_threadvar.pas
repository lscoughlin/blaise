{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

program BenchThreadvar;

{ Cost of a threadvar access: plain global vs fibre-local threadvar (default)
  vs [NativeTLS] threadvar.  Each loop does read-modify-write of the variable.
  Run on the main thread (root context, no fibres in use) and inside a fibre.

  Run from the project root:

    compiler/target/blaise --source tests/bench_threadvar.pas --output /tmp/bench_threadvar
    /tmp/bench_threadvar

  Results are in ps per operation, best of REPS runs.  Compare ratios, not
  absolute times, between machines. }

uses
  async.fibers;

const
  N = 100000000;
  REPS = 5;

var
  GPlain: Int64;

threadvar
  TFib: Int64;
  [NativeTLS] TNat: Int64;

procedure LoopPlain;
var
  I: Int64;
begin
  for I := 1 to N do
    GPlain := GPlain + 1;
end;

procedure LoopFib;
var
  I: Int64;
begin
  for I := 1 to N do
    TFib := TFib + 1;
end;

procedure LoopNat;
var
  I: Int64;
begin
  for I := 1 to N do
    TNat := TNat + 1;
end;

procedure LoopLocal;
var
  I, V: Int64;
begin
  V := 0;
  for I := 1 to N do
    V := V + 1;
  GPlain := V;
end;

procedure Report(const AName: string; AMin: Int64);
begin
  WriteLn(AName, ' ', (AMin * 1000) div N, ' ps/op  [', AMin div 1000000, ' ms / ', N, ' ops]');
end;

type TProc = procedure;

procedure RunOne(const AName: string; AProc: TProc);
var
  R: Int;
  T0, D, Best: Int64;
begin
  Best := High(Int64);
  for R := 1 to REPS do
  begin
    T0 := MonotonicNowNs();
    AProc();
    D := MonotonicNowNs() - T0;
    if D < Best then
      Best := D;
  end;
  Report(AName, Best);
end;

procedure RunAll(const AWhere: string);
begin
  WriteLn('== ', AWhere);
  RunOne('local-in-register-ish ', @LoopLocal);
  RunOne('plain global          ', @LoopPlain);
  RunOne('threadvar fibre-local ', @LoopFib);
  RunOne('threadvar [NativeTLS] ', @LoopNat);
end;

procedure FibreBody(AArg: Pointer);
begin
  RunAll('inside a fibre');
end;

begin
  RunAll('main thread (root context, no fibres)');
  SpawnFiber(@FibreBody, nil);
  RunScheduler();
end.
