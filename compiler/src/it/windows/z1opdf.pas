program z1opdf;

{ Windows check of the OPDF fibre-local records (cards A7/E): built with
  --debug-opdf for windows-x86_64 and linking the fibre table, so the image
  carries kind 6 recGlobalVarEx records and a recFibreTable locator.  At run
  time it prints, for each fibre-local threadvar, its real address, the slot
  block of the running context and the load slide; scripts/windows-vm.sh
  opdf-check compares V - SlotBlock with the OPDF's LocationData -
  TlsTemplateAddr and the slid LocationData with the running address. }

uses SysUtils, runtime.context, runtime.fibretable;

threadvar
  Z1Seeded: Int64 = 40;
  Z1Zero: Int64;

function GetModuleHandleA(AName: PChar): Pointer;
  external 'kernel32' name 'GetModuleHandleA';
procedure _TlsTemplate(out AImage: Pointer; out AFileSz, AMemSz, AAlign: Int64);
  external name '_TlsTemplate';

var
  Ctx: PSlotContext;
  Img: Pointer;
  F, M, A: Int64;
begin
  Z1Zero := 5;
  Ctx := CtxCurrent();
  _TlsTemplate(Img, F, M, A);
  WriteLn('imagebase ', Int64(GetModuleHandleA(nil)));
  WriteLn('slotblock ', Int64(Ctx^.SlotBlock));
  WriteLn('slotpointer ', Int64(Ctx^.SlotPointer));
  WriteLn('template ', Int64(Img));
  WriteLn('Z1Seeded ', Int64(@Z1Seeded), ' ', Z1Seeded);
  WriteLn('Z1Zero ', Int64(@Z1Zero), ' ', Z1Zero);
end.
