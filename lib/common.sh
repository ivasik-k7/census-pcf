#!/usr/bin/env bash
#
# lib/common.sh — shared foundation for pcfcensus (PCF Census).
#
#   * configuration loading (.env / profile + env override)
#   * logging with secret redaction
#   * exit codes, output controls, temp-dir registry
#   * the schema accessor (share/schema.json is the single source of truth)
#   * small CSV/JSON helpers
#
# The READ-ONLY control-plane wrappers live in lib/{om,bosh,cf}_ro.sh — they are
# the central enforcement of the safety guarantee. This file holds everything
# that is plane-agnostic. It is sourced, never executed directly.

# --- Resolve paths ----------------------------------------------------------
# ROOT_DIR is the project root (parent of lib/).
LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
ROOT_DIR="$(cd -- "${LIB_DIR}/.." >/dev/null 2>&1 && pwd -P)"
BIN_DIR="${ROOT_DIR}/bin"
SCHEMA_FILE="${ROOT_DIR}/share/schema.json"

# Vendored control-plane CLIs (populated by ./setup.sh). These are pinned for
# reproducibility; the read-only guarantee is enforced by the wrappers, not by
# the choice of binary.
OM_BIN="${OM_BIN:-${BIN_DIR}/om}"
BOSH_BIN="${BOSH_BIN:-${BIN_DIR}/bosh}"
CF_BIN="${CF_BIN:-${BIN_DIR}/cf}"

# jq: prefer the vendored copy, but fall back to a system jq so the test suite
# and `doctor`/`config` work before ./setup.sh has run. (jq is not a
# control-plane tool, so this fallback does not weaken the safety guarantee.)
if [ -z "${JQ_BIN:-}" ]; then
  if [ -x "${BIN_DIR}/jq" ]; then JQ_BIN="${BIN_DIR}/jq"
  elif command -v jq >/dev/null 2>&1; then JQ_BIN="$(command -v jq)"
  else JQ_BIN="${BIN_DIR}/jq"; fi
fi

# --- Runtime preflight ------------------------------------------------------
# pcfcensus uses associative arrays and `${arr[@]+...}` guards that need bash 4+.
require_bash() {
  if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    echo "pcfcensus requires bash 4.0+ (found ${BASH_VERSION:-unknown})." >&2
    echo "  macOS: 'brew install bash' then run with that bash." >&2
    exit 1
  fi
}

# Full preflight for a LIVE scan path (needs the vendored tools). Fixture-mode
# scans only need jq, so the per-plane CLIs are checked lazily by the wrappers.
require_runtime() {
  require_bash
  [ -x "$JQ_BIN" ] || { echo "Missing required tool: jq. Run ./setup.sh first." >&2; exit 1; }
}

# --- Exit codes (documented in --help / README) -----------------------------
readonly EX_OK=0 EX_ERR=1 EX_USAGE=2 EX_CONN=3 EX_PARTIAL=4 EX_INTERRUPT=130
# Set when a non-fatal collector fails; makes `scan` exit EX_PARTIAL.
PCFCENSUS_PARTIAL=0
mark_partial() { PCFCENSUS_PARTIAL=1; }

# --- Output controls --------------------------------------------------------
# Verbosity: 0=quiet (errors only) · 1=normal · 2=verbose (debug to stderr).
PCFCENSUS_VERBOSITY=1
PCFCENSUS_NO_COLOR=0       # set by --no-color
PCFCENSUS_NO_PROGRESS=0    # set by --no-progress

# (Re)compute color codes. Color is OFF when: --no-color, $NO_COLOR is set, or
# stderr is not a TTY. Call again after parsing flags.
setup_colors() {
  if [ "$PCFCENSUS_NO_COLOR" -eq 0 ] && [ -z "${NO_COLOR:-}" ] && [ -t 2 ]; then
    C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
    C_BLU=$'\033[34m'; C_DIM=$'\033[2m'; C_BOLD=$'\033[1m'; C_RST=$'\033[0m'
  else
    C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_DIM=""; C_BOLD=""; C_RST=""
  fi
}
setup_colors

# --- Temp-dir registry (cleaned by the EXIT/INT/TERM trap in pcfcensus) ------
PCFCENSUS_TMPDIRS=()
register_tmp() { [ -n "${1:-}" ] && PCFCENSUS_TMPDIRS+=("$1"); return 0; }
cleanup_tmpdirs() {
  local d
  for d in ${PCFCENSUS_TMPDIRS[@]+"${PCFCENSUS_TMPDIRS[@]}"}; do [ -n "$d" ] && rm -rf "$d" 2>/dev/null; done
  return 0
}

# --- Raw resource archive ---------------------------------------------------
# Every read-only query the tool runs is also saved verbatim (redacted) under
# RUN_DIR/raw/<plane>/<name>.json so the foundation's resources are captured
# as-is, not only the curated schema tables. RAW_DIR is set by init_output when
# capture is enabled (default on; --no-raw disables).
RAW_DIR=""
raw_enabled() { [ "${PCFCENSUS_RAW:-1}" = "1" ]; }

# raw_save <plane> <name> <json> : persist a verbatim (redacted) copy.
# Defense-in-depth: refuse to write any resource whose NAME hints at secret
# material, even though the collectors never request such endpoints.
raw_save() {
  [ -n "${RAW_DIR:-}" ] || return 0
  local plane="$1" name="$2" json="$3" d
  case "$name" in
    *cred*|*password*|*secret*|*properties*|*manifest*|*_env*|*iaas*|*token*)
      dbg "raw: skipping potentially-sensitive resource '${name}'"; return 0 ;;
  esac
  d="${RAW_DIR}/${plane}"; mkdir -p "$d" 2>/dev/null || return 0
  printf '%s' "$(redact "$json")" >"${d}/${name}.json" 2>/dev/null || true
}

# raw_index : write RUN_DIR/raw/index.json listing captured files + byte sizes.
raw_index() {
  [ -n "${RAW_DIR:-}" ] && [ -d "$RAW_DIR" ] || return 0
  local f
  while IFS= read -r f; do
    printf '%s\t%s\n' "${f#"${RAW_DIR}"/}" "$(wc -c <"$f" | tr -d ' ')"
  done < <(find "$RAW_DIR" -type f -name '*.json' ! -name index.json | sort) \
    | "$JQ_BIN" -R -s 'split("\n") | map(select(length>0) | split("\t") | {file:.[0], bytes:(.[1]|tonumber)})' \
    >"${RAW_DIR}/index.json" 2>/dev/null || true
}

# --- Secret redaction -------------------------------------------------------
# Any string registered here is scrubbed from ALL log/console output.
REDACT_VALUES=()
redact_register() { [ -n "${1:-}" ] && REDACT_VALUES+=("$1"); return 0; }

redact() { # redact <string> -> scrubbed string
  local s="$1" v
  for v in ${REDACT_VALUES[@]+"${REDACT_VALUES[@]}"}; do
    [ -n "$v" ] && s="${s//"$v"/***REDACTED***}"
  done
  printf '%s' "$s"
}
redact_stream() { local line; while IFS= read -r line; do redact "$line"; printf '\n'; done; }

# --- Logging ----------------------------------------------------------------
# Human output -> stderr; stdout is reserved for machine data. RUN_LOG="" means
# console-only (used by --dry-run). Everything passes through redaction.
RUN_LOG=""
_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
_logfile() { [ -n "$RUN_LOG" ] || return 0; printf '%s [%s] %s\n' "$(_ts)" "$1" "$(redact "$2")" >>"$RUN_LOG"; }

info() { [ "$PCFCENSUS_VERBOSITY" -ge 1 ] && { local m; m="$(redact "$*")"; printf '%s[*]%s %s\n' "$C_BLU" "$C_RST" "$m" >&2; }; _logfile INFO "$*"; return 0; }
ok()   { [ "$PCFCENSUS_VERBOSITY" -ge 1 ] && { local m; m="$(redact "$*")"; printf '%s[+]%s %s\n' "$C_GRN" "$C_RST" "$m" >&2; }; _logfile INFO "$*"; return 0; }
warn() { local m; m="$(redact "$*")"; printf '%s[!]%s %s\n' "$C_YEL" "$C_RST" "$m" >&2; _logfile WARN "$*"; return 0; }
err()  { local m; m="$(redact "$*")"; printf '%spcfcensus:%s %s\n' "$C_RED" "$C_RST" "$m" >&2; _logfile ERROR "$*"; return 0; }
die()  { local code=1; if [[ "${1:-}" =~ ^[0-9]+$ ]]; then code="$1"; shift; fi; err "$*"; exit "$code"; }
usage_error() { err "$*"; printf 'Run '\''pcfcensus help'\'' or '\''pcfcensus <command> --help'\''.\n' >&2; exit "$EX_USAGE"; }
dbg()  { [ "$PCFCENSUS_VERBOSITY" -ge 2 ] && { local m; m="$(redact "$*")"; printf '%s[d]%s %s\n' "$C_DIM" "$C_RST" "$m" >&2; }; _logfile DEBUG "$*"; return 0; }
phase()    { [ "$PCFCENSUS_VERBOSITY" -ge 1 ] && { local m; m="$(redact "$*")"; printf '\n%s== %s ==%s\n' "$C_BOLD" "$m" "$C_RST" >&2; }; _logfile INFO "== $* =="; return 0; }
progress() { [ "$PCFCENSUS_NO_PROGRESS" -eq 0 ] && [ "$PCFCENSUS_VERBOSITY" -ge 1 ] && [ -t 2 ] && printf '%s    ... %s%s\r' "$C_DIM" "$(redact "$*")" "$C_RST" >&2; return 0; }

# --- Configuration ----------------------------------------------------------
# Known config keys. This is also the set whose pre-existing env values override
# a profile/.env (env > file). Secrets are included so they get env-override too,
# but they are NEVER written into a profile (see lib/profile.sh).
CONFIG_KEYS=(
  OM_TARGET OM_USERNAME OM_PASSWORD OM_CLIENT_ID OM_CLIENT_SECRET OM_SKIP_SSL_VALIDATION
  BOSH_ENVIRONMENT BOSH_CLIENT BOSH_CLIENT_SECRET BOSH_CA_CERT
  CF_API CF_USERNAME CF_PASSWORD CF_CLIENT_ID CF_CLIENT_SECRET CF_SKIP_SSL
  PROM_URL PROM_TOKEN
  SCOPE_ORG SCOPE_SPACE SCOPE_DEPLOYMENT SCOPE_APP_GLOB
  PERF_WINDOW_DAYS
  THRESHOLD_CERT_EXPIRY_DAYS THRESHOLD_QUOTA_PCT THRESHOLD_LARGE_APP_MB SINGLE_INSTANCE_POLICY
  THRESHOLD_DISK_PCT THRESHOLD_VM_SAT_PCT
  OUTPUT_DIR UPLOAD_DEST
)
# Secrets — registered for redaction during prepare_connection.
SECRET_KEYS=(OM_PASSWORD OM_CLIENT_SECRET BOSH_CLIENT_SECRET CF_PASSWORD CF_CLIENT_SECRET PROM_TOKEN UPLOAD_TOKEN)

# --- Config home & named profiles (aws-cli-style) ---------------------------
pcfcensus_config_home() { printf '%s/pcfcensus' "${XDG_CONFIG_HOME:-${HOME}/.config}"; }
pcfcensus_profiles_dir() { printf '%s/profiles' "$(pcfcensus_config_home)"; }
pcfcensus_profile_file() { printf '%s/%s.env' "$(pcfcensus_profiles_dir)" "${1:-default}"; }

# Defaults applied when neither env nor the config file provide a value.
config_defaults() {
  : "${OM_SKIP_SSL_VALIDATION:=false}"
  : "${CF_SKIP_SSL:=false}"
  : "${PERF_WINDOW_DAYS:=0}"                 # 0 = point-in-time only (no Prometheus window)
  : "${THRESHOLD_CERT_EXPIRY_DAYS:=30}"      # certs expiring within N days are high severity
  : "${THRESHOLD_QUOTA_PCT:=90}"             # org/space/app at/over this % of quota is flagged
  : "${THRESHOLD_LARGE_APP_MB:=4096}"        # app memory beyond this is a footprint risk
  : "${SINGLE_INSTANCE_POLICY:=warn}"        # warn|ignore — single-instance apps as a resilience risk
  : "${THRESHOLD_DISK_PCT:=80}"              # persistent disk usage% at/over this is flagged
  : "${THRESHOLD_VM_SAT_PCT:=85}"            # BOSH VM cpu/mem p95% at/over this is saturation
  : "${OUTPUT_DIR:=${ROOT_DIR}/output}"
}

# load_config <env-file> : source the file, but let pre-existing environment
# variables WIN over file values (env > file). CLI flags are applied later by
# the caller (CLI > env > file).
load_config() {
  local env_file="$1" k
  declare -gA __ENV_OVERRIDE=()
  for k in "${CONFIG_KEYS[@]}"; do
    [ -n "${!k+x}" ] && __ENV_OVERRIDE["$k"]="${!k}"
  done
  if [ -f "$env_file" ]; then
    # shellcheck disable=SC1090
    set -a; source "$env_file"; set +a
    dbg "Loaded config from ${env_file}"
  else
    warn "Config file not found: ${env_file} (relying on environment + defaults)"
  fi
  for k in "${!__ENV_OVERRIDE[@]}"; do
    printf -v "$k" '%s' "${__ENV_OVERRIDE[$k]}"
  done
  config_defaults
}

# --- Schema accessor (share/schema.json is the single source of truth) ------
# schema_keys <table>          -> "col1,col2,..." (CSV/JSON key order)
# schema_inventory_key <table> -> the key the table occupies in inventory.json
# schema_tables                -> all table names, one per line
schema_keys()          { "$JQ_BIN" -r --arg t "$1" '.tables[$t] // [] | join(",")' "$SCHEMA_FILE"; }
schema_inventory_key() { "$JQ_BIN" -r --arg t "$1" '.inventory_keys[$t] // $t' "$SCHEMA_FILE"; }
schema_tables()        { "$JQ_BIN" -r '.tables | keys[]' "$SCHEMA_FILE"; }

# --- JSON / CSV helpers ------------------------------------------------------
jq_ro() { "$JQ_BIN" "$@"; }

# json_to_csv <comma-separated-keys> : JSON array of flat objects on stdin ->
# CSV (header + rows) in the given key order. Missing keys / JSON null render as
# empty cells. Boolean false is preserved (do NOT use jq's `//`, which drops it).
json_to_csv() {
  local keys="$1"
  "$JQ_BIN" -r --arg keys "$keys" '
    ($keys | split(",")) as $k
    | ($k | @csv),
      ( .[]
        | . as $row
        | [ $k[] as $key | $row[$key] | if . == null then "" else . end ]
        | @csv )
  '
}

# write_table <out-dir> <table> : read a JSON array on stdin, write both
# <table>.json (the array, untouched) and <table>.csv (schema column order).
# One helper so every collector emits a schema-conformant pair the same way.
write_table() {
  local out="$1" table="$2" keys
  keys="$(schema_keys "$table")"
  "$JQ_BIN" '.' | tee "${out}/${table}.json" | json_to_csv "$keys" >"${out}/${table}.csv"
}

# csv_to_json : SIMPLE CSV (header row, no quoted/embedded commas) on stdin ->
# JSON array of objects. Blank and '#'-comment lines are skipped. Intended for
# the editable matrices/ files (controlled, comma-free values).
csv_to_json() {
  "$JQ_BIN" -R -s '
    (split("\n") | map(select((length > 0) and (startswith("#") | not)))) as $lines
    | if ($lines | length) < 1 then []
      else ($lines[0] | split(",")) as $h
        | $lines[1:]
        | map( split(",") as $r
               | reduce range(0; ($h | length)) as $i ({}; .[$h[$i]] = (($r[$i]) // "")) )
      end'
}

# csv_count_rows <file> : data rows (excludes header). 0 if file absent/empty.
csv_count_rows() {
  local f="$1"
  [ -f "$f" ] || { echo 0; return; }
  local n; n=$(wc -l <"$f"); n=$((n > 0 ? n - 1 : 0)); echo "$n"
}

# --- jq prelude shared by collectors ----------------------------------------
# Common derivations used across planes (date math, byte/percent helpers).
JQ_HELPERS='
  def n($x): ($x // 0);
  def pct($used; $total): if (($total // 0) | tonumber) <= 0 then null
                          else ((($used|tonumber) / ($total|tonumber)) * 1000 | floor) / 10 end;
  def round1: (. * 10 | floor) / 10;
  def round2: (. * 100 | floor) / 100;
  def days_until($iso; $now):
    if ($iso // "") == "" then null
    else ( ($iso | sub("\\.[0-9]+";"") | sub("Z$";"") + "Z" | fromdateiso8601) as $t
           | (($t - $now) / 86400 | floor) ) // null end;
  def days_since($iso; $now):
    if ($iso // "") == "" then null
    else ( ($iso | sub("\\.[0-9]+";"") | sub("Z$";"") + "Z" | fromdateiso8601) as $t
           | (($now - $t) / 86400 | floor) ) // null end;
'

# now_epoch : current time in epoch seconds (portable: GNU and BSD date).
now_epoch() { date -u +%s; }

# --- Attribution (industry-standard credit line in outputs) -----------------
PCFCENSUS_NAME="PCF Census"
PCFCENSUS_AUTHOR="Ivan Kovtun"
PCFCENSUS_YEAR="2026"
PCFCENSUS_LICENSE="Apache-2.0"
# credit_line : one-line attribution shown in help, `version`, run.log, reports.
#   e.g.  pcfcensus 0.1.0 — PCF Census · © 2026 Ivan Kovtun · Apache-2.0
credit_line() {
  printf 'pcfcensus %s — %s · © %s %s · %s' \
    "${PCFCENSUS_VERSION:-$(resolve_version)}" "$PCFCENSUS_NAME" \
    "$PCFCENSUS_YEAR" "$PCFCENSUS_AUTHOR" "$PCFCENSUS_LICENSE"
}

# resolve_version : git-describe versioning (tags are vX.Y.Z), else VERSION file.
resolve_version() {
  local base; base="$(cat "${ROOT_DIR}/VERSION" 2>/dev/null || echo 0.1.0)"
  if command -v git >/dev/null 2>&1 && git -C "$ROOT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    local desc; desc="$(git -C "$ROOT_DIR" describe --tags --dirty --always 2>/dev/null || true)"
    case "$desc" in
      v[0-9]*) printf '%s' "${desc#v}"; return ;;
      ?*)      printf '%s-g%s' "$base" "${desc#g}"; return ;;
    esac
  fi
  printf '%s' "$base"
}

# --- Tool presence / version helpers ----------------------------------------
om_present()   { [ -x "$OM_BIN" ]; }
bosh_present() { [ -x "$BOSH_BIN" ]; }
cf_present()   { [ -x "$CF_BIN" ]; }
jq_present()   { [ -x "$JQ_BIN" ] || command -v "$JQ_BIN" >/dev/null 2>&1; }
om_version_str()   { om_present   && "$OM_BIN" --version 2>/dev/null; }
bosh_version_str() { bosh_present && "$BOSH_BIN" --version 2>/dev/null | head -1; }
cf_version_str()   { cf_present   && "$CF_BIN" version 2>/dev/null | head -1; }
jq_version_str()   { "$JQ_BIN" --version 2>/dev/null; }

# sha256_of_file <file> -> hex digest (sha256sum or shasum).
sha256_of_file() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
  else die "Need sha256sum or shasum."; fi
}
