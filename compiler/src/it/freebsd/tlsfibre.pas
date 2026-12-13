program tlsfibre;

{ A fibre-local threadvar in a program LINKED AGAINST LIBC (the dl import
  makes the linker emit a PIE), where FreeBSD's elf_aux_info does not answer
  AT_PHDR: runtime.context must still find the TLS template, so a fresh fibre
  starts at the declared initial value and each fibre keeps its own value
  across a yield.  scripts/freebsd-vm.sh crosscheck compares the output. }

uses SysUtils, async.fibers;

function dlopen(AName: PChar; AFlags: Int32): Pointer; external 'dl' name 'dlopen';

threadvar
  GInit: Int32 = 7;
  GOther: Int64 = 1234;

var
  GDl: Pointer;
  GLine: array[0..3] of string;

procedure Fib(Arg: Pointer);
var
  Me: Int;
begin
  Me := Int(Arg);
  GLine[Me] := 'start=' + IntToStr(GInit) + '/' + IntToStr(GOther);
  GInit := 100 + Me;
  FiberYield();
  GLine[Me] := GLine[Me] + ' after=' + IntToStr(GInit);
end;

begin
  if GDl <> nil then
    GDl := dlopen(nil, 0);
  GInit := 99;
  SpawnFiber(@Fib, Pointer(1));
  SpawnFiber(@Fib, Pointer(2));
  RunScheduler();
  WriteLn(GLine[1]);
  WriteLn(GLine[2]);
  WriteLn('main=', GInit);
end.
