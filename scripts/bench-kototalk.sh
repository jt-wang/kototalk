#!/usr/bin/env bash
# KotoTalk `kotobench/1` mechanical benchmark & anti-cheat gate.
#
# Runs:
#   1. Deterministic latency/waterfall/pipelining/anti-cheat eval suite (`bench_waterfall_eval_test.dart`)
#   2. Optional live Android 250ms RSS+DMA-BUF memory snapshot when `--device` is passed
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FLUTTER="${FLUTTER_BIN:-flutter}"
OUT_DIR="${OUT_DIR:-$ROOT/build/kotobench}"
mkdir -p "$OUT_DIR"

COMMIT="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo dev)"
WITH_DEVICE=0
SERIAL=""
DURATION=5

while [[ $# -gt 0 ]]; do
  case "$1" in
    --device) WITH_DEVICE=1; shift ;;
    --serial) SERIAL="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [[ ! -f "$ROOT/.dart_tool/package_config.json" ]]; then
  echo "==> [0/3] flutter pub get"
  (cd "$ROOT" && "$FLUTTER" pub get)
fi

echo "==> [1/3] flutter analyze"
(cd "$ROOT" && "$FLUTTER" analyze --no-pub)

echo "==> [2/3] kotobench/1 waterfall + Speaker pipelining + hardware telemetry evals"
(cd "$ROOT" && "$FLUTTER" test --no-pub test/bench_waterfall_eval_test.dart)

if [[ "$WITH_DEVICE" -eq 1 ]]; then
  echo "==> [3/3] 250ms Android RSS + DMA-BUF memory snapshot (${DURATION}s)"
  MEM_OUT="$OUT_DIR/mem_${COMMIT}.json"
  ARGS=(--duration "$DURATION" --out "$MEM_OUT")
  [[ -n "$SERIAL" ]] && ARGS+=(--serial "$SERIAL")
  python3 "$ROOT/scripts/mem_sampler.py" "${ARGS[@]}"
  cat "$MEM_OUT"
else
  echo "==> [3/3] skipping live device mem_sampler (pass --device to sample connected Android/Pixel)"
fi

echo "KOTOBENCH_GATE_PASS commit=$COMMIT"
