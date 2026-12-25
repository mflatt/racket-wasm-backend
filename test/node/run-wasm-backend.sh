#!/usr/bin/env bash
#
# Run wasm-backend-test.rktl under the WASM/node build: run-time compilation to
# WebAssembly, foreign calls and callbacks, and places.
#
# Runs the most recently built runtime (.work/runtime/racket.js) by default;
# set RACKET_WASM_JS to override. Like run-draw-stack.sh, this skips (exit 0)
# when a warm cache-hit build left no runtime there.

set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$here/../.." && pwd)"
racket_js="${RACKET_WASM_JS:-$repo_root/.work/runtime/racket.js}"

if [ ! -f "$racket_js" ]; then
  if [ -n "${RACKET_WASM_JS:-}" ]; then
    echo "racket.js not built: $racket_js" >&2
    exit 1
  fi
  echo "wasm-backend: SKIP (no runtime at $racket_js)"
  exit 0
fi

out="$(node "$racket_js" < "$here/wasm-backend-test.rktl" 2>&1)"
status=$?
echo "$out"

if [ "$status" -ne 0 ] || ! grep -q 'ALL DONE' <<<"$out" || grep -q 'FAIL' <<<"$out"; then
  echo "wasm-backend: FAIL (node exit $status)" >&2
  exit 1
fi
echo "wasm-backend: pass"
