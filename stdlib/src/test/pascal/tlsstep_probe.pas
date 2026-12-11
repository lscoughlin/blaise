program tlsstep_probe;
uses sysutils, net.tls.provider, net.tls.step;
var CtxC, CtxS, Insecure: TTlsContext; C, S: TTlsConn; Qc, Qs: string;
    R: TTlsStepRequest; A: TTlsStepResult; Limits: TTlsStepLimits; I: Int; DoneC, DoneS, SawRetry: Boolean; Got, Mode, Host, Payload: string;
begin
  InstallOpenSSLProvider();
  Insecure := GTlsProvider.CreateClientContext(False);
  if Insecure.ConfigureHttp2() then Halt(30);
  Insecure.Free();
  CtxC := GTlsProvider.CreateClientContext(True);
  CtxS := GTlsProvider.CreateServerContext(ParamStr(1), ParamStr(2));
  Mode := ParamStr(3);
  if (Mode <> 'untrusted') and not CtxC.TrustCertFile(ParamStr(1)) then Halt(1);
  if not CtxC.ConfigureAlpn(#2'h2') then Halt(2);
  if Mode = 'no-overlap' then
  begin if not CtxS.ConfigureAlpn(#8'http/1.1') then Halt(3); end
  else if not CtxS.ConfigureAlpn(#2'h2') then Halt(3);
  if not CtxC.ConfigureHttp2() then Halt(4);
  if not CtxS.ConfigureHttp2() then Halt(5);
  Limits := DefaultTlsStepLimits();
  Limits.CiphertextInput := 18432; Limits.CiphertextOutput := 18432;
  if not CtxC.ConfigureStepLimits(Limits) then Halt(25);
  if not CtxS.ConfigureStepLimits(Limits) then Halt(26);
  CtxC.Seal(); CtxS.Seal();
  Host := 'localhost';
  if Mode = 'bad-host' then Host := 'wrong.example';
  if CtxC.NewStepConn('') <> nil then Halt(29);
  C := CtxC.NewStepConn(Host); S := CtxS.NewStepConn('');
  if (C = nil) or (S = nil) then Halt(6);
  CtxC := nil; CtxS := nil; { sessions retain callback context }
  Qc := ''; Qs := ''; DoneC := False; DoneS := False;
  R.Operation := tsoHandshake; R.MaxCiphertextOutput := 7; R.MaxPlaintextOutput := 7;
  R.TransportEOF := False; R.Plaintext := '';
  R.MaxCiphertextOutput := 0; R.Ciphertext := 'unused';
  A := C.Step(R);
  if (A.CiphertextConsumed <> 0) or (A.PendingCiphertext <> 0) then Halt(15);
  R.MaxCiphertextOutput := 7; R.Ciphertext := '';
  for I := 1 to 10000 do
  begin
    R.Ciphertext := Qc;
    A := C.Step(R);
    if A.Status = tssFatal then
    begin
      if (Mode = 'untrusted') or (Mode = 'bad-host') then
      begin WriteLn(Mode, ' rejected'); C.Close(); S.Close(); Halt(0); end;
      WriteLn('client fatal ', A.Error); Halt(7);
    end;
    Qc := Copy(Qc, A.CiphertextConsumed, Length(Qc) - A.CiphertextConsumed);
    Qs := Qs + A.Ciphertext; DoneC := A.HandshakeComplete;
    R.Ciphertext := Qs;
    A := S.Step(R);
    if A.Status = tssFatal then begin WriteLn('server fatal ', A.Error); Halt(8); end;
    Qs := Copy(Qs, A.CiphertextConsumed, Length(Qs) - A.CiphertextConsumed);
    Qc := Qc + A.Ciphertext; DoneS := A.HandshakeComplete;
    if DoneC and DoneS and (Qc = '') and (Qs = '') and (A.PendingCiphertext = 0) then Break;
  end;
  if not DoneC or not DoneS then begin WriteLn('handshake timeout'); Halt(9); end;
  if Mode = 'no-overlap' then
  begin
    if (C.SelectedProtocol() <> '') or (S.SelectedProtocol() <> '') then Halt(10);
    WriteLn('no overlap leaves ALPN empty'); C.Close(); S.Close(); Halt(0);
  end;
  if (C.SelectedProtocol() <> 'h2') or (S.SelectedProtocol() <> 'h2') then Halt(10);
  WriteLn('paired handshake h2 OK');
  if Mode = 'retry' then
  begin
    Payload := '';
    for I := 1 to 16384 do Payload := Payload + 'x';
    R.Operation := tsoWrite; R.Ciphertext := ''; R.Plaintext := Payload;
    R.MaxCiphertextOutput := 1;
    A := C.Step(R); Qs := A.Ciphertext;
    if A.PlaintextConsumed <> Length(Payload) then Halt(20);
    A := C.Step(R); Qs := Qs + A.Ciphertext;
    if A.PlaintextConsumed <> Length(Payload) then Halt(21);
    if A.RetryPending and (A.PendingRetryPlaintext <> Length(Payload)) then Halt(29);
    SawRetry := A.RetryPending;
    Got := ''; R.Plaintext := '';
    for I := 1 to 100000 do
    begin
      R.Operation := tsoRead; R.Ciphertext := Qs;
      R.MaxPlaintextOutput := 16384; R.MaxCiphertextOutput := 1024;
      A := S.Step(R);
      if A.Status = tssFatal then Halt(22);
      Qs := Copy(Qs, A.CiphertextConsumed, Length(Qs) - A.CiphertextConsumed);
      Got := Got + A.Plaintext;
      R.Operation := tsoWrite; R.Ciphertext := ''; R.MaxCiphertextOutput := 1024;
      A := C.Step(R);
      if A.Status = tssFatal then Halt(23);
      if A.RetryPending then SawRetry := True;
      Qs := Qs + A.Ciphertext;
      if (Length(Got) = 32768) and not A.RetryPending then Break;
    end;
    if (Got <> Payload + Payload) or not SawRetry then Halt(24);
    WriteLn('bounded retry delivered 32768 bytes'); C.Close(); S.Close(); Halt(0);
  end;
  Got := '';
  R.Operation := tsoWrite; R.Plaintext := 'hello over short TLS records'; R.Ciphertext := '';
  A := C.Step(R);
  if A.PlaintextConsumed <> Length(R.Plaintext) then Halt(11);
  Qs := Qs + A.Ciphertext;
  R.Plaintext := '';
  { Offer ciphertext while the consumer has no plaintext capacity. }
  R.Operation := tsoRead; R.Ciphertext := Qs; R.MaxPlaintextOutput := 0;
  A := S.Step(R);
  if (A.CiphertextConsumed <= 0) or (A.PendingCiphertextInput <> A.CiphertextConsumed)
    or (A.PendingCiphertextInput > Limits.CiphertextInput) then Halt(30);
  Qs := Copy(Qs, A.CiphertextConsumed, Length(Qs) - A.CiphertextConsumed);
  R.MaxPlaintextOutput := 7;
  for I := 1 to 10000 do
  begin
    R.Operation := tsoWrite; R.Ciphertext := Qc;
    A := C.Step(R);
    if A.Status = tssFatal then Halt(12);
    Qc := Copy(Qc, A.CiphertextConsumed, Length(Qc) - A.CiphertextConsumed);
    Qs := Qs + A.Ciphertext;
    R.Operation := tsoRead; R.Ciphertext := Qs;
    A := S.Step(R);
    if A.Status = tssFatal then Halt(13);
    Qs := Copy(Qs, A.CiphertextConsumed, Length(Qs) - A.CiphertextConsumed);
    Got := Got + A.Plaintext; Qc := Qc + A.Ciphertext;
    if Got = 'hello over short TLS records' then Break;
  end;
  if Got <> 'hello over short TLS records' then begin WriteLn('wrong plaintext: ', Got); Halt(14); end;
  WriteLn('short ciphertext and plaintext OK');
  if Mode = 'close' then
  begin
    R.Operation := tsoShutdown; R.Ciphertext := ''; R.TransportEOF := False;
    A := C.Step(R); Qs := Qs + A.Ciphertext;
    for I := 1 to 10000 do
    begin
      R.Operation := tsoRead; R.Ciphertext := Qs;
      A := S.Step(R);
      Qs := Copy(Qs, A.CiphertextConsumed, Length(Qs) - A.CiphertextConsumed);
      if A.Status = tssClosed then Break;
      if A.Status = tssFatal then Halt(17);
      R.Operation := tsoShutdown; R.Ciphertext := '';
      A := C.Step(R); Qs := Qs + A.Ciphertext;
    end;
    if A.Status <> tssClosed then Halt(18);
    R.Operation := tsoShutdown; R.Ciphertext := '';
    A := S.Step(R); Qc := A.Ciphertext;
    for I := 1 to 10000 do
    begin
      R.Operation := tsoShutdown; R.Ciphertext := Qc;
      A := C.Step(R);
      Qc := Copy(Qc, A.CiphertextConsumed, Length(Qc) - A.CiphertextConsumed);
      if A.Status = tssClosed then Break;
      if A.Status = tssFatal then Halt(27);
      R.Operation := tsoShutdown; R.Ciphertext := '';
      A := S.Step(R); Qc := Qc + A.Ciphertext;
    end;
    if A.Status <> tssClosed then Halt(28);
    WriteLn('reciprocal close notify accepted'); C.Close(); S.Close(); Halt(0);
  end;
  R.Operation := tsoRead; R.Ciphertext := ''; R.TransportEOF := True;
  A := S.Step(R);
  if A.Status <> tssFatal then begin WriteLn('truncated TLS not rejected'); Halt(16); end;
  WriteLn('truncated transport rejected');
  C.Close(); S.Close();
end.
