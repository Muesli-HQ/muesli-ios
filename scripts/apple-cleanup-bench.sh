#!/usr/bin/env bash
# Run the debug Apple Intelligence cleanup benchmark on a physical iPhone.
#
# Copies an input JSONL file (one {"id","text","app_context"} object per line)
# into the MuesliDev app, launches it with --muesli-apple-cleanup-bench, waits
# for it to finish, then copies results.jsonl back. Keep the phone unlocked
# with the app open: iOS rate-limits the model in the background.
#
# Usage: scripts/apple-cleanup-bench.sh --device-id ID --input FILE --out DIR [--skip-install] [--fresh]
set -euo pipefail

BUNDLE_ID="com.phequals7.muesli.ios.dev"
REMOTE_DIR="Documents/apple-cleanup-bench"
DEVICE_ID=""
INPUT=""
OUT_DIR=""
SKIP_INSTALL=0
FRESH=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --device-id) DEVICE_ID="$2"; shift 2 ;;
    --input) INPUT="$2"; shift 2 ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --skip-install) SKIP_INSTALL=1; shift ;;
    --fresh) FRESH=1; shift ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$DEVICE_ID" && -f "$INPUT" && -n "$OUT_DIR" ]] || { sed -n '2,10p' "$0"; exit 2; }
mkdir -p "$OUT_DIR"

copy_to() {
  xcrun devicectl device copy to --device "$DEVICE_ID" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE_ID" --source "$1" --destination "$2" >/dev/null
}
copy_from() {
  xcrun devicectl device copy from --device "$DEVICE_ID" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE_ID" --source "$1" --destination "$2" >/dev/null 2>&1
}

if [[ "$SKIP_INSTALL" -eq 0 ]]; then
  "$(dirname "$0")/ios-dev-test.sh" --dev --device-id "$DEVICE_ID" || true
fi

copy_to "$INPUT" "$REMOTE_DIR/input.jsonl"
if [[ "$FRESH" -eq 1 ]]; then
  empty="$(mktemp)"
  copy_to "$empty" "$REMOTE_DIR/results.jsonl"
  rm -f "$empty"
fi

echo "Launching the benchmark. Unlock the phone and keep MuesliDev open."
# A locked phone refuses the launch, so keep trying for up to 30 minutes.
for attempt in $(seq 1 120); do
  if xcrun devicectl device process launch --device "$DEVICE_ID" --terminate-existing \
    "$BUNDLE_ID" --muesli-apple-cleanup-bench >/dev/null 2>&1; then
    echo "$(date +%H:%M:%S) launched"
    break
  fi
  [[ "$attempt" -eq 120 ]] && { echo "Phone stayed locked; giving up." >&2; exit 1; }
  [[ "$attempt" -eq 1 ]] && echo "Phone is locked; waiting for it to be unlocked…"
  sleep 15
done

while true; do
  sleep 30
  if copy_from "$REMOTE_DIR/status.json" "$OUT_DIR/status.json"; then
    state="$(/usr/bin/python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); print(s["state"], s["completed"], "/", s["total"], s.get("detail", ""))' "$OUT_DIR/status.json")"
    echo "$(date +%H:%M:%S) $state"
    case "$state" in finished*|failed*) break ;; esac
  fi
done

copy_from "$REMOTE_DIR/results.jsonl" "$OUT_DIR/results.jsonl"
echo "Results: $OUT_DIR/results.jsonl"
