#!/usr/bin/env bash
#
# lib/cf_ro.sh — the READ-ONLY Cloud Foundry (`cf`) wrapper.
#
# Deny-by-default allowlist of read-only cf verbs. The `curl` verb (the primary
# collection mechanism, against CAPI v3) is forced to HTTP GET — any
# -X POST|PUT|PATCH|DELETE or request body (-d/--data) is refused.
#
# Mutators (push, delete, scale, stop, start, restart, restage, rename,
# bind-service, create-*, update-*, set-*, enable-*, disable-*, map-route,
# unmap-route, ssh, run-task, …) are absent from the allowlist and refused
# before execution. Every `cf` invocation in the codebase goes through here.
#
# Authentication is performed once via `cf_login` (read-scoped UAA user or
# client) and cached in a private CF_HOME for the run.
#
# Sourced by pcfcensus; requires lib/common.sh.

# Read-only cf verbs. `curl` covers the breadth via CAPI v3 GETs; the typed
# read commands are convenience fallbacks. (Login/auth/target are not data
# mutations and are needed to read.)
CF_RO_ALLOW=(
  curl
  api target
  orgs org org-users
  spaces space space-users
  apps app app-instances
  services service service-keys
  service-brokers
  marketplace service-access
  routes
  domains
  buildpacks stacks stack
  org-quotas org-quota space-quotas space-quota quotas quota
  security-groups security-group running-security-groups staging-security-groups
  feature-flags feature-flag
  isolation-segments
  events
)

_cf_verb_allowed() { local v; for v in "${CF_RO_ALLOW[@]}"; do [ "$v" = "$1" ] && return 0; done; return 1; }

# Refuse any non-GET HTTP method or request body on `cf curl`.
_cf_assert_get() {
  local a
  while [ $# -gt 0 ]; do
    a="$1"
    case "$a" in
      -X|--method)
        shift; [ "${1:-GET}" = "GET" ] || die "REFUSED non-GET cf curl method '${1:-}'. pcfcensus is strictly read-only." ;;
      -X=*|--method=*)
        [ "${a#*=}" = "GET" ] || die "REFUSED non-GET cf curl method '${a#*=}'. pcfcensus is strictly read-only." ;;
      -d|--data|-F|--form|-T|--upload-file)
        die "REFUSED cf curl request body ('${a}'). pcfcensus issues read-only GETs only." ;;
      -d=*|--data=*)
        die "REFUSED cf curl request body. pcfcensus issues read-only GETs only." ;;
    esac
    shift
  done
}

# cf_ro <verb> [args...] : run a single read-only cf command.
cf_ro() {
  local verb="${1:-}"; shift || true
  _cf_verb_allowed "$verb" || die "REFUSED non-read-only cf verb: '${verb}'. pcfcensus is strictly read-only."
  [ "$verb" = "curl" ] && _cf_assert_get "$@"
  [ -x "$CF_BIN" ] || die "$EX_CONN" "cf not found at ${CF_BIN} (run ./setup.sh)"
  dbg "cf ${verb} $*"
  "$CF_BIN" "$verb" "$@"
}

# cf_query <name> <verb> [args...] : named read-only query with fixture mode.
cf_query() {
  local name="$1" verb="$2"; shift 2
  _cf_verb_allowed "$verb" || die "REFUSED non-read-only cf verb: '${verb}'. pcfcensus is strictly read-only."
  [ "$verb" = "curl" ] && _cf_assert_get "$@"
  local out rc=0
  if [ -n "${PCFCENSUS_FIXTURES:-}" ]; then
    local f="${PCFCENSUS_FIXTURES}/${name}.json"
    [ -f "$f" ] || die "Fixture not found: ${f}"
    dbg "fixture ${name} (cf ${verb})"; out="$(cat "$f")"
  else
    out="$(cf_ro "$verb" "$@")" || rc=$?
  fi
  raw_save cf "$name" "$out"
  printf '%s' "$out"
  return "$rc"
}

# cf_get <name> <api-path> : a read-only CAPI v3 GET, returned as JSON.
#   e.g. cf_get info /v3/info
cf_get() { local name="$1" path="$2"; cf_query "$name" curl "$path" -X GET; }

# cf_get_paginated <name> <api-path> : follow CAPI v3 pagination.next, returning
# a single JSON array of all .resources across pages. In fixture mode it just
# returns the named fixture's .resources (fixtures are single-page).
cf_get_paginated() {
  local name="$1" path="$2"
  if [ -n "${PCFCENSUS_FIXTURES:-}" ]; then
    cf_query "$name" curl "$path" -X GET | "$JQ_BIN" '.resources // []'
    return 0
  fi
  local sep="?"; case "$path" in *\?*) sep="&";; esac
  local next="${path}${sep}per_page=100" page acc='[]'
  while [ -n "$next" ] && [ "$next" != "null" ]; do
    page="$(cf_ro curl "$next" -X GET)" || return 1
    acc="$("$JQ_BIN" -n --argjson a "$acc" --argjson p "$page" '$a + ($p.resources // [])')"
    next="$("$JQ_BIN" -r '.pagination.next.href // empty' <<<"$page")"
    # CAPI returns absolute hrefs; cf curl wants a path — strip scheme/host.
    [ -n "$next" ] && next="/${next#*://*/}"
  done
  raw_save cf "$name" "$acc"
  printf '%s' "$acc"
}
