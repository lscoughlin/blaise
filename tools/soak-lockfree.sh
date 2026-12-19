#!/usr/bin/env bash
# Soak driver for the lock-free collections (lane G, card G6, soak agent).
#
# Loops each soak suite under `timeout`: a hung worker trips the timeout
# instead of hanging the soak, and the iteration/suite it tripped is
# printed for the stop-and-report record (iteration, thread count, test
# output; do not retry more than three times alone).
#
# Usage (from the project root):
#   BLAISE_SOAK=1 is exported by this script; do not pre-set it.
#   tools/soak-lockfree.sh [--compiler BIN] [--iters N] [--timeout S]
#
#   --compiler BIN   blaise binary to build the runner with
#                    (default: compiler/target/blaise)
#   --iters N        soak iterations per suite (default: 20)
#   --timeout S      `timeout` seconds per suite run (default: 300)
#
# Suites (each is 8 OS threads, then 8 fibres on a TFiberPool):
#   TSoakRingTests TSoakQueueTests TSoakBlockingQueueTests TSoakDictTests
#
# A conservation mismatch in TSoakBlockingQueueTests (taken <> put, every
# value at most once, no hang) must be cross-checked against the G6b
# conservation-loss open item (rzbox 799/800, instrumented loop running),
# not treated as a new failure.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

BLAISE="compiler/target/blaise"
ITERS=20
TIMEOUT=300

while [ $# -gt 0 ]; do
  case "$1" in
    --compiler) BLAISE="$2"; shift 2 ;;
    --iters) ITERS="$2"; shift 2 ;;
    --timeout) TIMEOUT="$2"; shift 2 ;;
    *) echo "usage: $0 [--compiler BIN] [--iters N] [--timeout S]" >&2; exit 1 ;;
  esac
done

[ -x "$BLAISE" ] || { echo "error: $BLAISE not found — build it first" >&2; exit 1; }
command -v timeout >/dev/null || { echo "error: timeout(1) not found" >&2; exit 1; }

SUITES="TSoakRingTests TSoakQueueTests TSoakBlockingQueueTests TSoakDictTests"

# Build the test runner once; loop the binary (rebuilding per iteration
# would spend the soak compiling instead of soaking).
CACHE="$(mktemp -d)"
trap 'rm -rf "$CACHE"' EXIT
OUT="$CACHE/testrunner"
"$BLAISE" \
  --source "$ROOT/stdlib/src/test/pascal/testrunner.pas" \
  --output "$OUT" \
  --unit-path "$ROOT/stdlib/src/main/pascal" \
  --unit-path "$ROOT/compiler/src/main/pascal" \
  --unit-path "$ROOT/stdlib/src/test/pascal" \
  --unit-cache "$CACHE"

export BLAISE_SOAK=1
FAIL=0
for ((i = 1; i <= ITERS; i++)); do
  for suite in $SUITES; do
    echo "=== soak iteration $i/$ITERS: $suite ==="
    if timeout "$TIMEOUT" "$OUT" --suite "$suite"; then
      echo "--- PASS iteration $i: $suite"
    else
      rc=$?
      echo "*** FAIL iteration $i: $suite (exit $rc)" >&2
      FAIL=1
    fi
  done
done

if [ "$FAIL" -ne 0 ]; then
  echo "soak FAILED (see iteration lines above)" >&2
  exit 1
fi
echo "soak passed: $ITERS iterations x 4 suites"
