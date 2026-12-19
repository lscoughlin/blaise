#!/usr/bin/env bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/../../.." && pwd)"
compiler="${1:?pass the Blaise compiler path}"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/blaise-tlsstep.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$scratch/key.pem" \
  -out "$scratch/cert.pem" -days 2 -subj /CN=localhost \
  -addext subjectAltName=DNS:localhost,IP:127.0.0.1 >"$scratch/openssl.log" 2>&1
"$compiler" --source "$repo/stdlib/src/test/pascal/tlsstep_probe.pas" \
  --output "$scratch/probe" --unit-path "$repo/stdlib/src/main/pascal" \
  --unit-path "$repo/runtime/src/main/pascal" --unit-cache "$scratch/cache" \
  --rtl-cache "$scratch/rtl-cache"
for mode in good bad-host untrusted no-overlap close retry; do
  "$scratch/probe" "$scratch/cert.pem" "$scratch/key.pem" "$mode"
done
