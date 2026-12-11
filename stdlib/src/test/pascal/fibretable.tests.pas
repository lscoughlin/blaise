{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ Tests for the published fibre table and per-thread table
  (runtime.fibretable; docs/runtime-abi.adoc, "The fibre table and the
  per-thread table", "The switch protocol", "The context-switch frame shape").

  The reader here is deliberately independent of the writer's record types: it
  reads the two tables with plain memory reads at the byte offsets the ABI
  document fixes, as pdr does from outside the process.  (The writer's own
  records are only used to check their SizeOf.)  A mismatch between this
  reader and pdr's TFibreTableReader means one of the two is wrong.

  Facts about fibres are read inside fibres (an assertion that fails inside a
  fibre only fails the fibre), recorded in globals and asserted by the test
  body after the scheduler has returned.

  NATIVE BACKEND ONLY (inline-asm fibre switch, pthreads).
  Self-registers via the initialization section. }

unit FibreTable.Tests;

interface

uses
  blaise.testing;

type
  TFibreTableTests = class(TTestCase)
  published
    procedure TestRecordLayouts;
    procedure TestHeaders;
    procedure TestSwitchLeafExportedAsFiberSwap;
    procedure TestUnstartedFibreIsReadyWithTrampolineFrame;
    procedure TestParkedFibresReadBack;
    procedure TestMainThreadRootAndThreadTable;
    procedure TestCancelPendingMirror;
    procedure TestFinishedFibresLeaveTheTable;
    procedure TestMigrationVisibleAcrossWorkers;
    procedure TestMainThreadHasExactlyOneRootEntry;
    procedure TestRawPthreadRootPublishedWhileAlive;
    procedure TestTThreadRootPublishedWhileAlive;
    procedure TestDetachThenReattachGivesNewEntry;
    procedure TestSchedulerInSubmissionContextKeepsRootEntry;
  end;

implementation

uses
  SysUtils, Classes, runtime.atomic, runtime.context, runtime.fibretable,
  runtime.thread, async.fibers.context, async.fibers;

type
  PU64 = ^UInt64;
  PU32 = ^UInt32;
  PPtr = ^Pointer;
  PByteTt = ^UInt8;

procedure TlsTemplateProbe(out AImage: Pointer; out AFileSz, AMemSz,
  AAlign: Int64); external name '_TlsTemplate';

var
  GFail: string;

procedure Chk(ACond: Boolean; const AMsg: string);
begin
  if (not ACond) and (GFail = '') then
    GFail := AMsg;
end;

{ --- the in-process reader: plain reads at the ABI's offsets --------------- }

function RdU64(A: Pointer): UInt64;
begin
  Result := PU64(A)^;
end;

function RdU32(A: Pointer): UInt32;
begin
  Result := PU32(A)^;
end;

function RdPtr(A: Pointer): Pointer;
begin
  Result := PPtr(A)^;
end;

function OffP(A: Pointer; AOff: Int64): Pointer;
begin
  Result := Pointer(A + AOff);
end;

function FtHdr: Pointer;
begin
  Result := Pointer(@g_fibre_table);
end;

function TtHdr: Pointer;
begin
  Result := Pointer(@g_thread_table);
end;

function FtCount: Int64;
begin
  Result := Int64(RdU64(OffP(FtHdr(), 24)));
end;

function FtEntries: Pointer;
begin
  Result := RdPtr(OffP(FtHdr(), 40));
end;

function FtEntrySize: Int64;
begin
  Result := Int64(RdU32(OffP(FtHdr(), 16)));
end;

{ The entry of the fibre (or root) whose id is AId; nil if there is none. }
function FtFind(AId: UInt64): Pointer;
var
  I: Int64;
  E: Pointer;
begin
  Result := nil;
  if AId = 0 then Exit;
  I := 0;
  while I < FtCount() do
  begin
    E := OffP(FtEntries(), I * FtEntrySize());
    if (RdU32(OffP(E, 16)) <> 0) and (RdU64(OffP(E, 8)) = AId) then
      Exit(E);
    I := I + 1;
  end;
end;

{ The thread-table entry of OS thread ATid; nil if there is none. }
function TtFind(ATid: UInt64): Pointer;
var
  I, N, Sz: Int64;
  Base, E: Pointer;
begin
  Result := nil;
  N := Int64(RdU64(OffP(TtHdr(), 24)));
  Sz := Int64(RdU32(OffP(TtHdr(), 16)));
  Base := RdPtr(OffP(TtHdr(), 40));
  I := 0;
  while I < N do
  begin
    E := OffP(Base, I * Sz);
    if RdU64(E) = ATid then
      Exit(E);
    I := I + 1;
  end;
end;

{ Entry fields by offset. }
function EGen(E: Pointer): UInt64;
begin
  Result := RdU64(OffP(E, 0));
end;

function EId(E: Pointer): UInt64;
begin
  Result := RdU64(OffP(E, 8));
end;

function EState(E: Pointer): UInt32;
begin
  Result := RdU32(OffP(E, 16));
end;

function EFlags(E: Pointer): UInt32;
begin
  Result := RdU32(OffP(E, 20));
end;

function ESavedSP(E: Pointer): Pointer;
begin
  Result := RdPtr(OffP(E, 24));
end;

function ESavedPC(E: Pointer): Pointer;
begin
  Result := RdPtr(OffP(E, 32));
end;

function ESavedFP(E: Pointer): Pointer;
begin
  Result := RdPtr(OffP(E, 40));
end;

function ECur(E: Pointer): UInt64;
begin
  Result := RdU64(OffP(E, 48));
end;

function ELast(E: Pointer): UInt64;
begin
  Result := RdU64(OffP(E, 56));
end;

function ESwitches(E: Pointer): UInt64;
begin
  Result := RdU64(OffP(E, 64));
end;

function ESlotBlock(E: Pointer): Pointer;
begin
  Result := RdPtr(OffP(E, 72));
end;

function ESlotSize(E: Pointer): Int64;
begin
  Result := Int64(RdU64(OffP(E, 80)));
end;

function EBound(E: Pointer): UInt64;
begin
  Result := RdU64(OffP(E, 88));
end;

function EStackBase(E: Pointer): Pointer;
begin
  Result := RdPtr(OffP(E, 96));
end;

function EStackSize(E: Pointer): Int64;
begin
  Result := Int64(RdU64(OffP(E, 104)));
end;

function EContext(E: Pointer): Pointer;
begin
  Result := RdPtr(OffP(E, 120));
end;

{ The saved FP and resume address in the frame at S (the ABI's frame shape). }
function FrameFP(S: Pointer): Pointer;
begin
{$IFDEF CPUARM64}
  Result := RdPtr(OffP(S, 80));
{$ELSE}
  Result := RdPtr(OffP(S, 40));
{$ENDIF}
end;

function FramePC(S: Pointer): Pointer;
begin
{$IFDEF CPUARM64}
  Result := RdPtr(OffP(S, 88));
{$ELSE}
  Result := RdPtr(OffP(S, 48));
{$ENDIF}
end;

{ Walk the frame-pointer chain of a parked fibre from (SavedPC, SavedFP), as
  pdr does: [fp] = previous fp, [fp+8] = return address; stop at fp 0, a zero
  return address or a frame outside the fibre's stack.  Returns the last
  non-zero code address reached and the number of frames. }
function WalkChain(AEntry: Pointer; out AFrames: Int): Pointer;
var
  FP, RA, Last, Lo, Hi: Pointer;
  Guard: Int;
begin
  Last := ESavedPC(AEntry);
  AFrames := 1;
  FP := ESavedFP(AEntry);
  Lo := EStackBase(AEntry);
  Hi := Pointer(EStackBase(AEntry) + EStackSize(AEntry));
  Guard := 0;
  while (FP <> nil) and (UInt(FP) >= UInt(Lo)) and (UInt(FP) < UInt(Hi))
        and (Guard < 10000) do
  begin
    RA := RdPtr(OffP(FP, 8));
    if RA = nil then Break;
    Last := RA;
    AFrames := AFrames + 1;
    FP := RdPtr(FP);
    Guard := Guard + 1;
  end;
  Result := Last;
end;

function InTrampoline(AAddr: Pointer): Boolean;
var
  D: Int64;
begin
  D := Int64(UInt(AAddr)) - Int64(UInt(FiberTrampolineAddr()));
  Result := (D >= 0) and (D < 1024);
end;

{ --- layout and headers ---------------------------------------------------- }

procedure TFibreTableTests.TestRecordLayouts;
var
  E: TFibreEntry;
  T: TThreadEntry;
  H: TFibreTableHeader;
  C: TSlotContext;
begin
  AssertEquals('header size', 64, SizeOf(TFibreTableHeader));
  AssertEquals('entry size', 128, SizeOf(TFibreEntry));
  AssertEquals('thread entry size', 32, SizeOf(TThreadEntry));
  AssertEquals('Entries at 40', 40, Int64(UInt(@H.Entries)) - Int64(UInt(@H)));
  AssertEquals('TlsTemplateAddr at 56', 56,
    Int64(UInt(@H.TlsTemplateAddr)) - Int64(UInt(@H)));
  AssertEquals('State at 16', 16, Int64(UInt(@E.State)) - Int64(UInt(@E)));
  AssertEquals('SavedSP at 24', 24, Int64(UInt(@E.SavedSP)) - Int64(UInt(@E)));
  AssertEquals('CurOsThread at 48', 48,
    Int64(UInt(@E.CurOsThread)) - Int64(UInt(@E)));
  AssertEquals('SlotBlock at 72', 72,
    Int64(UInt(@E.SlotBlock)) - Int64(UInt(@E)));
  AssertEquals('StackBase at 96', 96,
    Int64(UInt(@E.StackBase)) - Int64(UInt(@E)));
  AssertEquals('Context at 120', 120,
    Int64(UInt(@E.Context)) - Int64(UInt(@E)));
  AssertEquals('ActiveCtx at 8', 8, Int64(UInt(@T.ActiveCtx)) - Int64(UInt(@T)));
  AssertEquals('RootCtx at 16', 16, Int64(UInt(@T.RootCtx)) - Int64(UInt(@T)));
  AssertEquals('Flags at 24', 24, Int64(UInt(@T.Flags)) - Int64(UInt(@T)));
  AssertEquals('context SlotBlock at 8', 8,
    Int64(UInt(@C.SlotBlock)) - Int64(UInt(@C)));
  AssertEquals('context Entry at 40', 40,
    Int64(UInt(@C.Entry)) - Int64(UInt(@C)));
end;

function MagicIs(A: Pointer; const AExpected: string): Boolean;
var
  I: Int;
begin
  Result := True;
  for I := 0 to 7 do
    if PByteTt(A + I)^ <> Ord(AExpected[I]) then
      Result := False;
end;

procedure TFibreTableTests.TestHeaders;
var
  Img: Pointer;
  FileSz, MemSz, Align: Int64;
begin
  AssertTrue('fibre magic BLFIBTBL', MagicIs(FtHdr(), 'BLFIBTBL'));
  AssertEquals('fibre version', 1, Int64(RdU32(OffP(FtHdr(), 8))));
  AssertEquals('header size', 64, Int64(RdU32(OffP(FtHdr(), 12))));
  AssertEquals('entry size', 128, Int64(RdU32(OffP(FtHdr(), 16))));
  AssertEquals('context version', 1, Int64(RdU32(OffP(FtHdr(), 20))));
  AssertTrue('capacity published', Int64(RdU64(OffP(FtHdr(), 32))) > 0);
  AssertTrue('entries published', FtEntries() <> nil);
  AssertTrue('count within capacity',
    FtCount() <= Int64(RdU64(OffP(FtHdr(), 32))));

  AssertTrue('thread magic BLTHRTBL', MagicIs(TtHdr(), 'BLTHRTBL'));
  AssertEquals('thread version', 1, Int64(RdU32(OffP(TtHdr(), 8))));
  AssertEquals('thread header size', 64, Int64(RdU32(OffP(TtHdr(), 12))));
  AssertEquals('thread entry size', 32, Int64(RdU32(OffP(TtHdr(), 16))));
  AssertTrue('thread entries published', RdPtr(OffP(TtHdr(), 40)) <> nil);

  { TlsTemplateAddr is the run-time address of the TLS template, 0 if the
    program has no threadvar: it must agree with the layout seam. }
  Img := nil;
  FileSz := 0;
  MemSz := 0;
  Align := 1;
  TlsTemplateProbe(Img, FileSz, MemSz, Align);
  if MemSz = 0 then
    AssertTrue('no threadvar: TlsTemplateAddr 0',
      RdPtr(OffP(FtHdr(), 56)) = nil)
  else
    AssertTrue('TlsTemplateAddr is the template address',
      RdPtr(OffP(FtHdr(), 56)) = Img);
end;

{ --- the exported switch leaf ---------------------------------------------- }

procedure FiberSwapSymbol; external name '_FiberSwap';

procedure TFibreTableTests.TestSwitchLeafExportedAsFiberSwap;
var
  P: PByteTt;
begin
  P := PByteTt(Pointer(@FiberSwapSymbol));
  AssertTrue('_FiberSwap resolves', P <> nil);
{$IFDEF CPUARM64}
  { sub sp, sp, #160 = D10283FF (little-endian bytes FF 83 02 D1) }
  AssertEquals('first instruction: sub sp, sp, #160 (FF)', $FF, Int64(P^));
  AssertEquals('first instruction (83)', $83, Int64(PByteTt(Pointer(P) + 1)^));
  AssertEquals('first instruction (02)', $02, Int64(PByteTt(Pointer(P) + 2)^));
  AssertEquals('first instruction (D1)', $D1, Int64(PByteTt(Pointer(P) + 3)^));
{$ELSE}
  AssertEquals('first instruction: pushq %rbp', $55, Int64(P^));
{$ENDIF}
end;

{ --- an unstarted fibre ---------------------------------------------------- }

procedure NoopFibre(Arg: Pointer);
begin
end;

procedure TFibreTableTests.TestUnstartedFibreIsReadyWithTrampolineFrame;
var
  T: TFiberTask;
  Fib: PFiber;
  Ctx: PSlotContext;
  E: Pointer;
  Frames: Int;
  Last: Pointer;
begin
  T := SpawnFiber(@NoopFibre, nil, 0);
  Fib := T.Fib;
  Ctx := PSlotContext(Fib^.Ctx.SlotCtx);
  E := FtFind(Ctx^.Id);
  AssertTrue('the new fibre has an entry', E <> nil);
  AssertEquals('entry id equals context id', Int64(Ctx^.Id), Int64(EId(E)));
  AssertEquals('state Ready', 1, Int64(EState(E)));
  AssertEquals('Gen even', 0, Int64(EGen(E) and 1));
  AssertEquals('no flags', 0, Int64(EFlags(E)));
  AssertTrue('saved SP is the synthetic frame', ESavedSP(E) = Fib^.Ctx.SP);
  AssertTrue('saved FP is zero (ends the chain)', ESavedFP(E) = nil);
  AssertTrue('saved PC is the trampoline',
    ESavedPC(E) = FiberTrampolineAddr());
  AssertTrue('saved frame agrees with the frame bytes',
    (FrameFP(ESavedSP(E)) = ESavedFP(E)) and
    (FramePC(ESavedSP(E)) = ESavedPC(E)));
  AssertEquals('never resumed', 0, Int64(ESwitches(E)));
  AssertEquals('never ran: last thread 0', 0, Int64(ELast(E)));
  AssertEquals('not running: current thread 0', 0, Int64(ECur(E)));
  AssertEquals('no bound thread', 0, Int64(EBound(E)));
  AssertTrue('slot block from the context',
    ESlotBlock(E) = Ctx^.SlotBlock);
  AssertEquals('slot size from the context', Int64(Ctx^.SlotSize),
    ESlotSize(E));
  AssertTrue('stack base', EStackBase(E) = Fib^.StackBase);
  AssertEquals('stack size', Fib^.StackTotal, EStackSize(E));
  AssertTrue('context pointer', EContext(E) = Pointer(Ctx));
  AssertTrue('context points back to the entry', Ctx^.Entry = E);
  Last := WalkChain(E, Frames);
  AssertEquals('the walk shows one frame', 1, Frames);
  AssertTrue('and it is the trampoline', InTrampoline(Last));
  RunScheduler();
  ResetScheduler();
  AssertEquals('nothing live', 0, SchedulerLiveCount());
end;

{ --- parked fibres read back ----------------------------------------------- }

var
  GPk: array[0..3] of TFiberTask;   { sleeper, sleeper, blocked, yielding }
  GPkStop: Boolean;

procedure SleeperFibre(Arg: Pointer);
begin
  FiberSleep(60000);
end;

procedure ParkerFibre(Arg: Pointer);
begin
  FiberParkCurrent();
end;

procedure YielderFibre(Arg: Pointer);
begin
  while not GPkStop do
    FiberYield();
end;

procedure CheckParked(ATask: TFiberTask; AState: UInt32; const ALabel: string);
var
  Fib: PFiber;
  Ctx: PSlotContext;
  E: Pointer;
  Frames: Int;
  Last: Pointer;
begin
  Fib := ATask.Fib;
  Ctx := PSlotContext(Fib^.Ctx.SlotCtx);
  E := FtFind(Ctx^.Id);
  Chk(E <> nil, ALabel + ': no entry');
  if E = nil then Exit;
  Chk(EState(E) = AState, ALabel + ': state ' + IntToStr(Int64(EState(E))) +
    ' expected ' + IntToStr(Int64(AState)));
  Chk((EGen(E) and 1) = 0, ALabel + ': Gen odd while parked');
  Chk(ESavedSP(E) = Fib^.Ctx.SP, ALabel + ': SavedSP is not the fibre''s SP');
  Chk(ESavedFP(E) = FrameFP(Fib^.Ctx.SP), ALabel + ': SavedFP');
  Chk(ESavedPC(E) = FramePC(Fib^.Ctx.SP), ALabel + ': SavedPC');
  Chk(ESavedPC(E) <> nil, ALabel + ': SavedPC is nil');
  Chk(ESavedFP(E) <> nil, ALabel + ': SavedFP is nil for a fibre that ran');
  Chk(ECur(E) = 0, ALabel + ': CurOsThread not 0');
  Chk(ELast(E) = FibreOsThreadId(), ALabel + ': LastOsThread');
  Chk(ESwitches(E) >= 1, ALabel + ': SwitchCount');
  Chk(ESlotBlock(E) = Ctx^.SlotBlock, ALabel + ': slot block');
  Chk(ESlotSize(E) = Ctx^.SlotSize, ALabel + ': slot size');
  Chk(EStackBase(E) = Fib^.StackBase, ALabel + ': stack base');
  Chk(EStackSize(E) = Fib^.StackTotal, ALabel + ': stack size');
  Chk(EContext(E) = Pointer(Ctx), ALabel + ': context');
  Chk(Ctx^.Entry = E, ALabel + ': context entry link');
  Chk((EFlags(E) and 4) = 0, ALabel + ': cancel flag set before any cancel');
  Last := WalkChain(E, Frames);
  Chk(Frames >= 3, ALabel + ': chain too short (' + IntToStr(Frames) + ')');
  Chk(InTrampoline(Last), ALabel + ': chain does not end at the trampoline');
end;

procedure PkChecker(Arg: Pointer);
var
  Me: Pointer;
  Ctx: PSlotContext;
  I: Int;
begin
  FiberSleep(30);
  CheckParked(GPk[0], 3, 'sleeper 0');
  CheckParked(GPk[1], 3, 'sleeper 1');
  CheckParked(GPk[2], 4, 'blocked');
  CheckParked(GPk[3], 1, 'ready');
  { the running fibre's own entry }
  Ctx := PSlotContext(CurrentFiber()^.Ctx.SlotCtx);
  Me := FtFind(Ctx^.Id);
  Chk(Me <> nil, 'checker: no entry');
  if Me <> nil then
  begin
    Chk(EState(Me) = 2, 'checker: state Running');
    Chk(ECur(Me) = FibreOsThreadId(), 'checker: CurOsThread');
    Chk((EGen(Me) and 1) = 0, 'checker: Gen even while running');
  end;
  GPkStop := True;
  FiberResume(GPk[2]);
  for I := 0 to 1 do
    FiberCancel(GPk[I]);
end;

procedure TFibreTableTests.TestParkedFibresReadBack;
begin
  GFail := '';
  GPkStop := False;
  GPk[0] := SpawnFiber(@SleeperFibre, nil, 0);
  GPk[1] := SpawnFiber(@SleeperFibre, nil, 0);
  GPk[2] := SpawnFiber(@ParkerFibre, nil, 0);
  GPk[3] := SpawnFiber(@YielderFibre, nil, 0);
  SpawnFiber(@PkChecker, nil, 0);
  RunScheduler();
  ResetScheduler();
  AssertEquals('first failure', '', GFail);
  AssertEquals('nothing live', 0, SchedulerLiveCount());
end;

{ --- roots and the thread table -------------------------------------------- }

procedure RootChecker(Arg: Pointer);
var
  Root, Active: PSlotContext;
  RE, TE, FE: Pointer;
  Tid: UInt64;
begin
  Tid := FibreOsThreadId();
  Root := CtxRoot();
  Active := CtxActive();
  Chk(Root <> nil, 'no root context on the main thread');
  if Root = nil then Exit;
  Chk(Active <> Root, 'the running fibre has its own context');
  RE := FtFind(Root^.Id);
  Chk(RE <> nil, 'the main thread root is not in the fibre table');
  if RE <> nil then
  begin
    Chk((EFlags(RE) and 1) = 1, 'root flag');
    Chk(EState(RE) = 8, 'root state Switched (a fibre runs on its thread)');
    Chk((EGen(RE) and 1) = 0, 'root Gen even');
    Chk(EContext(RE) = Pointer(Root), 'root context pointer');
    Chk(Root^.Entry = RE, 'root context links back to its entry');
    Chk(EStackBase(RE) = nil, 'root has no stack range');
    Chk(EStackSize(RE) = 0, 'root has no stack size');
    Chk(ESlotBlock(RE) = Root^.SlotBlock, 'root slot block');
    Chk(ELast(RE) = Tid, 'root last thread');
    Chk(ECur(RE) = 0, 'a switched-out root is not current on any thread');
    Chk(ESavedPC(RE) <> nil, 'root saved PC (valid while Switched)');
  end;
  TE := TtFind(Tid);
  Chk(TE <> nil, 'the main thread is not in the thread table');
  if TE <> nil then
  begin
    Chk(RdPtr(OffP(TE, 8)) = Pointer(Active),
      'thread table ActiveCtx is the running fibre''s context');
    Chk(RdPtr(OffP(TE, 16)) = Pointer(Root), 'thread table RootCtx');
  end;
  FE := FtFind(Active^.Id);
  Chk(FE <> nil, 'the running fibre has an entry');
  if FE <> nil then
    Chk(ECur(FE) = Tid, 'running fibre CurOsThread');
end;

procedure TFibreTableTests.TestMainThreadRootAndThreadTable;
var
  Tid: UInt64;
  TE, RE: Pointer;
begin
  GFail := '';
  SpawnFiber(@RootChecker, nil, 0);
  RunScheduler();
  ResetScheduler();
  AssertEquals('first failure', '', GFail);
  { Back on the main thread's own stack: the root is the active context and
    its entry is Running on this thread. }
  Tid := FibreOsThreadId();
  TE := TtFind(Tid);
  AssertTrue('main thread in the thread table', TE <> nil);
  AssertTrue('ActiveCtx is the root again',
    RdPtr(OffP(TE, 8)) = Pointer(CtxActive()));
  RE := FtFind(CtxRoot()^.Id);
  AssertTrue('root entry present', RE <> nil);
  AssertEquals('root running again', 2, Int64(EState(RE)));
  AssertEquals('root current thread', Int64(Tid), Int64(ECur(RE)));
  AssertEquals('root Gen even', 0, Int64(EGen(RE) and 1));
end;

{ --- the cancelled-pending flag -------------------------------------------- }

var
  GCvTask: TFiberTask;
  GCvAfterCancel: UInt32;
  GCvInHandler: UInt32;
  GCvEntry: Pointer;
  GCvRaised: Boolean;

procedure CvVictim(Arg: Pointer);
begin
  try
    FiberSleep(60000);
  except
    on E: EFiberCancelled do
    begin
      GCvRaised := True;
      GCvInHandler := EFlags(GCvEntry);
    end;
  end;
end;

procedure CvCanceller(Arg: Pointer);
begin
  FiberSleep(20);
  GCvEntry := GCvTask.TabEntry;
  FiberCancel(GCvTask);
  GCvAfterCancel := EFlags(GCvEntry);
end;

procedure TFibreTableTests.TestCancelPendingMirror;
begin
  GCvRaised := False;
  GCvAfterCancel := 0;
  GCvInHandler := 99;
  GCvEntry := nil;
  GCvTask := SpawnFiber(@CvVictim, nil, 0);
  SpawnFiber(@CvCanceller, nil, 0);
  RunScheduler();
  ResetScheduler();
  AssertTrue('the victim was cancelled', GCvRaised);
  AssertEquals('cancel-pending set once cancellation is requested', 4,
    Int64(GCvAfterCancel and 4));
  AssertEquals('cancel-pending cleared once EFiberCancelled is delivered', 0,
    Int64(GCvInHandler and 4));
end;

{ --- entries are released --------------------------------------------------- }

var
  GFnEntries: array[0..7] of Pointer;
  GFnIds: array[0..7] of UInt64;

procedure TFibreTableTests.TestFinishedFibresLeaveTheTable;
var
  I: Int;
  T: TFiberTask;
begin
  for I := 0 to 7 do
  begin
    T := SpawnFiber(@NoopFibre, nil, 0);
    GFnEntries[I] := T.TabEntry;
    GFnIds[I] := EId(T.TabEntry);
    AssertTrue('entry while live', FtFind(GFnIds[I]) = GFnEntries[I]);
  end;
  RunScheduler();
  ResetScheduler();
  for I := 0 to 7 do
  begin
    AssertEquals('state Free after the fibre is freed', 0,
      Int64(EState(GFnEntries[I])));
    AssertTrue('no entry carries the finished id', FtFind(GFnIds[I]) = nil);
  end;
end;

{ --- migration across workers ---------------------------------------------- }

const
  MIG_FIBRES = 48;
  MIG_ROUNDS = 400;

var
  GMigFirst: array[0..47] of UInt64;
  GMigMoved: array[0..47] of Int32;
  GMigErrors: Int32;
  GMigLastErr: Int32;
  GMigPoolFlag: Int32;

procedure MigErr(ACode: Int32);
begin
  _AtomicAddInt32(@GMigErrors, 1);
  GMigLastErr := ACode;
end;

procedure MigWorker(Arg: Pointer);
var
  Idx, I: Int;
  E, TE: Pointer;
  Tid, Sc, PrevSc: UInt64;
  Spin: Int;
begin
  Idx := Int(Arg);
  PrevSc := 0;
  for I := 1 to MIG_ROUNDS do
  begin
    Tid := FibreOsThreadId();
    E := Pointer(CurrentFiber()^.TabEntry);
    if E = nil then
      MigErr(1)
    else
    begin
      if EState(E) <> 2 then MigErr(2);
      if ECur(E) <> Tid then MigErr(3);
      if ELast(E) <> Tid then MigErr(4);
      if (EGen(E) and 1) <> 0 then MigErr(5);
      Sc := ESwitches(E);
      if Sc <= PrevSc then MigErr(6);
      PrevSc := Sc;
    end;
    if GMigFirst[Idx] = 0 then
      GMigFirst[Idx] := Tid
    else if GMigFirst[Idx] <> Tid then
      GMigMoved[Idx] := 1;
    if I = 1 then
    begin
      TE := TtFind(Tid);
      if TE = nil then
        MigErr(7)
      else if (RdU32(OffP(TE, 24)) and 1) <> 0 then
        _AtomicAddInt32(@GMigPoolFlag, 1);
    end;
    { a little work so the workers overlap }
    Spin := 0;
    while Spin < 200 do
      Spin := Spin + 1;
    FiberYield();
  end;
end;

procedure TFibreTableTests.TestMigrationVisibleAcrossWorkers;
var
  I, Moved, Bad: Int;
  E: Pointer;
  N: Int64;
begin
  { A task list left by an earlier single-worker run would be migrated into
    this multicore batch; start clean. }
  ResetScheduler();
  GMigErrors := 0;
  GMigLastErr := 0;
  GMigPoolFlag := 0;
  for I := 0 to MIG_FIBRES - 1 do
  begin
    GMigFirst[I] := 0;
    GMigMoved[I] := 0;
  end;
  for I := 0 to MIG_FIBRES - 1 do
    SpawnFiber(@MigWorker, Pointer(I), 0);
  RunSchedulerMC(4);
  AssertEquals('every fibre ran to the end',  0, SchedulerLiveCount());
  AssertEquals('no table inconsistency seen while running (last code ' +
    IntToStr(GMigLastErr) + ')', 0, GMigErrors);
  AssertTrue('worker threads carry the PoolWorker flag', GMigPoolFlag > 0);
  Moved := 0;
  for I := 0 to MIG_FIBRES - 1 do
    Moved := Moved + GMigMoved[I];
  AssertTrue('no fibre migrated to another worker: the table cannot show a ' +
    'migration (CurOsThread never changed across resumes)', Moved > 0);
  { Quiescent: no entry is left mid-transition. }
  Bad := 0;
  N := FtCount();
  I := 0;
  while I < N do
  begin
    E := OffP(FtEntries(), Int64(I) * FtEntrySize());
    if (EState(E) <> 0) and ((EGen(E) and 1) <> 0) then
      Bad := Bad + 1;
    I := I + 1;
  end;
  AssertEquals('no entry with an odd Gen at rest', 0, Bad);
end;

procedure ChkM(const AMsg: string; ACond: Boolean);
begin
  Chk(ACond, AMsg);
end;

{ --- lazily attached roots -------------------------------------------------- }

type
  PRtI32 = ^Int32;

const
  RT_WAIT_STEPS = 500;      { x 10 ms: every wait is bounded at 5 s }

var
  GRtPhase: Int32;          { worker: 1 = attached and published, 2 = detached }
  GRtGo: Int32;             { main: 1 = continue past attach, 2 = reattach }
  GRtTid: UInt64;
  GRtId1: UInt64;
  GRtId2: UInt64;
  GRtDetach: Int32;         { 1 = the worker detaches in between }

{ Wait (bounded) until the variable reaches AWant. }
function RtWaitFor(APtr: PRtI32; AWant: Int32): Boolean;
var
  N: Int;
begin
  N := 0;
  while (APtr^ < AWant) and (N < RT_WAIT_STEPS) do
  begin
    Sleep(10);
    N := N + 1;
  end;
  Result := APtr^ >= AWant;
end;

function RtCountRootsOf(AId: UInt64): Int;
var
  I: Int64;
  E: Pointer;
begin
  Result := 0;
  I := 0;
  while I < FtCount() do
  begin
    E := OffP(FtEntries(), I * FtEntrySize());
    if (EState(E) <> 0) and (EId(E) = AId) then
      Result := Result + 1;
    I := I + 1;
  end;
end;

function RtCountThread(ATid: UInt64): Int;
var
  I, N, Sz: Int64;
  Base: Pointer;
begin
  Result := 0;
  N := Int64(RdU64(OffP(TtHdr(), 24)));
  Sz := Int64(RdU32(OffP(TtHdr(), 16)));
  Base := RdPtr(OffP(TtHdr(), 40));
  I := 0;
  while I < N do
  begin
    if RdU64(OffP(Base, I * Sz)) = ATid then
      Result := Result + 1;
    I := I + 1;
  end;
end;

{ The worker body, run by a raw pthread and by a TThread: attach a root by
  using a context, record what this thread is, wait (bounded) for the main
  thread to look, then optionally detach, re-attach and wait again. }
procedure RtWorkerBody;
var
  C: PSlotContext;
begin
  C := CtxCurrent();
  GRtTid := FibreOsThreadId();
  GRtId1 := C^.Id;
  _AtomicAddInt32(@GRtPhase, 1);
  RtWaitFor(@GRtGo, 1);
  if GRtDetach <> 0 then
  begin
    _CtxDetachCurrentThread();
    _AtomicAddInt32(@GRtPhase, 1);
    RtWaitFor(@GRtGo, 2);
    C := CtxCurrent();
    GRtId2 := C^.Id;
    _AtomicAddInt32(@GRtPhase, 1);
    RtWaitFor(@GRtGo, 3);
  end;
end;

procedure RtRawThread(AArg: Pointer);
begin
  RtWorkerBody();
end;

type
  TRtThread = class(TThread)
  protected
    procedure Execute; override;
  end;

procedure TRtThread.Execute;
begin
  RtWorkerBody();
end;

procedure RtReset(ADetach: Int32);
begin
  GFail := '';
  GRtPhase := 0;
  GRtGo := 0;
  GRtTid := 0;
  GRtId1 := 0;
  GRtId2 := 0;
  GRtDetach := ADetach;
end;

{ Assert that root AId of thread ATid is published, as a root, and quiet. }
procedure RtCheckPublished(AId, ATid: UInt64; const ALabel: string);
var
  E, TE: Pointer;
begin
  E := FtFind(AId);
  ChkM(ALabel + ': root in the fibre table', E <> nil);
  if E <> nil then
  begin
    Chk((1) = (Int64(EFlags(E) and 1)), ALabel + ': root flag');
    Chk((0) = (Int64(EGen(E) and 1)), ALabel + ': Gen even');
    Chk((2) = (Int64(EState(E))), ALabel + ': running');
    Chk((Int64(ATid)) = (Int64(ECur(E))), ALabel + ': current thread');
  end;
  TE := TtFind(ATid);
  ChkM(ALabel + ': thread in the thread table', TE <> nil);
  if TE <> nil then
  begin
    ChkM(ALabel + ': RootCtx is the root',
      (E <> nil) and (RdPtr(OffP(TE, 16)) = EContext(E)));
    ChkM(ALabel + ': ActiveCtx is the root',
      RdPtr(OffP(TE, 8)) = RdPtr(OffP(TE, 16)));
  end;
end;

procedure RtCheckGone(AId, ATid: UInt64; const ALabel: string);
var
  N: Int;
begin
  { A thread's exit handlers may still be running when WaitFor returns. }
  N := 0;
  while ((RtCountRootsOf(AId) <> 0) or (RtCountThread(ATid) <> 0)) and
        (N < RT_WAIT_STEPS) do
  begin
    Sleep(10);
    N := N + 1;
  end;
  Chk((0) = (Int64(RtCountRootsOf(AId))), ALabel + ': root left the fibre table');
  Chk((0) = (Int64(RtCountThread(ATid))), ALabel + ': thread left the thread table');
end;

procedure RtCheckAllEven;
var
  I: Int64;
  E: Pointer;
  Bad: Int;
begin
  Bad := 0;
  I := 0;
  while I < FtCount() do
  begin
    E := OffP(FtEntries(), I * FtEntrySize());
    if (EState(E) <> 0) and ((EGen(E) and 1) <> 0) then
      Bad := Bad + 1;
    I := I + 1;
  end;
  Chk((0) = (Int64(Bad)), 'no entry with an odd Gen at rest');
end;

procedure TFibreTableTests.TestMainThreadHasExactlyOneRootEntry;
var
  C: PSlotContext;
begin
  GFail := '';
  C := CtxCurrent();
  AssertEquals('one entry for the main root', 1,
    Int64(RtCountRootsOf(C^.Id)));
  AssertEquals('one thread entry for the main thread', 1,
    Int64(RtCountThread(FibreOsThreadId())));
  RtCheckAllEven();
  AssertEquals('first failure', '', GFail);
end;

procedure TFibreTableTests.TestRawPthreadRootPublishedWhileAlive;
var
  T: Int64;
  Ok: Boolean;
begin
  RtReset(0);
  T := 0;
  AssertEquals('pthread_create', 0,
    Int64(pthread_create(@T, nil, Pointer(@RtRawThread), nil)));
  Ok := RtWaitFor(@GRtPhase, 1);
  AssertTrue('the thread attached in time', Ok);
  if Ok then
  begin
    AssertTrue('the thread id differs from main', GRtTid <> FibreOsThreadId());
    RtCheckPublished(GRtId1, GRtTid, 'raw pthread');
    RtCheckAllEven();
  end;
  GRtGo := 1;
  pthread_join(T, nil);
  RtCheckGone(GRtId1, GRtTid, 'raw pthread');
  RtCheckAllEven();
  AssertEquals('first failure', '', GFail);
end;

procedure TFibreTableTests.TestTThreadRootPublishedWhileAlive;
var
  Th: TRtThread;
  Ok: Boolean;
begin
  RtReset(0);
  Th := TRtThread.Create(False);
  Ok := RtWaitFor(@GRtPhase, 1);
  AssertTrue('the thread attached in time', Ok);
  if Ok then
  begin
    RtCheckPublished(GRtId1, GRtTid, 'TThread');
    RtCheckAllEven();
  end;
  GRtGo := 1;
  Th.WaitFor();
  Th.Free();
  RtCheckGone(GRtId1, GRtTid, 'TThread');
  RtCheckAllEven();
  AssertEquals('first failure', '', GFail);
end;

procedure TFibreTableTests.TestDetachThenReattachGivesNewEntry;
var
  Th: TRtThread;
begin
  RtReset(1);
  Th := TRtThread.Create(False);
  AssertTrue('first attach', RtWaitFor(@GRtPhase, 1));
  RtCheckPublished(GRtId1, GRtTid, 'first attach');
  GRtGo := 1;
  AssertTrue('detached', RtWaitFor(@GRtPhase, 2));
  RtCheckGone(GRtId1, GRtTid, 'after detach');
  GRtGo := 2;
  AssertTrue('second attach', RtWaitFor(@GRtPhase, 3));
  AssertTrue('a fresh context id', GRtId2 <> GRtId1);
  RtCheckPublished(GRtId2, GRtTid, 'second attach');
  AssertEquals('one thread entry', 1, Int64(RtCountThread(GRtTid)));
  RtCheckAllEven();
  GRtGo := 3;
  Th.WaitFor();
  Th.Free();
  RtCheckGone(GRtId2, GRtTid, 'after exit');
  RtCheckAllEven();
  AssertEquals('first failure', '', GFail);
end;

{ A scheduler created inside an executor submission: RunSubmission installs a
  fresh non-root context, and a pool worker run there calls FiberCreateMain.
  The thread's live root entry must stay published and owned by the root (it
  used to be replaced and removed while the root context still pointed at it,
  so the thread-exit teardown removed it a second time, after the table had
  handed it to another fibre: that entry then read as Free with Id 0). }
var
  GSubId: UInt64;
  GSubRootEntry: Pointer;
  GSubMainEntry: Pointer;

type
  TSubThread = class(TThread)
  protected
    procedure Execute; override;
  end;

procedure TSubThread.Execute;
var
  Root, Fresh: PSlotContext;
  Main: PFiber;
begin
  Root := CtxCurrent();
  GRtTid := FibreOsThreadId();
  GSubId := Root^.Id;
  GSubRootEntry := Root^.Entry;
  Fresh := CtxCreate();
  CtxInstall(Fresh);
  Main := FiberCreateMain();
  GSubMainEntry := Main^.TabEntry;
  _AtomicAddInt32(@GRtPhase, 1);
  RtWaitFor(@GRtGo, 1);
  CtxInstall(Root);
  CtxFree(Fresh);
end;

procedure TFibreTableTests.TestSchedulerInSubmissionContextKeepsRootEntry;
var
  Th: TSubThread;
  Ok: Boolean;
  E: Pointer;
begin
  RtReset(0);
  GSubId := 0;
  GSubRootEntry := nil;
  GSubMainEntry := nil;
  Th := TSubThread.Create(False);
  Ok := RtWaitFor(@GRtPhase, 1);
  AssertTrue('the thread built its scheduler in time', Ok);
  if Ok then
  begin
    E := FtFind(GSubId);
    AssertTrue('the root entry is still published', E <> nil);
    AssertTrue('and is the entry the root context had', E = GSubRootEntry);
    AssertTrue('the scheduler main fibre shares the root entry',
      GSubMainEntry = GSubRootEntry);
    AssertEquals('one entry for the root', 1, Int64(RtCountRootsOf(GSubId)));
    RtCheckAllEven();
  end;
  GRtGo := 1;
  Th.WaitFor();
  Th.Free();
  RtCheckGone(GSubId, GRtTid, 'after exit');
  RtCheckAllEven();
  AssertEquals('first failure', '', GFail);
end;

initialization
  RegisterTest(TFibreTableTests);

end.
