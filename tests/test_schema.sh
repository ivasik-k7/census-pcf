#!/usr/bin/env bash
# share/schema.json is the single source of truth for output columns. This test
# proves it is well-formed and self-consistent (every table maps to an inventory
# key; column lists are non-empty and unique).
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "${HERE}/.." && pwd)"
source "${HERE}/lib.sh"
source "${ROOT}/lib/common.sh"

echo "== schema.json well-formed =="
assert_ok "schema is valid JSON" "$JQ_BIN" -e . "$SCHEMA_FILE"

tables="$("$JQ_BIN" -r '.tables | keys[]' "$SCHEMA_FILE")"
assert_ok "has tables" test -n "$tables"

# Every table has a non-empty, duplicate-free column list.
bad_cols="$("$JQ_BIN" -r '.tables | to_entries[] | select((.value|length)==0 or ((.value|unique|length) != (.value|length))) | .key' "$SCHEMA_FILE")"
assert_eq "" "$bad_cols" "every table has a non-empty, unique column list"

# Every table has an inventory_keys mapping.
missing_keys="$("$JQ_BIN" -r '(.tables|keys) - (.inventory_keys|keys) | .[]' "$SCHEMA_FILE")"
assert_eq "" "$missing_keys" "every table has an inventory_keys mapping"

# schema_keys / schema_inventory_key accessors return sane values.
assert_eq "name,guid,status,quota,space_count,app_count,memory_used_mb,memory_quota_mb" "$(schema_keys orgs)" "schema_keys orgs"
assert_eq "instances" "$(schema_inventory_key instances)" "schema_inventory_key instances"
assert_eq "appUtilization" "$(schema_inventory_key app_utilization)" "schema_inventory_key app_utilization"

finish
