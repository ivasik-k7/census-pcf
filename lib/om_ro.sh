#!/usr/bin/env bash
#
# lib/om_ro.sh — the READ-ONLY Ops Manager (`om`) wrapper.
#
# This is one of three central enforcement points of the safety guarantee.
# Only verbs on the allowlist may run (deny-by-default), and the `curl` verb is
# forced to HTTP GET — any -X POST|PUT|PATCH|DELETE or request body is refused.
# All `om` invocations in the codebase go through here, so the guarantee is
# enforced in exactly one chokepoint per plane.
#
# Credentials/target come from the standard om environment variables that the
# config already set: OM_TARGET, OM_USERNAME/OM_PASSWORD or
# OM_CLIENT_ID/OM_CLIENT_SECRET, OM_SKIP_SSL_VALIDATION.
#
# Sourced by pcfcensus; requires lib/common.sh.

# Read-only om verbs. Notably EXCLUDED: credentials / bosh-env (return secret
# values) and every apply-changes / configure-* / stage-* / delete-* mutator.
OM_RO_ALLOW=(
  curl
  staged-products deployed-products available-products
  pending-changes
  errands
  certificate-authorities
  installations
  diagnostic-report
)

_om_verb_allowed() { local v; for v in "${OM_RO_ALLOW[@]}"; do [ "$v" = "$1" ] && return 0; done; return 1; }

# Refuse any non-GET HTTP method or request body on `om curl`.
_om_assert_get() {
  local a
  while [ $# -gt 0 ]; do
    a="$1"
    case "$a" in
      -X|--request)
        shift; [ "${1:-GET}" = "GET" ] || die "REFUSED non-GET om curl method '${1:-}'. pcfcensus is strictly read-only." ;;
      -X=*|--request=*)
        [ "${a#*=}" = "GET" ] || die "REFUSED non-GET om curl method '${a#*=}'. pcfcensus is strictly read-only." ;;
      -d|--data|--data-*|-T|--upload-file|-F|--form)
        die "REFUSED om curl request body ('${a}'). pcfcensus issues read-only GETs only." ;;
      --data=*)
        die "REFUSED om curl request body. pcfcensus issues read-only GETs only." ;;
    esac
    shift
  done
}

# om_ro <verb> [args...] : run a single read-only om command.
om_ro() {
  local verb="${1:-}"; shift || true
  _om_verb_allowed "$verb" || die "REFUSED non-read-only om verb: '${verb}'. pcfcensus is strictly read-only."
  [ "$verb" = "curl" ] && _om_assert_get "$@"
  [ -x "$OM_BIN" ] || die "$EX_CONN" "om not found at ${OM_BIN} (run ./setup.sh)"
  dbg "om ${verb} $*"
  "$OM_BIN" "$verb" "$@"
}

# om_query <name> <verb> [args...] : a named read-only query. In fixture mode
# (PCFCENSUS_FIXTURES set) it returns the canned JSON at $FIXTURES/<name>.json
# instead of contacting Ops Manager. The verb is validated against the allowlist
# in BOTH modes, so tests exercise the guard.
om_query() {
  local name="$1" verb="$2"; shift 2
  _om_verb_allowed "$verb" || die "REFUSED non-read-only om verb: '${verb}'. pcfcensus is strictly read-only."
  [ "$verb" = "curl" ] && _om_assert_get "$@"
  local out rc=0
  if [ -n "${PCFCENSUS_FIXTURES:-}" ]; then
    local f="${PCFCENSUS_FIXTURES}/${name}.json"
    [ -f "$f" ] || die "Fixture not found: ${f}"
    dbg "fixture ${name} (om ${verb})"; out="$(cat "$f")"
  else
    out="$(om_ro "$verb" "$@")" || rc=$?
  fi
  raw_save opsman "$name" "$out"
  printf '%s' "$out"
  return "$rc"
}

# om_get <name> <api-path> : the common case — a read-only GET against the OM
# API, returned as JSON. e.g. om_get info /api/v0/info
om_get() { local name="$1" path="$2"; om_query "$name" curl -s -p "$path"; }
