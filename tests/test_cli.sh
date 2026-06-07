#!/usr/bin/env bash
# CLI contract: help/version, the read-only --dry-run against fixtures, the demo
# pipeline (offline), and stdout/stderr discipline (machine data only on stdout).
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "${HERE}/.." && pwd)"
source "${HERE}/lib.sh"
CLI="${ROOT}/pcfcensus"
FIX="${ROOT}/tests/fixtures"

echo "== version / help =="
assert_contains "$("$CLI" version 2>&1)" "pcfcensus" "version prints tool name"
assert_contains "$("$CLI" help 2>&1)"    "USAGE"     "help prints usage"
assert_contains "$("$CLI" help 2>&1)"    "scan"      "help lists scan"
assert_contains "$("$CLI" help 2>&1)"    "schedule"  "help lists schedule"
assert_contains "$("$CLI" --help 2>&1)"  "SAFETY"    "help states the safety guarantee"

echo "== usage errors =="
( "$CLI" frobnicate >/dev/null 2>&1 ); assert_eq "2" "$?" "unknown command -> exit 2"
assert_contains "$("$CLI" confgure 2>&1)" "Did you mean" "typo suggests a command"
assert_contains "$("$CLI" version 2>&1)"  "Ivan Kovtun"  "version shows attribution"
assert_contains "$("$CLI" --help 2>&1)"   "SAFETY"       "bare --help shows full usage"

echo "== dry-run (fixture mode, read-only) =="
out="$("$CLI" --fixtures "$FIX" --dry-run 2>&1)"; rc=$?
assert_eq "0" "$rc" "dry-run against fixtures exits 0"
assert_contains "$out" "Ops Manager" "dry-run reports Ops Manager"
assert_contains "$out" "BOSH"        "dry-run reports BOSH"
assert_contains "$out" "Cloud Foundry" "dry-run reports Cloud Foundry"

echo "== demo pipeline (offline) =="
tmp="$(mktemp -d)"
out="$("$CLI" --fixtures "$FIX" --output "$tmp" demo 2>/dev/null)"; rc=$?
assert_eq "0" "$rc" "demo exits 0"
run="$(find "$tmp" -maxdepth 1 -mindepth 1 -type d | head -1)"
JQ="$( [ -x "${ROOT}/bin/jq" ] && echo "${ROOT}/bin/jq" || command -v jq )"
assert_ok "demo wrote a run dir"        test -d "$run"
assert_ok "demo wrote inventory.json"   test -f "${run}/inventory.json"
assert_ok "inventory.json is valid JSON" "$JQ" -e . "${run}/inventory.json"
assert_contains "$(cat "${run}/inventory.json")" "\"tool\": \"pcfcensus\"" "inventory.json has meta.tool"

echo "== stdout discipline (--format json) =="
sout="$("$CLI" --fixtures "$FIX" --output "$tmp" --format json scan 2>/dev/null)"
assert_ok "scan --format json emits valid JSON on stdout" bash -c "printf '%s' '$sout' | { command -v jq >/dev/null && jq . >/dev/null; }"
rm -rf "$tmp"

finish
