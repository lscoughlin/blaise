program BareExternalAbi;
uses SysUtils;
type
  TInternalLock = function(M: Pointer): Int32;
  TCdeclLock = function(M: Pointer): Int32; cdecl;
function LockInternal(M: Pointer): Int32; external name 'pthread_mutex_lock';
function LockCdecl(M: Pointer): Int32; cdecl; external name 'pthread_mutex_lock';
function UnlockInternal(M: Pointer): Int32; external name 'pthread_mutex_unlock';
function InitMutex(M, Attr: Pointer): Int32; external name 'pthread_mutex_init';
var
  M: array[0..63] of Byte;
  InternalLock: TInternalLock;
  CdeclLock: TCdeclLock;
  N: Int32;
begin
  if InitMutex(@M[0], nil) <> 0 then Halt(1);
  N := LockInternal(@M[0]);
  if N <> 0 then Halt(2);
  if UnlockInternal(@M[0]) <> 0 then Halt(3);
  InternalLock := @LockInternal;
  N := InternalLock(@M[0]);
  if N <> 0 then Halt(4);
  if UnlockInternal(@M[0]) <> 0 then Halt(5);
  N := LockCdecl(@M[0]);
  if N <> 0 then Halt(6);
  if UnlockInternal(@M[0]) <> 0 then Halt(7);
  CdeclLock := @LockCdecl;
  N := CdeclLock(@M[0]);
  if N <> 0 then Halt(8);
  if UnlockInternal(@M[0]) <> 0 then Halt(9);
  WriteLn('bare external ABI: PASS');
end.
