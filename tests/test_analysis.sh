#!/usr/bin/env bash
# Risk analysis + right-sizing + report assertions (offline, fixtures).
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "${HERE}/.." && pwd)"
source "${HERE}/lib.sh"
source "${ROOT}/lib/common.sh"
CLI="${ROOT}/pcfcensus"; FIX="${ROOT}/tests/fixtures"
JQ="$( [ -x "${ROOT}/bin/jq" ] && echo "${ROOT}/bin/jq" || command -v jq )"

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
"$CLI" --fixtures "$FIX" --output "$TMP" demo >/dev/null 2>&1
RUN="$(find "$TMP" -mindepth 1 -maxdepth 1 -type d | head -1)"
b() { "$JQ" -r "$1" "${RUN}/blockers.json"; }
has() { local d="$1" f="$2"; assert_eq "true" "$(b "[.[]|select(${f})]|length>0|tostring")" "$d"; }

echo "== blocker detection (all three planes) =="
has "cert expiring is high"          '.entity_type=="certificate" and .severity=="high"'
has "EOL stemcell flagged"           '.entity_type=="stemcell" and .severity=="high"'
has "EOL stack flagged"              '.entity_type=="stack" and .severity=="high"'
has "deprecated buildpack flagged"   '.entity_type=="buildpack"'
has "unhealthy BOSH instance"        '.blocker=="instance not running"'
has "crashed app flagged"            '.blocker=="crashed instances"'
has "started-but-0-running flagged"  '.blocker=="started but 0 running"'
has "failed service op flagged"      '.blocker=="last operation failed"'
has "service upgrade-available"      '.blocker=="service upgrade available"'
has "open egress SG (global) high"   '.entity_type=="security_group" and .severity=="high"'
has "tile drift flagged"             '.blocker | test("staged")'
has "org near quota flagged"         '.blocker=="org memory near/over quota"'
has "single-instance app flagged"    '.blocker=="single instance (no HA)"'
has "orphaned route flagged"         '.entity_type=="route"'
has "orphaned disk flagged"          '.entity_type=="orphaned_disk"'
has "app on EOL stack (high)"        '.blocker=="app on EOL stack" and .severity=="high"'
has "app on deprecated buildpack"    '.blocker=="app on deprecated/EOL buildpack"'
has "risky feature flag flagged"     '.entity_type=="feature_flag"'
has "persistent disk pressure"       '.entity_type=="persistent_disk" and .blocker=="persistent disk near full"'
has "VM saturation flagged"          '.blocker=="VM resource saturation"'

echo "== severity ordering + status mapping =="
assert_eq "high" "$(b '.[0].severity')" "highest severity sorts first"
assert_eq "blocked" "$(b '[.[]|select(.severity=="high")][0].status')" "high -> blocked status"
assert_eq "needs-work" "$(b '[.[]|select(.severity=="medium")][0].status')" "medium -> needs-work status"

echo "== EOL columns filled =="
assert_eq "eol" "$("$JQ" -r '[.[]|select(.os=="ubuntu-xenial")][0].eol' "${RUN}/stemcells.json")" "xenial stemcell eol filled"
assert_eq "eol" "$("$JQ" -r '[.[]|select(.name=="cflinuxfs3")][0].eol' "${RUN}/stacks.json")" "cflinuxfs3 stack eol filled"

echo "== right-sizing =="
assert_ok "app_rightsizing rows" test "$("$JQ" 'length' "${RUN}/app_rightsizing.json")" -ge 5
assert_eq "2" "$("$JQ" -r '[.[]|select(.app=="legacy-api")][0].rec_instances' "${RUN}/app_rightsizing.json")" "single-instance app -> recommend 2 (HA)"
assert_ok "vm_rightsizing rows" test "$("$JQ" 'length' "${RUN}/vm_rightsizing.json")" -ge 1

echo "== report rendered with attribution =="
assert_ok "summary.md exists" test -f "${RUN}/summary.md"
assert_ok "summary.html exists" test -f "${RUN}/summary.html"
assert_contains "$(cat "${RUN}/summary.md")"   "Ivan Kovtun" "summary.md carries attribution"
assert_contains "$(cat "${RUN}/summary.html")" "Readiness"   "summary.html has readiness section"
assert_contains "$(cat "${RUN}/run.log")"      "pcfcensus"   "run.log header has credit"
assert_contains "$(cat "${RUN}/summary.md")"   "Utilization hotspots" "report has hotspots section"
assert_contains "$(cat "${RUN}/summary.md")"   "Fleet by vm_type"     "report has vm_type rollup"

echo "== Prometheus p95 path (optional historical window) =="
TMP2="$(mktemp -d)"
PROM_URL="http://prom.example" PERF_WINDOW_DAYS=14 \
  "$CLI" --fixtures "$FIX" --output "$TMP2" demo >/dev/null 2>&1
RUN2="$(find "$TMP2" -mindepth 1 -maxdepth 1 -type d | head -1)"
fa() { "$JQ" -r '[.[]|select(.app=="frontend")][0]'"$1" "${RUN2}/app_utilization.json"; }
assert_eq "false" "$(fa '.insufficient_data')" "PROM_URL flips insufficient_data off for covered app"
assert_eq "27.5"  "$(fa '.cpu_pct_p95')"       "p95 cpu comes from Prometheus window"
assert_eq "360"   "$(fa '.mem_mb_p95')"        "p95 mem comes from Prometheus window"
assert_eq "14"    "$(fa '.window_days')"       "window_days reflects PERF_WINDOW_DAYS"
# an app with no prom data stays point-in-time/insufficient
assert_eq "true"  "$("$JQ" -r '[.[]|select(.app=="worker")][0].insufficient_data' "${RUN2}/app_utilization.json")" "uncovered app stays insufficient"
rm -rf "$TMP2"

finish
