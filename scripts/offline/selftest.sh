#!/usr/bin/env bash
# Local checks for the offline clip-suggest tool. Does not touch the official library.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLIP_SUGGEST="${SCRIPT_DIR}/clip_suggest.py"
EXPECTED_GATES="${SCRIPT_DIR}/expected/naf02-gates.json"

usage() {
  cat >&2 <<'EOF'
Usage: bash scripts/offline/selftest.sh --fixture-dir <readonly-naf02-dir>

  --fixture-dir <dir>  Required external read-only fixture directory containing
                       transcript_zh.json, point-listen.json, and extract.live.json.
                       Never falls back to in-repo fixtures/.
EOF
}

FIXTURE_DIR=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --fixture-dir)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "ERROR: --fixture-dir requires a directory path" >&2
        usage
        exit 2
      fi
      FIXTURE_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage
      exit 2
      ;;
  esac
done

if [[ -z "$FIXTURE_DIR" ]]; then
  echo "ERROR: --fixture-dir is required" >&2
  usage
  exit 2
fi

if [[ ! -d "$FIXTURE_DIR" ]]; then
  echo "ERROR: fixture directory does not exist: $FIXTURE_DIR" >&2
  exit 2
fi

for req in transcript_zh.json point-listen.json extract.live.json; do
  if [[ ! -f "$FIXTURE_DIR/$req" ]]; then
    echo "ERROR: missing required fixture file: $FIXTURE_DIR/$req" >&2
    exit 2
  fi
done

if [[ ! -f "$CLIP_SUGGEST" || ! -f "$EXPECTED_GATES" ]]; then
  echo "ERROR: missing clip_suggest.py or expected/naf02-gates.json under $SCRIPT_DIR" >&2
  exit 2
fi

TMP_DIR="$(mktemp -d /tmp/clip_suggest_selftest.XXXXXX)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

pass=0
fail=0

check() {
  local name="$1" expected="$2"
  shift 2
  set +e
  "$@" >"$TMP_DIR/stdout.log" 2>"$TMP_DIR/stderr.log"
  local code=$?
  set -e
  if [[ "$code" == "$expected" ]]; then
    echo "PASS $name (exit $code)"
    pass=$((pass + 1))
  else
    echo "FAIL $name (exit $code, expected $expected)"
    sed 's/^/  /' "$TMP_DIR/stderr.log" || true
    fail=$((fail + 1))
  fi
}

check default-off 2 python3 "$CLIP_SUGGEST" \
  --transcript "$FIXTURE_DIR/transcript_zh.json" \
  --point-listen "$FIXTURE_DIR/point-listen.json" \
  --out "$TMP_DIR/disabled-should-not-exist.json"

if [[ -e "$TMP_DIR/disabled-should-not-exist.json" ]]; then
  echo "FAIL default-off-no-file (unexpected output file created)"
  fail=$((fail + 1))
else
  echo "PASS default-off-no-file"
  pass=$((pass + 1))
fi

check help 0 python3 "$CLIP_SUGGEST" --help

check regress 0 python3 "$CLIP_SUGGEST" --enable --regress \
  --fixture-dir "$FIXTURE_DIR" \
  --out "$TMP_DIR/naf02-suggestion.json"

if python3 - "$TMP_DIR/naf02-suggestion-regression.json" "$EXPECTED_GATES" <<'PY'
import json, sys
reg = json.load(open(sys.argv[1], encoding="utf-8"))
exp = json.load(open(sys.argv[2], encoding="utf-8"))
obs = reg.get("observed", {})
for k in (
    "viewpoints",
    "before_half_open",
    "after_half_open",
    "before_half_close",
    "after_half_close",
    "overlap_pairs_before",
    "overlap_pairs_after_snap_only",
    "overlap_pairs_after_repair",
    "listen_picks_ids_changed",
):
    assert obs.get(k) == exp.get(k), f"gate mismatch {k}: {obs.get(k)} != {exp.get(k)}"
assert reg.get("listen_picks_ids_after") == exp.get("listen_picks_ids"), (
    f"listen_picks_ids mismatch: {reg.get('listen_picks_ids_after')} != {exp.get('listen_picks_ids')}"
)
assert reg.get("passed") is True, "regression report passed != True"
PY
then
  echo "PASS regress-gates-match"
  pass=$((pass + 1))
else
  echo "FAIL regress-gates-match"
  fail=$((fail + 1))
fi

check refuse-official-out 1 python3 "$CLIP_SUGGEST" --enable \
  --transcript "$FIXTURE_DIR/transcript_zh.json" \
  --point-listen "$FIXTURE_DIR/point-listen.json" \
  --out "$TMP_DIR/中文播客私人库/suggestion.json"

check refuse-overwrite 1 python3 "$CLIP_SUGGEST" --enable \
  --transcript "$FIXTURE_DIR/transcript_zh.json" \
  --point-listen "$FIXTURE_DIR/point-listen.json" \
  --out "$FIXTURE_DIR/point-listen.json"

echo "selftest passed=$pass failed=$fail"
exit "$fail"
