{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}
{ Test helper: an ephemeral loopback port for a socket test's server.
  Several gates run on one host at once, so a test must never bind a fixed
  port.  PickPort binds port 0, reads the port the kernel chose, and closes the
  probe socket, so the port is free again when the test's server binds it.
  Registers nothing; a test unit adds this unit to its uses clause. }
unit Test.Ports;

interface

{ An ephemeral loopback TCP port, free again by the time it is returned. }
function PickPort: UInt16;

implementation

uses
  Net.Sockets;

function PickPort: UInt16;
var
  Fd: Int;
  P: UInt16;
begin
  Fd := TcpListenEphemeral(INADDR_LOOPBACK, 4, P);
  CloseSocket(Fd);
  Result := P;
end;

end.
