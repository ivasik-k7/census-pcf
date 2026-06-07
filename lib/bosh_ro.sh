#!/usr/bin/env bash
#
# lib/bosh_ro.sh — the READ-ONLY BOSH (`bosh`) wrapper.
#
# Deny-by-default allowlist of read-only bosh verbs. Every `bosh` invocation in
# the codebase goes through here. Mutators (deploy, delete-*, recreate, stop,
# start, restart, cck, run-errand, update-*-config, upload-*, ssh, scp,
# attach-disk, take-snapshot, …) are simply absent from the allowlist and so are
# refused before execution.
#
# Connection comes from the standard bosh environment variables the config set:
# BOSH_ENVIRONMENT, BOSH_CLIENT, BOSH_CLIENT_SECRET, BOSH_CA_CERT. Read commands
# are always asked for JSON (`--json`) by the collectors.
#
# Sourced by pcfcensus; requires lib/common.sh.

BOSH_RO_ALLOW=(
  environment env
  deployments deployment
  releases stemcells
  vms instances
  disks
  tasks task events
  cloud-config cpi-config runtime-config configs
  errands
  locks
)

_bosh_verb_allowed() { local v; for v in "${BOSH_RO_ALLOW[@]}"; do [ "$v" = "$1" ] && return 0; done; return 1; }

# bosh_ro <verb> [args...] : run a single read-only bosh command.
# NOTE: a bare `-d`/`--deployment` here is bosh's deployment SELECTOR, not a
# request body, so (unlike om/cf curl) it is allowed.
bosh_ro() {
  local verb="${1:-}"; shift || true
  _bosh_verb_allowed "$verb" || die "REFUSED non-read-only bosh verb: '${verb}'. pcfcensus is strictly read-only."
  [ -x "$BOSH_BIN" ] || die "$EX_CONN" "bosh not found at ${BOSH_BIN} (run ./setup.sh)"
  dbg "bosh ${verb} $*"
  # --non-interactive: never prompt; we only ever read.
  "$BOSH_BIN" --non-interactive "$verb" "$@"
}

# bosh_query <name> <verb> [args...] : named read-only query with fixture mode.
bosh_query() {
  local name="$1" verb="$2"; shift 2
  _bosh_verb_allowed "$verb" || die "REFUSED non-read-only bosh verb: '${verb}'. pcfcensus is strictly read-only."
  local out rc=0
  if [ -n "${PCFCENSUS_FIXTURES:-}" ]; then
    local f="${PCFCENSUS_FIXTURES}/${name}.json"
    [ -f "$f" ] || die "Fixture not found: ${f}"
    dbg "fixture ${name} (bosh ${verb})"; out="$(cat "$f")"
  else
    out="$(bosh_ro "$verb" "$@")" || rc=$?
  fi
  raw_save bosh "$name" "$out"
  printf '%s' "$out"
  return "$rc"
}
