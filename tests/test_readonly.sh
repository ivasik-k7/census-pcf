#!/usr/bin/env bash
# Verifies the read-only safety guarantee at two levels, for all three planes:
#   1. Runtime: each wrapper refuses non-allowlisted verbs, and om/cf `curl` are
#      forced to GET (mutating method or request body is refused).
#   2. Static : no mutating verb appears in the code, and each control-plane
#      binary ($OM_BIN/$BOSH_BIN/$CF_BIN) is invoked ONLY from its wrapper.
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "${HERE}/.." && pwd)"
source "${HERE}/lib.sh"
source "${ROOT}/lib/common.sh"
source "${ROOT}/lib/om_ro.sh"
source "${ROOT}/lib/bosh_ro.sh"
source "${ROOT}/lib/cf_ro.sh"

echo "== read-only guard (runtime: verb allowlists) =="
assert_ok   "om allows curl"                 _om_verb_allowed curl
assert_ok   "om allows staged-products"      _om_verb_allowed staged-products
assert_fail "om refuses apply-changes"       _om_verb_allowed apply-changes
assert_fail "om refuses configure-product"   _om_verb_allowed configure-product
assert_fail "om refuses delete-installation" _om_verb_allowed delete-installation
assert_fail "om refuses credentials (secret)" _om_verb_allowed credentials
assert_fail "om refuses bosh-env (secret)"   _om_verb_allowed bosh-env

assert_ok   "bosh allows deployments"        _bosh_verb_allowed deployments
assert_ok   "bosh allows vms"                _bosh_verb_allowed vms
assert_fail "bosh refuses deploy"            _bosh_verb_allowed deploy
assert_fail "bosh refuses delete-deployment" _bosh_verb_allowed delete-deployment
assert_fail "bosh refuses recreate"          _bosh_verb_allowed recreate
assert_fail "bosh refuses run-errand"        _bosh_verb_allowed run-errand
assert_fail "bosh refuses ssh"               _bosh_verb_allowed ssh
assert_fail "bosh refuses cck"               _bosh_verb_allowed cck

assert_ok   "cf allows curl"                 _cf_verb_allowed curl
assert_ok   "cf allows orgs"                 _cf_verb_allowed orgs
assert_ok   "cf allows apps"                 _cf_verb_allowed apps
assert_fail "cf refuses push"                _cf_verb_allowed push
assert_fail "cf refuses delete"              _cf_verb_allowed delete
assert_fail "cf refuses scale"               _cf_verb_allowed scale
assert_fail "cf refuses bind-service"        _cf_verb_allowed bind-service
assert_fail "cf refuses run-task"            _cf_verb_allowed run-task
assert_fail "cf refuses set-env"             _cf_verb_allowed set-env

echo "== read-only guard (runtime: curl is GET-only) =="
assert_ok   "om curl plain GET ok"           _om_assert_get -s -p /api/v0/info
assert_fail "om curl -X POST refused"        _om_assert_get -p /x -X POST
assert_fail "om curl -d body refused"        _om_assert_get -p /x -d '{}'
assert_ok   "cf curl plain GET ok"           _cf_assert_get /v3/apps
assert_ok   "cf curl -X GET ok"              _cf_assert_get /v3/apps -X GET
assert_fail "cf curl -X DELETE refused"      _cf_assert_get /v3/apps/guid -X DELETE
assert_fail "cf curl -d body refused"        _cf_assert_get /v3/apps -d '{}'

# Wrappers must reject a mutating verb before any execution.
assert_fail "om_ro refuses apply-changes"    om_ro apply-changes
assert_fail "bosh_ro refuses deploy"         bosh_ro deploy x
assert_fail "cf_ro refuses push"             cf_ro push x

echo "== read-only guard (static analysis of code) =="
CODE_FILES=$(find "${ROOT}/lib" -name '*.sh'; echo "${ROOT}/pcfcensus")

# (a) Each control-plane binary is INVOKED ONLY inside its own wrapper.
# common.sh is exempt: it *defines* the *_BIN paths and the presence/version
# helpers (existence checks, not command invocations) — analogous to vminv's
# common.sh exemption. Everywhere else, the binary must not appear at all.
check_binary_chokepoint() { # <"$VAR" signature> <allowed-basename>
  local sig="$1" allowed="$2" offenders="" f
  for f in $CODE_FILES; do
    case "$f" in */"$allowed"|*/common.sh) continue ;; esac
    if grep -nE "$sig" "$f" 2>/dev/null | grep -vE '^\s*[0-9]+:\s*#' >/dev/null; then
      offenders="${offenders} $(basename "$f")"
    fi
  done
  assert_eq "" "$offenders" "${allowed%.sh} binary referenced only in common.sh + $(basename "$allowed")"
}
check_binary_chokepoint '"\$OM_BIN"'   om_ro.sh
check_binary_chokepoint '"\$BOSH_BIN"' bosh_ro.sh
check_binary_chokepoint '"\$CF_BIN"'   cf_ro.sh

# (b) No mutating verb token anywhere in non-comment code lines.
MUTATING='cf[[:space:]]+(push|delete|scale|stop|start|restart|restage|rename|create-|update-|set-|enable-|disable-|map-route|unmap-route|bind-|unbind-|run-task|ssh)|bosh[[:space:]]+(deploy|delete-|recreate|stop|start|restart|cck|run-errand|upload-|attach-disk|take-snapshot|update-cloud-config|update-runtime-config)|om[[:space:]]+(apply-changes|configure-|stage-product|delete-|unstage-|assign-|regenerate-|create-|update-)|credhub[[:space:]]+(set|delete|generate)'
hits=""
for f in $CODE_FILES; do
  # Strip comment-only lines; ignore the allowlist/guard definitions themselves
  # (they legitimately *name* forbidden verbs in order to refuse them).
  if grep -vE '^\s*#' "$f" \
     | grep -vE '(_ALLOW|_verb_allowed|REFUSED|MUTATING|did you mean|Did you mean|never (creates|writes)|delete, scale|push, delete)' \
     | grep -nE "$MUTATING" >/dev/null 2>&1; then
    hits="${hits} $(basename "$f")"
  fi
done
assert_eq "" "$hits" "no mutating control-plane verbs in code"

finish
