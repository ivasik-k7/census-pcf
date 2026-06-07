#!/usr/bin/env bash
# Verifies the raw/ resource archive: every read-only response captured as-is,
# an index, and the safety guarantee that no secret-bearing resource is written.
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
RAW="${RUN}/raw"

echo "== raw archive structure =="
assert_ok "raw/ exists"               test -d "$RAW"
assert_ok "raw/opsman exists"         test -d "${RAW}/opsman"
assert_ok "raw/bosh exists"           test -d "${RAW}/bosh"
assert_ok "raw/cf exists"             test -d "${RAW}/cf"
assert_ok "index.json exists"         test -f "${RAW}/index.json"
assert_ok "index.json valid JSON"     "$JQ" -e . "${RAW}/index.json"

echo "== as-is captures present =="
assert_ok "om info captured"          test -f "${RAW}/opsman/om_info.json"
assert_ok "om per-product errands"    test -f "${RAW}/opsman/om_errands_cf-abc123.json"
assert_ok "bosh instances captured"   test -f "${RAW}/bosh/bosh_instances.json"
assert_ok "cf apps captured"          test -f "${RAW}/cf/cf_apps.json"
assert_ok "cf per-app stats captured" test -f "${RAW}/cf/cf_app_stats_a-frontend.json"
# raw captures are the response verbatim (redacted) — byte-faithful to source
assert_eq "$("$JQ" -S '.' "${FIX}/cf_apps.json")" "$("$JQ" -S '.' "${RAW}/cf/cf_apps.json")" "cf_apps raw == source response (as-is)"
assert_eq "$("$JQ" -S '.' "${FIX}/om_info.json")" "$("$JQ" -S '.' "${RAW}/opsman/om_info.json")" "om_info raw == source (as-is)"
assert_eq "$("$JQ" -S '.' "${FIX}/bosh_instances.json")" "$("$JQ" -S '.' "${RAW}/bosh/bosh_instances.json")" "bosh_instances raw == source (as-is)"

echo "== extra (widened) coverage present =="
assert_ok "bosh cloud-config"         test -f "${RAW}/bosh/bosh_cloud_config.json"
assert_ok "bosh runtime-config"       test -f "${RAW}/bosh/bosh_runtime_config.json"
assert_ok "cf tasks"                  test -f "${RAW}/cf/cf_tasks.json"
assert_ok "cf deployments"            test -f "${RAW}/cf/cf_deployments.json"
assert_ok "om stemcell_assignments"   test -f "${RAW}/opsman/om_stemcell_assignments.json"

echo "== index reflects the archive =="
files_on_disk="$(find "$RAW" -type f -name '*.json' ! -name index.json | wc -l | tr -d ' ')"
files_in_index="$("$JQ" 'length' "${RAW}/index.json")"
assert_eq "$files_on_disk" "$files_in_index" "index counts every raw file"

echo "== SAFETY: no secret-bearing resource was written =="
bad="$(find "$RAW" -type f \( -iname '*cred*' -o -iname '*password*' -o -iname '*secret*' -o -iname '*properties*' -o -iname '*manifest*' -o -iname '*_env*' -o -iname '*iaas*' -o -iname '*token*' \) | wc -l | tr -d ' ')"
assert_eq "0" "$bad" "no secret-bearing filenames in raw/"
# raw_save must refuse a sensitive name even if a collector ever asked for one
GUARD="$(mktemp -d)"; RAW_DIR="$GUARD" raw_save opsman director_properties '{"iaas":"secret"}'
assert_eq "0" "$(find "$GUARD" -type f | wc -l | tr -d ' ')" "raw_save refuses a *properties* resource"
RAW_DIR="$GUARD" raw_save cf cf_apps '{"ok":true}'
assert_eq "1" "$(find "$GUARD" -type f | wc -l | tr -d ' ')" "raw_save writes a normal resource"
rm -rf "$GUARD"

echo "== --no-raw disables the archive =="
TMP2="$(mktemp -d)"
"$CLI" --fixtures "$FIX" --output "$TMP2" --no-raw demo >/dev/null 2>&1
RUN2="$(find "$TMP2" -mindepth 1 -maxdepth 1 -type d | head -1)"
assert_ok "no raw/ dir with --no-raw" bash -c "[ ! -d '${RUN2}/raw' ]"
assert_ok "tables still written with --no-raw" test -f "${RUN2}/apps.csv"
rm -rf "$TMP2"

finish
