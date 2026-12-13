#!/usr/bin/env bash
# A cached implementation can mention generic arguments its consumer cannot see.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
compiler=${1:-"$root/compiler/target/blaise"}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

compile() {
  "$compiler" --rtl-src "$root/compiler/src/main/pascal" \
    --unit-path "$root/stdlib/src/main/pascal" \
    --unit-path "$scratch" "$@"
}

cat > "$scratch/hiddengenericdep.pas" <<'PASCAL'
unit HiddenGenericDep;
interface
type TBox<T> = class
  Value: ^T;
end;
function Answer: Int;
implementation
type THidden = class end;
var HiddenValues: TBox<THidden>;
procedure AcceptHidden(const AValues: TBox<THidden>);
begin end;
function Answer: Int;
begin
  Result := 42;
end;
end.
PASCAL

cat > "$scratch/usehiddengenericdep.pas" <<'PASCAL'
program UseHiddenGenericDep;
uses HiddenGenericDep;
begin
  WriteLn(Answer());
end.
PASCAL

compile --source "$scratch/hiddengenericdep.pas" --output "$scratch/hiddengenericdep.o"
mv "$scratch/hiddengenericdep.pas" "$scratch/hiddengenericdep.source"
compile --source "$scratch/usehiddengenericdep.pas" --output "$scratch/consumer"
output=$("$scratch/consumer")
if [[ "$output" != 42 ]]; then
  printf 'Expected warm consumer stdout 42, got %s\n' "$output" >&2
  exit 1
fi
printf 'WARM_PRIVATE_GENERICS_OK\n'
