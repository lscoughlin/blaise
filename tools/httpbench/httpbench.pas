{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ httpbench: load generator for THttpFiberServer (card D3, H3 in
  lsc/concurrency/open-issues.adoc; overload design in docs/http-server-overload.adoc).

  Starts a loopback THttpFiberServer with a trivial handler on an ephemeral
  port, then drives it with N client fibres, each sending M requests.  Each
  run uses keep-alive on (one connection per client for all its requests) or
  off (one connection per request, Connection: close).  Prints the
  configuration, then counts (200, 503, other status, transport errors) and
  requests per second and latency percentiles over the completed responses.

  Measures only: it sets no pass/fail thresholds and records no results.  See
  README.adoc in this directory.

  Clients and server run on ONE scheduler (the default pool's single worker),
  the same arrangement the HTTP tests use.  Connection fibres already share
  the accept loop's scheduler (docs/http-server-overload.adoc).  Latency
  includes the connect when keep-alive is off.

  NATIVE BACKEND ONLY (pulls in Net.Http.Server -> Net.Tcp -> async.io). }

program HttpBench;

uses
  SysUtils, Net.Http.Server, Net.Tcp, Net.Sockets, async.fibers;

const
  DEFAULT_CLIENTS     = 8;
  DEFAULT_REQUESTS    = 50;
  DEFAULT_TIMEOUT_MS  = 5000;
  DEFAULT_MAX_SECONDS = 300;
  PICK_ATTEMPTS       = 5;

type
  THbHandler = class(IRequestHandler)
    procedure Handle(ARequest: THttpRequest; AResponse: THttpResponse);
  end;

var
  { configuration (set from the command line in main) }
  GClients: Int;
  GRequests: Int;
  GTimeoutMs: Int;
  GMaxSeconds: Int;
  GWorkers: Int;        { 0 = server default }
  GQueue: Int;          { 0 = server default }
  GMaxActive: Int;      { 0 = server default }
  GMode: string;        { 'on', 'off' or 'both' }

  { per-run state; every fibre runs on the one scheduler, so plain counters are safe }
  GServer: THttpFiberServer;
  GApp: IRequestHandler;
  GPort: UInt16;
  GKeepAlive: Boolean;
  GLat: array of Int64;      { client * requests slot; -1 = no completed response }
  GSorted: array of Int64;
  GDone: Int;
  GOk: Int;
  GS503: Int;
  GOther: Int;
  GErrors: Int;
  GStartNs: Int64;
  GEndNs: Int64;
  GDeadlineNs: Int64;
  GTimedOut: Boolean;

procedure THbHandler.Handle(ARequest: THttpRequest; AResponse: THttpResponse);
begin
  AResponse.SetText(200, 'text/plain', 'ok');
end;

procedure ServerFiber(AArg: Pointer);
begin
  GServer.Serve(GApp);
end;

{ One request.  Keep-alive requests reuse the connection; the header says so. }
function BenchRequest(AKeepAlive: Boolean): string;
var
  ConnHdr: string;
begin
  if AKeepAlive then
    ConnHdr := 'keep-alive'
  else
    ConnHdr := 'close';
  Result := 'GET /bench HTTP/1.1'#13#10 +
            'Host: localhost'#13#10 +
            'Connection: ' + ConnHdr + #13#10 +
            #13#10;
end;

{ An ephemeral loopback port, free again by the time the server binds it.  The
  bind can lose that race to another process; RunMode retries with a new port. }
function PickPort: UInt16;
var
  Fd: Int;
  P: UInt16;
begin
  Fd := TcpListenEphemeral(INADDR_LOOPBACK, 4, P);
  CloseSocket(Fd);
  Result := P;
end;

{ Connect to the server on loopback, or nil on failure. }
function BenchConnect: TTcpConn;
var
  Cli: TTcpClient;
begin
  Cli := TTcpClient.Create();
  Result := Cli.Connect('127.0.0.1', GPort);
  Cli.Free();
  if Result <> nil then
    Result.ReadTimeoutMs := GTimeoutMs;
end;

{ Read one complete response: the head, then Content-Length body bytes.  A
  response with no Content-Length is read to end of stream and counts as
  closing the connection.  AStatus is 0 when the status line is not parsed.
  Result is False on EOF, timeout or a read error before the response is
  complete. }
function ReadResponse(AConn: TTcpConn; out AStatus: Int; out ACloses: Boolean): Boolean;
var
  Acc, Lower, Chunk: string;
  Sep, ClPos, Eol, CLen, Have: Int;
begin
  Result := False;
  AStatus := 0;
  ACloses := False;
  Acc := '';
  Sep := -1;
  while Sep < 0 do
  begin
    Chunk := AConn.Read(4096);
    if Chunk = '' then
      Exit;
    Acc := Acc + Chunk;
    Sep := PosEx(#13#10#13#10, Acc, 0);
  end;
  Lower := LowerCase(Copy(Acc, 0, Sep));
  AStatus := StrToIntDef(Copy(Acc, 9, 3), 0);
  ACloses := PosEx('connection: close', Lower, 0) >= 0;
  ClPos := PosEx('content-length:', Lower, 0);
  if ClPos < 0 then
  begin
    while True do
    begin
      Chunk := AConn.Read(4096);
      if Chunk = '' then
        Break;
    end;
    Result := True;
    Exit;
  end;
  Eol := PosEx(#13#10, Lower, ClPos);
  if Eol < 0 then
    Eol := Length(Lower);
  CLen := StrToIntDef(Trim(Copy(Lower, ClPos + 15, Eol - (ClPos + 15))), 0);
  Have := Length(Acc) - (Sep + 4);
  while Have < CLen do
  begin
    Chunk := AConn.Read(CLen - Have);
    if Chunk = '' then
      Exit;
    Have := Have + Length(Chunk);
  end;
  Result := True;
end;

{ One client fibre: GRequests requests, then count itself done.  Argument is
  the client index. }
procedure ClientFiber(AArg: Pointer);
var
  Idx, J, Status, Slot: Int;
  Conn: TTcpConn;
  T0, T1: Int64;
  Got, Closes: Boolean;
begin
  Idx := Int(AArg);
  Conn := nil;
  for J := 0 to GRequests - 1 do
  begin
    Slot := Idx * GRequests + J;
    T0 := MonotonicNowNs();
    if Conn = nil then
      Conn := BenchConnect();
    if Conn = nil then
      GErrors := GErrors + 1
    else
    begin
      Conn.Write(BenchRequest(GKeepAlive));
      Got := ReadResponse(Conn, Status, Closes);
      T1 := MonotonicNowNs();
      if Got then
      begin
        GLat[Slot] := T1 - T0;
        if (Status >= 200) and (Status < 300) then
          GOk := GOk + 1
        else if Status = 503 then
          GS503 := GS503 + 1
        else
          GOther := GOther + 1;
      end
      else
        GErrors := GErrors + 1;
      if (not GKeepAlive) or Closes or (not Got) then
      begin
        Conn.Free();
        Conn := nil;
      end;
    end;
  end;
  if Conn <> nil then
    Conn.Free();
  GDone := GDone + 1;
end;

{ Waits for every client, or for the --max-seconds budget, then stops the
  accept loop.  Clients that are still running then end on their read timeout. }
procedure ControllerFiber(AArg: Pointer);
begin
  while (GDone < GClients) and (MonotonicNowNs() < GDeadlineNs) do
    FiberSleep(1);
  GTimedOut := GDone < GClients;
  GEndNs := MonotonicNowNs();
  GServer.Stop();
end;

{ ---- percentiles: in-place heap sort of GSorted (no library dependency) ---- }

procedure SiftDown(ARoot, AEnd: Int);
var
  Root, Child, Sw: Int;
  Tmp: Int64;
begin
  Root := ARoot;
  while Root * 2 + 1 <= AEnd do
  begin
    Child := Root * 2 + 1;
    Sw := Root;
    if GSorted[Sw] < GSorted[Child] then
      Sw := Child;
    if (Child + 1 <= AEnd) and (GSorted[Sw] < GSorted[Child + 1]) then
      Sw := Child + 1;
    if Sw = Root then
      Exit;
    Tmp := GSorted[Root];
    GSorted[Root] := GSorted[Sw];
    GSorted[Sw] := Tmp;
    Root := Sw;
  end;
end;

procedure HeapSortSamples;
var
  N, I, EndI: Int;
  Tmp: Int64;
begin
  N := Length(GSorted);
  if N < 2 then
    Exit;
  I := (N - 2) div 2;
  while I >= 0 do
  begin
    SiftDown(I, N - 1);
    I := I - 1;
  end;
  EndI := N - 1;
  while EndI > 0 do
  begin
    Tmp := GSorted[0];
    GSorted[0] := GSorted[EndI];
    GSorted[EndI] := Tmp;
    SiftDown(0, EndI - 1);
    EndI := EndI - 1;
  end;
end;

{ Nearest-rank percentile of the sorted samples, in microseconds. }
function Percentile(P: Int): Int64;
var
  N, Idx: Int;
begin
  N := Length(GSorted);
  Idx := ((N * P + 99) div 100) - 1;
  if Idx < 0 then
    Idx := 0;
  if Idx > N - 1 then
    Idx := N - 1;
  Result := GSorted[Idx] div 1000;
end;

{ One run with keep-alive on or off.  Builds a fresh server, drives it, prints
  the report.  Returns False if no server could be started. }
function RunMode(AKeepAlive: Boolean): Boolean;
var
  I, Attempt, Completed, Total: Int;
  ElapsedUs: Int64;
  Label_: string;
begin
  Result := False;
  GKeepAlive := AKeepAlive;
  Total := GClients * GRequests;
  SetLength(GLat, Total);
  for I := 0 to Total - 1 do
    GLat[I] := -1;
  GDone := 0;
  GOk := 0;
  GS503 := 0;
  GOther := 0;
  GErrors := 0;
  GTimedOut := False;

  GServer := nil;
  for Attempt := 1 to PICK_ATTEMPTS do
  begin
    GPort := PickPort();
    GServer := THttpFiberServer.Create(GPort);
    if GServer.Start() then
      Break;
    GServer.Free();
    GServer := nil;
  end;
  if GServer = nil then
  begin
    WriteLn('error: could not bind a loopback listener after ' + IntToStr(PICK_ATTEMPTS) + ' attempts');
    Exit;
  end;
  if GWorkers > 0 then
    GServer.Workers := GWorkers;
  if GQueue > 0 then
    GServer.QueueCapacity := GQueue;
  if GMaxActive > 0 then
    GServer.MaxActiveConnections := GMaxActive;
  GApp := THbHandler.Create();

  if AKeepAlive then
    Label_ := 'keep-alive on'
  else
    Label_ := 'keep-alive off';
  WriteLn('');
  WriteLn('run: ' + Label_ + ', port ' + IntToStr(GPort));

  GStartNs := MonotonicNowNs();
  GDeadlineNs := GStartNs + Int64(GMaxSeconds) * 1000000000;
  SpawnFiber(@ServerFiber, nil);
  for I := 0 to GClients - 1 do
    SpawnFiber(@ClientFiber, Pointer(I));
  SpawnFiber(@ControllerFiber, nil);
  RunScheduler();
  ResetScheduler();

  { collect the completed samples and sort them }
  Completed := 0;
  for I := 0 to Total - 1 do
    if GLat[I] >= 0 then
      Completed := Completed + 1;
  SetLength(GSorted, Completed);
  Completed := 0;
  for I := 0 to Total - 1 do
    if GLat[I] >= 0 then
    begin
      GSorted[Completed] := GLat[I];
      Completed := Completed + 1;
    end;
  HeapSortSamples();

  ElapsedUs := (GEndNs - GStartNs) div 1000;
  WriteLn('  attempted     ' + IntToStr(Total));
  WriteLn('  completed     ' + IntToStr(Completed));
  WriteLn('  200 ok        ' + IntToStr(GOk));
  WriteLn('  503           ' + IntToStr(GS503));
  WriteLn('  other status  ' + IntToStr(GOther));
  WriteLn('  errors        ' + IntToStr(GErrors));
  if GTimedOut then
    WriteLn('  TIMED OUT     ' + IntToStr(GClients - GDone) + ' clients unfinished at --max-seconds');
  WriteLn('  elapsed ms    ' + IntToStr(ElapsedUs div 1000));
  if ElapsedUs > 0 then
    WriteLn('  requests/s    ' + IntToStr(Int64(Completed) * 1000000 div ElapsedUs))
  else
    WriteLn('  requests/s    -');
  if Completed > 0 then
    WriteLn('  latency us    p50 ' + IntToStr(Percentile(50)) +
            '  p90 ' + IntToStr(Percentile(90)) +
            '  p99 ' + IntToStr(Percentile(99)) +
            '  max ' + IntToStr(GSorted[Completed - 1] div 1000))
  else
    WriteLn('  latency us    -');

  GServer.Free();
  GServer := nil;
  GApp := nil;
  Result := True;
end;

procedure PrintUsage;
begin
  WriteLn('usage: httpbench [--clients N] [--requests M] [--mode on|off|both]');
  WriteLn('                 [--workers W] [--queue Q] [--max-active A]');
  WriteLn('                 [--timeout-ms T] [--max-seconds S]');
  WriteLn('  --clients     concurrent client fibres                 (default ' + IntToStr(DEFAULT_CLIENTS) + ')');
  WriteLn('  --requests    requests per client                      (default ' + IntToStr(DEFAULT_REQUESTS) + ')');
  WriteLn('  --mode        keep-alive on, off, or both runs         (default both)');
  WriteLn('  --workers     server Workers (0 = server default)      (default 0)');
  WriteLn('  --queue       server QueueCapacity (0 = default)       (default 0)');
  WriteLn('  --max-active  server MaxActiveConnections (0 = default) (default 0)');
  WriteLn('  --timeout-ms  client read timeout                      (default ' + IntToStr(DEFAULT_TIMEOUT_MS) + ')');
  WriteLn('  --max-seconds wall-clock budget per run                (default ' + IntToStr(DEFAULT_MAX_SECONDS) + ')');
end;

{ Parse the command line into the G* settings.  Returns False on a bad argument. }
function ParseArgs: Boolean;
var
  I: Int;
  Name, Value: string;
begin
  Result := False;
  GClients := DEFAULT_CLIENTS;
  GRequests := DEFAULT_REQUESTS;
  GTimeoutMs := DEFAULT_TIMEOUT_MS;
  GMaxSeconds := DEFAULT_MAX_SECONDS;
  GWorkers := 0;
  GQueue := 0;
  GMaxActive := 0;
  GMode := 'both';
  I := 1;
  while I <= ParamCount() do
  begin
    Name := ParamStr(I);
    if (I + 1 > ParamCount()) and (Name <> '--help') then
    begin
      WriteLn('error: ' + Name + ' needs a value');
      Exit;
    end;
    if Name = '--help' then
    begin
      PrintUsage();
      Exit;
    end;
    Value := ParamStr(I + 1);
    if Name = '--clients' then
      GClients := StrToIntDef(Value, 0)
    else if Name = '--requests' then
      GRequests := StrToIntDef(Value, 0)
    else if Name = '--mode' then
      GMode := Value
    else if Name = '--workers' then
      GWorkers := StrToIntDef(Value, -1)
    else if Name = '--queue' then
      GQueue := StrToIntDef(Value, -1)
    else if Name = '--max-active' then
      GMaxActive := StrToIntDef(Value, -1)
    else if Name = '--timeout-ms' then
      GTimeoutMs := StrToIntDef(Value, 0)
    else if Name = '--max-seconds' then
      GMaxSeconds := StrToIntDef(Value, 0)
    else
    begin
      WriteLn('error: unknown option ' + Name);
      Exit;
    end;
    I := I + 2;
  end;
  if (GClients < 1) or (GRequests < 1) or (GTimeoutMs < 1) or (GMaxSeconds < 1) or
     (GWorkers < 0) or (GQueue < 0) or (GMaxActive < 0) then
  begin
    WriteLn('error: clients, requests, timeout-ms and max-seconds must be at least 1; workers, queue and max-active at least 0');
    Exit;
  end;
  if (GMode <> 'on') and (GMode <> 'off') and (GMode <> 'both') then
  begin
    WriteLn('error: --mode must be on, off or both');
    Exit;
  end;
  Result := True;
end;

procedure PrintConfig;
var
  Dflt: string;
begin
  WriteLn('httpbench (THttpFiberServer load generator; measures only, records no results)');
  WriteLn('  host          127.0.0.1 (ephemeral port per run)');
  WriteLn('  clients       ' + IntToStr(GClients));
  WriteLn('  requests      ' + IntToStr(GRequests) + ' per client, ' + IntToStr(GClients * GRequests) + ' total');
  WriteLn('  mode          ' + GMode);
  if GWorkers > 0 then
    Dflt := IntToStr(GWorkers)
  else
    Dflt := 'default';
  WriteLn('  workers       ' + Dflt);
  if GQueue > 0 then
    Dflt := IntToStr(GQueue)
  else
    Dflt := 'default';
  WriteLn('  queue         ' + Dflt);
  if GMaxActive > 0 then
    Dflt := IntToStr(GMaxActive)
  else
    Dflt := 'default';
  WriteLn('  max-active    ' + Dflt);
  WriteLn('  timeout-ms    ' + IntToStr(GTimeoutMs));
  WriteLn('  max-seconds   ' + IntToStr(GMaxSeconds));
  WriteLn('  scheduler     one (clients and server share it)');
end;

var
  Ok: Boolean;
begin
  if not ParseArgs() then
  begin
    PrintUsage();
    Halt(2);
  end;
  PrintConfig();
  Ok := True;
  if (GMode = 'on') or (GMode = 'both') then
    Ok := RunMode(True) and Ok;
  if (GMode = 'off') or (GMode = 'both') then
    Ok := RunMode(False) and Ok;
  if not Ok then
    Halt(1);
end.
