program z1tls;

{ Windows checks of the fibre-local threadvar machinery (cards A3/A5/A7),
  built with the Windows runtime: first access on a thread attaches a root
  context (_CtxAttachRoot), the slot of a .tdata and a .tbss variable is at
  SlotPointer + V@tpoff, slots are per thread, _TlsTemplate agrees with the
  image's TLS directory and the loader's own copy, and the FLS callback of
  runtime.context fires at the exit of a thread Blaise did not create and
  runs the managed finalisers with the TEB TLS array readable.  Output is
  compared with z1tls.expected by scripts/windows-vm.sh crosscheck. }

uses SysUtils, runtime.context;

function CreateThread(AAttr: Pointer; AStack: UInt64; AProc: Pointer;
  AParam: Pointer; AFlags: UInt32; AId: Pointer): Pointer;
  external 'kernel32' name 'CreateThread';
function WaitForSingleObject(AHandle: Pointer; AMs: UInt32): UInt32;
  external 'kernel32' name 'WaitForSingleObject';
function GetModuleHandleA(AName: PChar): Pointer;
  external 'kernel32' name 'GetModuleHandleA';
procedure _TlsTemplate(out AImage: Pointer; out AFileSz, AMemSz, AAlign: Int64);
  external name '_TlsTemplate';

type
  TCounted = class
  public
    destructor Destroy; override;
  end;

  TResult = record
    CtxBefore: Pointer;
    CtxAfter: Pointer;
    SeededAddr: Pointer;
    ZeroAddr: Pointer;
    SeededVal: Int64;
    ZeroVal: Int64;
    SlotPtr: Pointer;
    SlotSize: Int64;
    NativeVal: Int64;
  end;
  PResult = ^TResult;

threadvar
  Seeded: Int64 = 40;
  Zero: Int64;
  Obj: TCounted;
  [NativeTLS] NativeSeeded: Int64 = 99;
  [NativeTLS] NativeMark: Int64;

var
  Destroyed: Int64;
  DtorSeeded: Int64;
  DtorNative: Int64;
  Fails: Int;
  Res: array[0..1] of TResult;

destructor TCounted.Destroy;
begin
  { The finaliser runs with the exiting thread's context active (its fibre-
    local slots readable) and its TEB TLS array still readable. }
  DtorSeeded := Seeded;
  DtorNative := NativeMark;
  Destroyed := Destroyed + 1;
  inherited Destroy();
end;

procedure Check(const AName: string; AOk: Boolean);
begin
  if AOk then
    WriteLn('ok ', AName)
  else
  begin
    WriteLn('FAIL ', AName);
    Fails := Fails + 1;
  end;
end;

{ A foreign thread's first fibre-local access (no managed threadvar in this
  function, so nothing attaches before the access itself). }
function ThreadPlain(AParam: Pointer): UInt32; cdecl;
var
  R: PResult;
begin
  R := @Res[Int(AParam)];
  R^.CtxBefore := CtxActive();
  R^.SeededVal := Seeded;
  R^.CtxAfter := CtxActive();
  R^.SeededAddr := Pointer(@Seeded);
  R^.ZeroAddr := Pointer(@Zero);
  R^.ZeroVal := Zero;
  R^.NativeVal := NativeSeeded;
  if R^.CtxAfter <> nil then
  begin
    R^.SlotPtr := PSlotContext(R^.CtxAfter)^.SlotPointer;
    R^.SlotSize := PSlotContext(R^.CtxAfter)^.SlotSize;
  end;
  Result := 0;
end;

{ Parks a managed value and exits: the FLS callback must finalise it. }
function ThreadManaged(AParam: Pointer): UInt32; cdecl;
begin
  Seeded := 777;
  NativeMark := 555;
  Obj := TCounted.Create();
  Result := 0;
end;

procedure RunThread(AMode: Int);
var
  H: Pointer;
begin
  if AMode >= 2 then
    H := CreateThread(nil, 0, Pointer(@ThreadManaged), nil, 0, nil)
  else
    H := CreateThread(nil, 0, Pointer(@ThreadPlain), Pointer(AMode), 0, nil);
  WaitForSingleObject(H, 20000);
end;

procedure CheckSlot(const ATag: string; AIdx: Int; AImg: Pointer; AFileSz: Int64);
var
  R: PResult;
  OffS, OffZ: Int64;
begin
  R := @Res[AIdx];
  Check(ATag + ' first access attaches a root', (R^.CtxBefore = nil) and (R^.CtxAfter <> nil));
  Check(ATag + ' tdata initial value', R^.SeededVal = 40);
  Check(ATag + ' tbss initial value', R^.ZeroVal = 0);
  Check(ATag + ' native threadvar loader copy', R^.NativeVal = 99);
  OffS := Int64(R^.SeededAddr) - Int64(R^.SlotPtr);
  OffZ := Int64(R^.ZeroAddr) - Int64(R^.SlotPtr);
  Check(ATag + ' tdata slot inside block (SlotPointer + tpoff)',
    (OffS >= 0) and (OffS + 8 <= R^.SlotSize));
  Check(ATag + ' tbss slot inside block', (OffZ >= 0) and (OffZ + 8 <= R^.SlotSize));
  Check(ATag + ' tdata offset indexes the template image',
    (OffS + 8 <= AFileSz) and (PInt64(Int64(AImg) + OffS)^ = 40));
end;

var
  Img: Pointer;
  FileSz, MemSz, Align: Int64;
  Base: Int64;
  PeOff, TlsRva, TlsSize: Int64;
  Dir: Int64;
  DirStart, DirEnd, DirZero, DirChar: Int64;
  I: Int;
begin
  { _TlsTemplate against the image's TLS directory (the loader applied the
    base relocations to the directory's addresses) }
  _TlsTemplate(Img, FileSz, MemSz, Align);
  Base := Int64(GetModuleHandleA(nil));
  PeOff := PInt32(Base + $3C)^;
  { optional header at PeOff+24; data directory 9 (TLS) at +112 + 9*8 }
  TlsRva := PUInt32(Base + PeOff + 24 + 112 + 9 * 8)^;
  TlsSize := PUInt32(Base + PeOff + 24 + 112 + 9 * 8 + 4)^;
  Check('tls directory present', (TlsRva <> 0) and (TlsSize >= 40));
  Dir := Base + TlsRva;
  DirStart := PInt64(Dir)^;
  DirEnd := PInt64(Dir + 8)^;
  DirZero := PUInt32(Dir + 32)^;
  DirChar := PUInt32(Dir + 36)^;
  Check('_TlsTemplate image = directory start', Int64(Img) = DirStart);
  Check('_TlsTemplate file size = raw data size', FileSz = DirEnd - DirStart);
  Check('_TlsTemplate mem size = raw + zero fill', MemSz = (DirEnd - DirStart) + DirZero);
  I := Int((DirChar shr 20) and $F);
  Check('_TlsTemplate alignment = directory alignment',
    (Align = (Int64(1) shl (I - 1))) or ((I = 0) and (Align <= 16)));
  Check('_TlsTemplate holds the tdata initial value',
    (FileSz >= 8) and (MemSz >= FileSz));

  RunThread(0);
  RunThread(1);
  CheckSlot('thread A', 0, Img, FileSz);
  CheckSlot('thread B', 1, Img, FileSz);
  Check('slots are per thread (distinct addresses)', Res[0].SeededAddr <> Res[1].SeededAddr);

  { the main thread's own slot is not another thread's }
  Seeded := 11;
  Check('main thread slot independent', (Seeded = 11) and (Res[0].SeededVal = 40));
  Check('main thread has a context', CtxActive() <> nil);

  { FLS callback at exit of a foreign thread: finaliser ran, with the
    thread's fibre-local and native TLS slots readable }
  RunThread(2);
  I := 0;
  while (Destroyed = 0) and (I < 200) do
  begin
    Sleep(10);
    I := I + 1;
  end;
  Check('FLS callback finalised the managed threadvar once', Destroyed = 1);
  Check('finaliser saw the thread''s fibre-local slot', DtorSeeded = 777);
  Check('finaliser saw the thread''s native TLS block', DtorNative = 555);
  if Fails = 0 then
    WriteLn('z1tls ok')
  else
    WriteLn('z1tls FAILED ', Fails);
  if Fails <> 0 then Halt(1);
end.
