{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for the L2 readiness reactor (docs/async-networking-design.adoc,
  [#reactor]): a real reactor round-trip (epoll on Linux, kqueue on FreeBSD)
  over a socketpair — Add read interest,
  write to the peer, assert Wait delivers the token with ioRead; Modify to
  write interest; Remove; Wake interrupts a blocked Wait; the eventfd drain
  never spuriously delivers.

  NATIVE BACKEND ONLY (async.reactor is part of the fiber runtime; the runner
  is native).  Self-registers via the initialization section. }

unit Reactor.Tests;

{$IFDEF DARWIN}{$DEFINE TEST_KQUEUE}{$ENDIF}
{$IFDEF FREEBSD}{$DEFINE TEST_KQUEUE}{$ENDIF}

interface

uses
  blaise.testing, SysUtils, async.reactor,
  { the per-OS readiness reactor: kqueue on FreeBSD and macOS, epoll on
    Linux, poll (WSAPoll) on Windows.  All expose the same surface, so the
    tests are written against a TOsReactor alias and exercise whichever
    adapter the target actually uses (GH #204 fallout: the hard epoll
    dependency could not compile on FreeBSD).
    NOTE: TAlias.Create() through such an alias used to silently SKIP the
    constructor body -- fixed alongside this port; see the alias-constructor
    tests in cp.test.classes. }
  {$IFDEF WINDOWS}
  async.reactor.poll,
  {$ELSE}
  {$IFDEF FREEBSD}
  async.reactor.kqueue,
  {$ELSE}
  {$IFDEF DARWIN}
  async.reactor.kqueue,
  {$ELSE}
  async.reactor.epoll,
  {$ENDIF}
  {$ENDIF}
  {$ENDIF}
  async.fibers, runtime.atomic, runtime.thread;

type
  {$IFDEF WINDOWS}
  TOsReactor = TPollReactor;
  {$ELSE}
  {$IFDEF FREEBSD}
  TOsReactor = TKqueueReactor;
  {$ELSE}
  {$IFDEF DARWIN}
  TOsReactor = TKqueueReactor;
  {$ELSE}
  TOsReactor = TEpollReactor;
  {$ENDIF}
  {$ENDIF}
  {$ENDIF}

  TReactorTests = class(TTestCase)
  published
    procedure TestPoll_EmptyBeforeWrite;
    procedure TestWait_DeliversTokenWithRead;
    procedure TestModify_ToWritable;
    procedure TestRemove_DropsInterest;
    procedure TestWake_InterruptsBlockedWait;
    procedure TestWake_DrainNoSpuriousDelivery;
    procedure TestPrivateFactoryIndependenceAndReuse;
    procedure TestPrivatePendingWakeAndDeadline;
    procedure TestPrivateConcurrentWake;
    procedure TestPrivateDescriptorCleanup;
    {$IFDEF TEST_KQUEUE}
    procedure TestFailedAddDisarmsPartialKqueueRegistration;
    {$ENDIF}
    { GH #280: workers register and remove fds at the same time, so the
      count must be atomic: it drifted, and at 0 with fds registered no
      worker waited on them any more }
    procedure TestFdCount_ConcurrentAddRemove;
  end;

  { Increment 2: scheduler <-> reactor integration.  A fiber registers read
    interest on a socketpair fd with the GLOBAL reactor (token =
    CurrentFiberTask), parks via FiberParkCurrent, and the single-worker
    scheduler's idle-park blocks in the reactor.  When the peer end is written,
    the reactor resumes the parked fiber. }
  TReactorSchedulerTests = class(TTestCase)
  published
    procedure TestFiberParksOnFdThenResumes;
    { the reactor was asked only when nothing was ready to run, so a fiber
      waiting for I/O was shut out by any that kept yielding }
    procedure TestBusyFibersDoNotShutOutIo;
    procedure TestSchedulerWithPrivateReactors;
  end;

  { First use of the global reactor from many OS threads at once creates exactly
    one reactor, and every caller gets that one. }
  TReactorInitRaceTests = class(TTestCase)
  published
    procedure TestConcurrentFirstUseCreatesOneReactor;
  end;

implementation

const
  AF_UNIX = 1;
  SOCK_STREAM = 1;

function c_socketpair(ADomain, AType, AProtocol: Int32; ASv: Pointer): Int32;
  external name 'socketpair';
function c_close_fd(AFd: Int32): Int32; external name 'close';
function c_write_fd(AFd: Int32; ABuf: Pointer; ACount: Int64): Int64;
  external name 'write';
function c_read_fd(AFd: Int32; ABuf: Pointer; ACount: Int64): Int64;
  external name 'read';
{$IFDEF WINDOWS}
function CurrentProcessHandle: Pointer; external 'kernel32' name 'GetCurrentProcess';
function ProcessHandleCount(ProcessHandle: Pointer; var Count: UInt32): Int32;
  external 'kernel32' name 'GetProcessHandleCount';
{$ELSE}
function c_fcntl_fd(AFd, ACmd: Int32): Int32; cdecl; varargs; external name 'fcntl';
{$ENDIF}

{ Make a connected AF_UNIX stream socketpair; returns True on success. }
function MakePair(out AFd0, AFd1: Int): Boolean;
var
  Sv: array[0..1] of Int32;
begin
  Sv[0] := -1;
  Sv[1] := -1;
  if c_socketpair(AF_UNIX, SOCK_STREAM, 0, @Sv[0]) <> 0 then
    Exit(False);
  AFd0 := Sv[0];
  AFd1 := Sv[1];
  Result := True;
end;

{ A fresh reactor per test keeps them independent (the global GReactor is a
  process-wide singleton; the tests here exercise a private instance). }
function NewReactor: TOsReactor;
begin
  Result := TOsReactor.Create();
end;

procedure TReactorTests.TestPoll_EmptyBeforeWrite;
var
  R: TOsReactor;
  A, B: Int;
  Ready: TReadyList;
  RdOnly: TIoInterests;
  N: Int;
begin
  AssertTrue('socketpair', MakePair(A, B));
  R := NewReactor();
  RdOnly := [ioRead];
  R.Add(A, RdOnly, Pointer(UInt(1)));
  AssertEquals('one fd registered', 1, R.FdCount());
  N := R.Wait(0, Ready);          { poll: nothing written yet }
  AssertEquals('empty poll before any write', 0, N);
  R.Free();
  c_close_fd(A);
  c_close_fd(B);
end;

procedure TReactorTests.TestWait_DeliversTokenWithRead;
var
  R: TOsReactor;
  A, B: Int;
  Ready: TReadyList;
  RdOnly, Evs: TIoInterests;
  Tok: Pointer;
  N: Int;
  Byte1: Byte;
begin
  AssertTrue('socketpair', MakePair(A, B));
  R := NewReactor();
  RdOnly := [ioRead];
  Tok := Pointer(UInt($ABCD));
  R.Add(A, RdOnly, Tok);
  Byte1 := 88;
  AssertEquals('wrote one byte', Int64(1), c_write_fd(B, @Byte1, 1));
  N := R.Wait(200, Ready);
  AssertEquals('one fd ready', 1, N);
  AssertTrue('token round-trips', Ready[0].Token = Tok);
  Evs := Ready[0].Events;
  AssertTrue('read readiness reported', ioRead in Evs);
  R.Free();
  c_close_fd(A);
  c_close_fd(B);
end;

procedure TReactorTests.TestModify_ToWritable;
var
  R: TOsReactor;
  A, B: Int;
  Ready: TReadyList;
  RdOnly, WrOnly, Evs: TIoInterests;
  N: Int;
begin
  AssertTrue('socketpair', MakePair(A, B));
  R := NewReactor();
  RdOnly := [ioRead];
  WrOnly := [ioWrite];
  R.Add(A, RdOnly, Pointer(UInt(7)));
  { With no data pending, a read-interest poll is empty. }
  AssertEquals('read-interest poll empty', 0, R.Wait(0, Ready));
  { A fresh socketpair endpoint is immediately writable. }
  R.Modify(A, WrOnly, Pointer(UInt(7)));
  N := R.Wait(200, Ready);
  AssertEquals('writable after modify', 1, N);
  Evs := Ready[0].Events;
  AssertTrue('write readiness reported', ioWrite in Evs);
  R.Free();
  c_close_fd(A);
  c_close_fd(B);
end;

procedure TReactorTests.TestRemove_DropsInterest;
var
  R: TOsReactor;
  A, B: Int;
  Ready: TReadyList;
  RdOnly: TIoInterests;
  Byte1: Byte;
begin
  AssertTrue('socketpair', MakePair(A, B));
  R := NewReactor();
  RdOnly := [ioRead];
  R.Add(A, RdOnly, Pointer(UInt(3)));
  AssertEquals('registered', 1, R.FdCount());
  R.Remove(A);
  AssertEquals('count back to zero', 0, R.FdCount());
  { Even with data pending, a removed fd is not delivered. }
  Byte1 := 1;
  c_write_fd(B, @Byte1, 1);
  AssertEquals('removed fd never delivered', 0, R.Wait(50, Ready));
  R.Free();
  c_close_fd(A);
  c_close_fd(B);
end;

procedure TReactorTests.TestWake_InterruptsBlockedWait;
var
  R: TOsReactor;
  Ready: TReadyList;
  N: Int;
begin
  { No fds registered.  Arm a wake, then Wait with a generous timeout: the
    eventfd makes Wait return promptly with nothing delivered (rather than
    blocking the full timeout). }
  R := NewReactor();
  R.Wake();
  N := R.Wait(2000, Ready);
  AssertEquals('wake delivers no tokens', 0, N);
  { A second Wait must NOT see the (already drained) wake — a short poll. }
  N := R.Wait(0, Ready);
  AssertEquals('wake was one-shot', 0, N);
  R.Free();
end;

procedure TReactorTests.TestWake_DrainNoSpuriousDelivery;
var
  R: TOsReactor;
  A, B: Int;
  Ready: TReadyList;
  RdOnly, Evs: TIoInterests;
  Byte1: Byte;
  N: Int;
begin
  { A real fd AND a wake pending together: Wait must deliver ONLY the real
    fd's token, never the internal wake fd (token nil). }
  AssertTrue('socketpair', MakePair(A, B));
  R := NewReactor();
  RdOnly := [ioRead];
  R.Add(A, RdOnly, Pointer(UInt($55)));
  Byte1 := 7;
  c_write_fd(B, @Byte1, 1);
  R.Wake();
  N := R.Wait(200, Ready);
  AssertEquals('exactly one token (wake not surfaced)', 1, N);
  AssertTrue('the real token', Ready[0].Token = Pointer(UInt($55)));
  Evs := Ready[0].Events;
  AssertTrue('read ready', ioRead in Evs);
  R.Free();
  c_close_fd(A);
  c_close_fd(B);
end;

{ A private owner imports the target adapter and calls its existing factory.
  The global reactor remains the scheduler's instance. }
procedure TReactorTests.TestPrivateFactoryIndependenceAndReuse;
var
  R1, R2, Global: TReactor;
  A, B, C, D, N: Int;
  Ready: TReadyList;
  Byte1: Byte;
begin
  A := -1; B := -1; C := -1; D := -1; R1 := nil; R2 := nil;
  try
    AssertTrue('first socketpair', MakePair(A, B));
    AssertTrue('second socketpair', MakePair(C, D));
    R1 := CreateOsReactor();
    R2 := CreateOsReactor();
    Global := GetReactor();
    AssertTrue('three independent reactors', (R1 <> R2) and (R1 <> Global) and (R2 <> Global));
    R1.Add(A, [], Pointer(UInt(11)));
    R2.Add(C, [ioRead], Pointer(UInt(22)));
    Byte1 := 1;
    AssertEquals('first write', Int64(1), c_write_fd(B, @Byte1, 1));
    AssertEquals('second write', Int64(1), c_write_fd(D, @Byte1, 1));
    AssertEquals('empty interest delivers nothing', 0, R1.Wait(20, Ready));
    N := R2.Wait(200, Ready);
    AssertEquals('second registration ready', 1, N);
    AssertTrue('second token', Ready[0].Token = Pointer(UInt(22)));
    R1.Modify(A, [ioRead], Pointer(UInt(11)));
    N := R1.Wait(200, Ready);
    AssertEquals('rearmed first registration ready', 1, N);
    AssertTrue('first token', Ready[0].Token = Pointer(UInt(11)));
    R1.Remove(A);
    R1.Add(A, [ioRead], Pointer(UInt(33)));
    N := R1.Wait(200, Ready);
    AssertEquals('reused registration ready', 1, N);
    AssertTrue('new token on reuse', Ready[0].Token = Pointer(UInt(33)));
    R1.Remove(A);
    R2.Remove(C);
    AssertTrue('scheduler reactor retained', GetReactor() = Global);
  finally
    if R1 <> nil then R1.Free();
    if R2 <> nil then R2.Free();
    if A >= 0 then c_close_fd(A); if B >= 0 then c_close_fd(B);
    if C >= 0 then c_close_fd(C); if D >= 0 then c_close_fd(D);
  end;
end;

procedure TReactorTests.TestPrivatePendingWakeAndDeadline;
var
  R: TReactor;
  Ready: TReadyList;
  Start, Elapsed: Int64;
begin
  R := CreateOsReactor();
  try
  R.Wake();
  Start := MonotonicNowNs();
  AssertEquals('pending wake returns no tokens', 0, R.Wait(2000, Ready));
  Elapsed := MonotonicNowNs() - Start;
  AssertTrue('pending wake returned promptly', Elapsed < Int64(1000000000));
  Start := MonotonicNowNs();
  AssertEquals('deadline without events', 0, R.Wait(30, Ready));
  Elapsed := MonotonicNowNs() - Start;
  AssertTrue('deadline did not return immediately', Elapsed >= Int64(10000000));
  finally
    R.Free();
  end;
end;

var
  GPrivateWakeReactor: TReactor;
  GPrivateWakeStart: Int32;

procedure PrivateWakeThread(Arg: Pointer);
var I: Int;
begin
  while _AtomicAddInt32(@GPrivateWakeStart, 0) = 0 do ;
  for I := 1 to 100 do GPrivateWakeReactor.Wake();
end;

procedure TReactorTests.TestPrivateConcurrentWake;
var
  R: TReactor;
  Ready: TReadyList;
  Threads: array[0..3] of Int64;
  I, Started: Int;
  Start, Elapsed: Int64;
begin
  R := CreateOsReactor();
  Started := 0;
  try
    GPrivateWakeReactor := R;
    GPrivateWakeStart := 0;
    for I := 0 to 3 do
    begin
      AssertEquals('create wake thread', 0, pthread_create(@Threads[I], nil, Pointer(@PrivateWakeThread), nil));
      Started := Started + 1;
    end;
    _AtomicAddInt32(@GPrivateWakeStart, 1);
    Start := MonotonicNowNs();
    AssertEquals('concurrent wake yields no tokens', 0, R.Wait(2000, Ready));
    Elapsed := MonotonicNowNs() - Start;
    AssertTrue('concurrent wake returned promptly', Elapsed < Int64(1000000000));
  finally
    if _AtomicAddInt32(@GPrivateWakeStart, 0) = 0 then
      _AtomicAddInt32(@GPrivateWakeStart, 1);
    for I := 0 to Started - 1 do pthread_join(Threads[I], nil);
    GPrivateWakeReactor := nil;
    R.Free();
  end;
end;

function CountOpenDescriptors: Int;
{$IFDEF WINDOWS}
var Count: UInt32;
begin
  if ProcessHandleCount(CurrentProcessHandle(), Count) = 0 then
    raise Exception.Create('GetProcessHandleCount failed');
  Result := Count;
end;
{$ELSE}
var I: Int;
begin
  Result := 0;
  for I := 0 to 1023 do
    if c_fcntl_fd(Int32(I), 1) >= 0 then Result := Result + 1; { F_GETFD }
end;
{$ENDIF}

procedure TReactorTests.TestPrivateDescriptorCleanup;
var
  R: TReactor;
  I: Int;
  Before: Int;
begin
  R := CreateOsReactor();
  R.Free();
  Before := CountOpenDescriptors();
  for I := 1 to 100 do
  begin
    R := CreateOsReactor();
    R.Wake();
    R.Free();
  end;
  AssertEquals('private reactors close their descriptors', Before, CountOpenDescriptors());
end;

{$IFDEF TEST_KQUEUE}
function TestKqueue: Int32; external name 'kqueue';
function TestKevent(Kq: Int32; Changes: Pointer; NChanges: Int32;
  Events: Pointer; NEvents: Int32; Timeout: Pointer): Int32; external name 'kevent';

procedure TReactorTests.TestFailedAddDisarmsPartialKqueueRegistration;
type
  TChange = record
    Ident: UInt64;
    Filter: Int16;
    Flags: UInt16;
    FilterFlags: UInt32;
    Data: Int64;
    UserData: Pointer;
    { FreeBSD extends the Darwin layout by four words. Only one event is
      submitted, so both kernels receive their complete native prefix. }
    Ext: array[0..3] of UInt64;
  end;
var R: TReactor; Inner, A, B: Int; Rejected: Boolean;
    Ready: TReadyList; Change: TChange; Value: Byte;
begin
  Inner := TestKqueue();
  AssertTrue('inner kqueue created', Inner >= 0);
  R := CreateOsReactor();
  try
    AssertTrue('socket pair', MakePair(A, B));
    try
      { A kqueue supports its read filter but rejects its write filter. }
      Rejected := False;
      try R.Add(Inner, [ioRead, ioWrite], Pointer(UInt(17)))
      except on E: Exception do Rejected := True end;
      AssertTrue('second filter rejected', Rejected);
      AssertEquals('failed fd is uncounted', 0, R.FdCount());
      FillByte(Change, SizeOf(Change), 0);
      Change.Ident := UInt64(A);
      Change.Filter := -1; { EVFILT_READ }
      Change.Flags := 1;   { EV_ADD }
      AssertEquals('watch socket in nested queue', 0,
        TestKevent(Inner, @Change, 1, nil, 0, nil));
      Value := 1;
      AssertEquals('wake nested queue', Int64(1), c_write_fd(B, @Value, 1));
      AssertEquals('no stale token from failed Add', 0, R.Wait(25, Ready));
    finally
      c_close_fd(A); c_close_fd(B);
    end;
  finally
    R.Free(); c_close_fd(Inner);
  end;
end;
{$ENDIF}

{ --- Increment 2: scheduler <-> reactor integration -------------------------- }

var
  GIntLog: string;
  GRxA, GRxB: Int;      { socketpair for the integration test }

{ Fiber: register read interest on GRxA, park; on resume, read the byte. }
procedure ReaderFiber(AArg: Pointer);
var
  R: TReactor;
  RdOnly: TIoInterests;
  B: Byte;
begin
  GIntLog := GIntLog + 'R1 ';
  R := GetReactor();
  RdOnly := [ioRead];
  R.Add(GRxA, RdOnly, Pointer(CurrentFiberTask()));
  FiberParkCurrent();             { scheduler idle-parks in the reactor }
  GIntLog := GIntLog + 'R2 ';
  R.Remove(GRxA);
  B := 0;
  if c_read_fd(GRxA, @B, 1) = 1 then
    GIntLog := GIntLog + 'got' + IntToStr(Int32(B)) + ' ';
end;

{ Fiber: sleep briefly (so the reader parks first), then write the byte that
  makes GRxA readable, waking the reader through the reactor. }
procedure WriterFiber(AArg: Pointer);
var
  B: Byte;
begin
  FiberSleep(5);
  B := 42;
  c_write_fd(GRxB, @B, 1);
  GIntLog := GIntLog + 'W ';
end;

procedure TReactorSchedulerTests.TestFiberParksOnFdThenResumes;
var
  TR, TW: TFiberTask;
begin
  AssertTrue('socketpair', MakePair(GRxA, GRxB));
  GIntLog := '';
  TR := SpawnFiber(@ReaderFiber, nil);
  TW := SpawnFiber(@WriterFiber, nil);
  RunScheduler();
  { Reader started, parked; writer wrote; reader resumed via the reactor and
    read the byte. }
  AssertEquals('reader parked on fd and resumed on readiness',
    'R1 W R2 got42 ', GIntLog);
  AssertTrue('reader fiber done', TR.State = fsDone);
  AssertTrue('writer fiber done', TW.State = fsDone);
  ResetScheduler();
  c_close_fd(GRxA);
  c_close_fd(GRxB);
end;

var
  GCountReactor: TOsReactor;
  GCountFds: array[0..7] of Int;

procedure AddRemoveFiber(AArg: Pointer);
var
  I, Fd: Int;
begin
  Fd := GCountFds[Int(AArg)];
  for I := 1 to 5000 do
  begin
    GCountReactor.Add(Fd, [ioRead], Pointer(UInt(1)));
    GCountReactor.Remove(Fd);
  end;
end;

procedure TReactorTests.TestFdCount_ConcurrentAddRemove;
var
  I: Int;
begin
  for I := 0 to 3 do
    AssertTrue('socketpair', MakePair(GCountFds[I * 2], GCountFds[I * 2 + 1]));
  GCountReactor := NewReactor();
  for I := 0 to 7 do
    SpawnFiber(@AddRemoveFiber, Pointer(I));
  RunSchedulerMC(4);
  AssertEquals('every Add was matched by a Remove', 0, GCountReactor.FdCount());
  GCountReactor := nil;
  for I := 0 to 7 do
    c_close_fd(GCountFds[I]);
end;

procedure BusyUntilReadFiber(AArg: Pointer);
var
  Started: Int64;
  B: Byte;
begin
  FiberYield();                  { the reader parks }
  B := 42;
  c_write_fd(GRxB, @B, 1);
  Started := MonotonicNowNs();
  while (Pos('got42', GIntLog) < 0) and
        (MonotonicNowNs() - Started < Int64(2000000000)) do
    FiberYield();
  if Pos('got42', GIntLog) < 0 then
    GIntLog := GIntLog + 'starved ';
end;

procedure TReactorSchedulerTests.TestBusyFibersDoNotShutOutIo;
begin
  AssertTrue('socketpair', MakePair(GRxA, GRxB));
  GIntLog := '';
  SpawnFiber(@ReaderFiber, nil);
  SpawnFiber(@BusyUntilReadFiber, nil);
  RunScheduler();
  ResetScheduler();
  AssertEquals('single worker', 'R1 R2 got42 ', GIntLog);
  GIntLog := '';
  SpawnFiber(@ReaderFiber, nil);
  SpawnFiber(@BusyUntilReadFiber, nil);
  RunSchedulerMC(1);
  AssertEquals('multicore, one worker', 'R1 R2 got42 ', GIntLog);
  c_close_fd(GRxA);
  c_close_fd(GRxB);
end;

procedure TReactorSchedulerTests.TestSchedulerWithPrivateReactors;
var
  R1, R2: TReactor;
  A, B, C, D: Int;
  Byte1: Byte;
  Ready: TReadyList;
  TR, TW: TFiberTask;
begin
  A := -1; B := -1; C := -1; D := -1; GRxA := -1; GRxB := -1;
  R1 := nil; R2 := nil;
  try
    AssertTrue('scheduler socketpair', MakePair(GRxA, GRxB));
    AssertTrue('first private socketpair', MakePair(A, B));
    AssertTrue('second private socketpair', MakePair(C, D));
    R1 := CreateOsReactor();
    R2 := CreateOsReactor();
    R1.Add(A, [ioRead], Pointer(UInt(41)));
    R2.Add(C, [ioRead], Pointer(UInt(42)));
    Byte1 := 1;
    c_write_fd(B, @Byte1, 1);
    c_write_fd(D, @Byte1, 1);
    GIntLog := '';
    TR := SpawnFiber(@ReaderFiber, nil);
    TW := SpawnFiber(@WriterFiber, nil);
    RunScheduler();
    AssertTrue('scheduler reader completed', TR.State = fsDone);
    AssertTrue('scheduler writer completed', TW.State = fsDone);
    AssertEquals('first private reactor ready', 1, R1.Wait(200, Ready));
    AssertTrue('first private token', Ready[0].Token = Pointer(UInt(41)));
    AssertEquals('second private reactor ready', 1, R2.Wait(200, Ready));
    AssertTrue('second private token', Ready[0].Token = Pointer(UInt(42)));
    R1.Remove(A); R2.Remove(C);
  finally
    ResetScheduler();
    if R1 <> nil then R1.Free(); if R2 <> nil then R2.Free();
    if A >= 0 then c_close_fd(A); if B >= 0 then c_close_fd(B);
    if C >= 0 then c_close_fd(C); if D >= 0 then c_close_fd(D);
    if GRxA >= 0 then c_close_fd(GRxA); if GRxB >= 0 then c_close_fd(GRxB);
  end;
end;

{ --- first-use race ---------------------------------------------------------- }

const
  RACE_THREADS = 8;
  RACE_ROUNDS = 40;

var
  GRaceOrigFactory: TReactorFactory;
  GRaceCreated: Int32;          { atomic: factory calls }
  GRaceArrived: Int32;          { atomic: threads at the start gate }
  GRaceGo: Int32;               { atomic: gate open }
  GRaceSeen: array[0..RACE_THREADS - 1] of Pointer;

{ Wraps the real factory and widens the window between "nobody has a reactor"
  and "the reactor is published". }
function RaceCountingFactory: TReactor;
begin
  _AtomicAddInt32(@GRaceCreated, 1);
  { A short busy window; no OS call needed. }
  Result := GRaceOrigFactory();
end;

procedure RaceThread(Arg: Pointer);
var
  I, Spin: Int;
begin
  I := Int(Arg);
  _AtomicAddInt32(@GRaceArrived, 1);
  Spin := 0;
  while (_AtomicAddInt32(@GRaceGo, 0) = 0) and (Spin < 200000000) do
    Spin := Spin + 1;
  GRaceSeen[I] := Pointer(GetReactor());
end;

procedure TReactorInitRaceTests.TestConcurrentFirstUseCreatesOneReactor;
var
  Round, I: Int;
  Th: array[0..RACE_THREADS - 1] of Int64;
  Distinct: Boolean;
  Resettable: Boolean;
begin
  GRaceOrigFactory := GReactorFactory;
  AssertTrue('a reactor adapter is registered', GRaceOrigFactory <> nil);
  Resettable := True;
  for Round := 1 to RACE_ROUNDS do
  begin
    if not ReactorResetForTest() then
    begin
      Resettable := False;
      Break;
    end;
    GRaceCreated := 0;
    GRaceArrived := 0;
    GRaceGo := 0;
    GReactorFactory := @RaceCountingFactory;
    for I := 0 to RACE_THREADS - 1 do
    begin
      GRaceSeen[I] := nil;
      Th[I] := 0;
      pthread_create(@Th[I], nil, Pointer(@RaceThread), Pointer(I));
    end;
    while _AtomicAddInt32(@GRaceArrived, 0) < RACE_THREADS do
      ;
    _AtomicAddInt32(@GRaceGo, 1);
    for I := 0 to RACE_THREADS - 1 do
      pthread_join(Th[I], nil);
    GReactorFactory := GRaceOrigFactory;
    AssertEquals('exactly one reactor created in round ' + IntToStr(Round),
      1, _AtomicAddInt32(@GRaceCreated, 0));
    Distinct := False;
    for I := 0 to RACE_THREADS - 1 do
      if (GRaceSeen[I] = nil) or (GRaceSeen[I] <> GRaceSeen[0]) then
        Distinct := True;
    AssertFalse('every thread got the same reactor in round ' + IntToStr(Round),
      Distinct);
  end;
  GReactorFactory := GRaceOrigFactory;
  AssertTrue('the reactor was resettable (no stray fds registered)', Resettable);
end;

initialization
  RegisterTest(TReactorInitRaceTests);
  RegisterTest(TReactorTests);
  RegisterTest(TReactorSchedulerTests);

end.
