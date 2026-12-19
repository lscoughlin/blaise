{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
}
unit Net.Tls.Step;
interface
type
  TTlsStepOperation = (tsoHandshake, tsoRead, tsoWrite, tsoShutdown);
  TTlsStepStatus = (tssProgress, tssWouldBlock, tssClosed, tssFatal);
  TTlsStepLimits = record
    CiphertextInput: Int;
    CiphertextOutput: Int;
    RetryPlaintext: Int;
  end;
  TTlsStepRequest = record
    Operation: TTlsStepOperation;
    Ciphertext: string;
    Plaintext: string;
    TransportEOF: Boolean;
    MaxCiphertextOutput: Int;
    MaxPlaintextOutput: Int;
  end;
  TTlsStepResult = record
    Status: TTlsStepStatus;
    HandshakeComplete: Boolean;
    CiphertextConsumed: Int;
    PlaintextConsumed: Int;
    Ciphertext: string;
    Plaintext: string;
    PendingCiphertext: Int;      { encrypted output waiting to be drained }
    PendingCiphertextInput: Int; { encrypted input unread by TLS }
    PendingRetryPlaintext: Int;  { bytes held for a stable write retry }
    PendingPlaintext: Int;
    WantRead: Boolean;
    WantWrite: Boolean;
    RetryPending: Boolean;
    Error: string;
  end;
function DefaultTlsStepLimits: TTlsStepLimits;
implementation
function DefaultTlsStepLimits: TTlsStepLimits;
begin
  Result.CiphertextInput := 65536;
  Result.CiphertextOutput := 65536;
  Result.RetryPlaintext := 16384;
end;
end.
