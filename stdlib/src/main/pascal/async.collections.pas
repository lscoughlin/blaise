{
  Blaise - An Object Pascal Compiler
  Copyright (c) 2026 Graeme Geldenhuys
  SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
  Licensed under the Apache License v2.0 with Runtime Library Exception.
  See LICENSE file in the project root for full license terms.
}

{ IBlockingQueue<T> (with TBlockingQueue<T>) and IConcurrentDictionary<K,V>
  (with TConcurrentDictionary<K,V>).

  OWNERS: card C8 fills the queue, card C9 the dictionary (C9 starts after C8
  merges: one file).  FROZEN by card P0-3 (docs/concurrency-api.adoc).  Until
  then every method raises ENotImplemented.

  The timed forms have their own names (PutWithin, TakeWithin): the compiler
  picked the wrong overload for same-named methods of a generic interface
  that differ in return type (observed with the P0-3 compiler).

  Both are lock-based on the shared TMutex.  See the API document for the
  full contract of each operation. }

unit async.collections;

interface

uses
  SysUtils, async.errors, generics.collections, generics.defaults;

type
  IBlockingQueue<T> = interface
    { Wait for room, then add AItem.  Raises EQueueClosed when closed. }
    procedure Put(const AItem: T);
    { As Put, giving up after ATimeoutMs; False on timeout. }
    function PutWithin(const AItem: T; ATimeoutMs: Int32): Boolean;
    { Add AItem if there is room now; False when full or closed. }
    function TryPut(const AItem: T): Boolean;
    { Wait for an item.  Raises EQueueClosed when closed and drained. }
    function Take: T;
    { As Take, giving up after ATimeoutMs; False on timeout or when closed
      and drained. }
    function TakeWithin(ATimeoutMs: Int32; out AItem: T): Boolean;
    { Remove an item if one is there now; False when empty. }
    function TryTake(out AItem: T): Boolean;
    { End admission and wake every waiter.  Consumers drain what remains. }
    procedure Close;
    function GetClosed: Boolean;
    function GetCount: Int32;
    property Closed: Boolean read GetClosed;
    property Count: Int32 read GetCount;
  end;

  TBlockingQueue<T> = class(IBlockingQueue<T>)
  public
    { ACapacity > 0 is the bound. }
    constructor Create(ACapacity: Int32);
    destructor Destroy; override;
    procedure Put(const AItem: T);
    function PutWithin(const AItem: T; ATimeoutMs: Int32): Boolean;
    function TryPut(const AItem: T): Boolean;
    function Take: T;
    function TakeWithin(ATimeoutMs: Int32; out AItem: T): Boolean;
    function TryTake(out AItem: T): Boolean;
    procedure Close;
    function GetClosed: Boolean;
    function GetCount: Int32;
    property Closed: Boolean read GetClosed;
    property Count: Int32 read GetCount;
  end;

  IConcurrentDictionary<K, V> = interface
    { Insert when AKey is absent; True when inserted. }
    function PutIfAbsent(const AKey: K; const AValue: V): Boolean;
    { Replace the value of AKey with ANewValue when it equals AExpected;
      True when replaced. }
    function TryReplace(const AKey: K; const AExpected: V;
      const ANewValue: V): Boolean;
    { Remove AKey when its value equals AExpected; True when removed. }
    function TryRemove(const AKey: K; const AExpected: V): Boolean;
    { Read the value of AKey; False when absent. }
    function TryGet(const AKey: K; out AValue: V): Boolean;
    { A copy of the contents at one instant; the caller owns it. }
    function Snapshot: TDictionary<K, V>;
    function GetCount: Int32;
    property Count: Int32 read GetCount;
  end;

  { AValueComparer decides "equals" for TryReplace and TryRemove. }
  TConcurrentDictionary<K, V> = class(IConcurrentDictionary<K, V>)
  public
    constructor Create(AValueComparer: IEqualityComparer<V>);
    destructor Destroy; override;
    function PutIfAbsent(const AKey: K; const AValue: V): Boolean;
    function TryReplace(const AKey: K; const AExpected: V;
      const ANewValue: V): Boolean;
    function TryRemove(const AKey: K; const AExpected: V): Boolean;
    function TryGet(const AKey: K; out AValue: V): Boolean;
    function Snapshot: TDictionary<K, V>;
    function GetCount: Int32;
    property Count: Int32 read GetCount;
  end;

implementation

constructor TBlockingQueue<T>.Create(ACapacity: Int32);
begin
  inherited Create();
end;

destructor TBlockingQueue<T>.Destroy;
begin
  inherited Destroy();
end;

procedure TBlockingQueue<T>.Put(const AItem: T);
begin
  raise ENotImplemented.Create('TBlockingQueue.Put: owner card C8');
end;

function TBlockingQueue<T>.PutWithin(const AItem: T; ATimeoutMs: Int32): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TBlockingQueue.PutWithin: owner card C8');
end;

function TBlockingQueue<T>.TryPut(const AItem: T): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TBlockingQueue.TryPut: owner card C8');
end;

function TBlockingQueue<T>.Take: T;
begin
  raise ENotImplemented.Create('TBlockingQueue.Take: owner card C8');
end;

function TBlockingQueue<T>.TakeWithin(ATimeoutMs: Int32; out AItem: T): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TBlockingQueue.TakeWithin: owner card C8');
end;

function TBlockingQueue<T>.TryTake(out AItem: T): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TBlockingQueue.TryTake: owner card C8');
end;

procedure TBlockingQueue<T>.Close;
begin
  raise ENotImplemented.Create('TBlockingQueue.Close: owner card C8');
end;

function TBlockingQueue<T>.GetClosed: Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TBlockingQueue.GetClosed: owner card C8');
end;

function TBlockingQueue<T>.GetCount: Int32;
begin
  Result := 0;
  raise ENotImplemented.Create('TBlockingQueue.GetCount: owner card C8');
end;

constructor TConcurrentDictionary<K, V>.Create(
  AValueComparer: IEqualityComparer<V>);
begin
  inherited Create();
end;

destructor TConcurrentDictionary<K, V>.Destroy;
begin
  inherited Destroy();
end;

function TConcurrentDictionary<K, V>.PutIfAbsent(const AKey: K;
  const AValue: V): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TConcurrentDictionary.PutIfAbsent: owner card C9');
end;

function TConcurrentDictionary<K, V>.TryReplace(const AKey: K;
  const AExpected: V; const ANewValue: V): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TConcurrentDictionary.TryReplace: owner card C9');
end;

function TConcurrentDictionary<K, V>.TryRemove(const AKey: K;
  const AExpected: V): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TConcurrentDictionary.TryRemove: owner card C9');
end;

function TConcurrentDictionary<K, V>.TryGet(const AKey: K;
  out AValue: V): Boolean;
begin
  Result := False;
  raise ENotImplemented.Create('TConcurrentDictionary.TryGet: owner card C9');
end;

function TConcurrentDictionary<K, V>.Snapshot: TDictionary<K, V>;
begin
  Result := nil;
  raise ENotImplemented.Create('TConcurrentDictionary.Snapshot: owner card C9');
end;

function TConcurrentDictionary<K, V>.GetCount: Int32;
begin
  Result := 0;
  raise ENotImplemented.Create('TConcurrentDictionary.GetCount: owner card C9');
end;

end.
