#!/usr/bin/env bash
#
# lib/diagnostics.sh — `config` and `doctor` commands (both run fully offline;
# no Ops Manager / BOSH / CF contact). Secrets are never printed.
#
# Sourced by pcfcensus; requires lib/common.sh (and a prior load_config_*).

# Where will a secret come from for the current config? (no value, just source)
_secret_source() { # _secret_source <ENV_VAR_NAME>
  local var="$1"
  if [ -n "${!var:-}" ]; then printf 'env (%s set)' "$var"
  elif [ "${PASSWORD_SOURCE:-prompt}" = "keyring" ]; then printf 'OS keyring'
  else printf 'interactive prompt'; fi
}

_yn() { [ -n "${1:-}" ] && printf 'yes' || printf 'no'; }

# cmd_config : print the effective, resolved configuration + credential sources.
cmd_config() {
  printf '%s# Effective configuration%s\n' "$C_BOLD" "$C_RST"
  printf '  profile          : %s\n' "${PROFILE:-<none>}"
  printf '  config file      : %s\n' "${RESOLVED_CONFIG_FILE:-<none>}"
  echo
  printf '%s# Ops Manager%s\n' "$C_BOLD" "$C_RST"
  printf '  OM_TARGET        : %s\n' "${OM_TARGET:-<unset>}"
  printf '  OM_USERNAME      : %s\n' "${OM_USERNAME:-<unset>}"
  printf '  OM_CLIENT_ID     : %s\n' "${OM_CLIENT_ID:-<unset>}"
  printf '  OM secret source : %s\n' "$([ -n "${OM_CLIENT_ID:-}" ] && _secret_source OM_CLIENT_SECRET || _secret_source OM_PASSWORD)"
  printf '  skip TLS verify  : %s\n' "${OM_SKIP_SSL_VALIDATION:-false}"
  echo
  printf '%s# BOSH%s\n' "$C_BOLD" "$C_RST"
  printf '  BOSH_ENVIRONMENT : %s\n' "${BOSH_ENVIRONMENT:-<unset>}"
  printf '  BOSH_CLIENT      : %s\n' "${BOSH_CLIENT:-<unset>}"
  printf '  BOSH_CA_CERT     : %s\n' "${BOSH_CA_CERT:-<unset>}"
  printf '  BOSH secret src  : %s\n' "$(_secret_source BOSH_CLIENT_SECRET)"
  echo
  printf '%s# Cloud Foundry%s\n' "$C_BOLD" "$C_RST"
  printf '  CF_API           : %s\n' "${CF_API:-<unset>}"
  printf '  CF_USERNAME      : %s\n' "${CF_USERNAME:-<unset>}"
  printf '  CF_CLIENT_ID     : %s\n' "${CF_CLIENT_ID:-<unset>}"
  printf '  CF secret source : %s\n' "$([ -n "${CF_CLIENT_ID:-}" ] && _secret_source CF_CLIENT_SECRET || _secret_source CF_PASSWORD)"
  printf '  skip TLS verify  : %s\n' "${CF_SKIP_SSL:-false}"
  echo
  printf '%s# Scope / analysis%s\n' "$C_BOLD" "$C_RST"
  printf '  scope org/space  : %s / %s\n' "${SCOPE_ORG:-*}" "${SCOPE_SPACE:-*}"
  printf '  scope deployment : %s\n' "${SCOPE_DEPLOYMENT:-*}"
  printf '  scope app glob   : %s\n' "${SCOPE_APP_GLOB:-*}"
  printf '  perf window days : %s%s\n' "${PERF_WINDOW_DAYS:-0}" "$([ "${PERF_WINDOW_DAYS:-0}" = "0" ] && printf ' (point-in-time only)' || true)"
  printf '  prometheus URL   : %s\n' "${PROM_URL:-<unset>}"
  printf '  cert-expiry days : %s\n' "${THRESHOLD_CERT_EXPIRY_DAYS:-30}"
  printf '  quota %%          : %s\n' "${THRESHOLD_QUOTA_PCT:-90}"
  printf '  output dir       : %s\n' "${OUTPUT_DIR:-./output}"
  printf '  upload dest      : %s\n' "${UPLOAD_DEST:-<none>}"
  echo
  info "Secrets are never printed. Run 'pcfcensus doctor' for a go/no-go readiness check."
}

# cmd_doctor : tool/config/credential/output readiness with a clear verdict.
cmd_doctor() {
  local ready=1
  printf '%s================ pcfcensus doctor ================%s\n' "$C_BOLD" "$C_RST"

  printf '\n%s# Tools (./bin)%s\n' "$C_BOLD" "$C_RST"
  # Presence/version go through the helpers in common.sh so the control-plane
  # binaries are never referenced by name outside their wrappers.
  local t present ver v
  for t in om bosh cf jq; do
    case "$t" in
      om)   present=om_present;   ver=om_version_str;;
      bosh) present=bosh_present; ver=bosh_version_str;;
      cf)   present=cf_present;   ver=cf_version_str;;
      jq)   present=jq_present;   ver=jq_version_str;;
    esac
    if "$present"; then
      v="$("$ver" 2>/dev/null | head -1 || true)"; [ -n "$v" ] || v="present"
      printf '  %s[ok]%s %-5s %s\n' "$C_GRN" "$C_RST" "$t" "$v"
    else
      printf '  %s[--]%s %-5s missing — run ./setup.sh\n' "$C_RED" "$C_RST" "$t"
      [ "$t" = jq ] && ready=0   # jq is required even in fixture mode
    fi
  done

  printf '\n%s# Configuration%s\n' "$C_BOLD" "$C_RST"
  printf '  profile          : %s (%s)\n' "${PROFILE:-<none>}" "${RESOLVED_CONFIG_FILE:-<none>}"
  local p
  for p in "Ops Manager:OM_TARGET" "BOSH:BOSH_ENVIRONMENT" "Cloud Foundry:CF_API"; do
    local label="${p%%:*}" var="${p#*:}"
    if [ -n "${!var:-}" ] && [ "${!var}" != "https://opsman.example.com" ] && [ "${!var}" != "https://api.sys.example.com" ]; then
      printf '  %s[ok]%s %-14s %s\n' "$C_GRN" "$C_RST" "$label" "${!var}"
    else
      printf '  %s[!!]%s %-14s not configured (still placeholder/unset)\n' "$C_YEL" "$C_RST" "$label"
    fi
  done

  printf '\n%s# Credentials (source only — never the value)%s\n' "$C_BOLD" "$C_RST"
  printf '  Ops Manager : %s\n' "$([ -n "${OM_CLIENT_ID:-}" ] && _secret_source OM_CLIENT_SECRET || _secret_source OM_PASSWORD)"
  printf '  BOSH        : %s\n' "$(_secret_source BOSH_CLIENT_SECRET)"
  printf '  Cloud Foundry: %s\n' "$([ -n "${CF_CLIENT_ID:-}" ] && _secret_source CF_CLIENT_SECRET || _secret_source CF_PASSWORD)"

  printf '\n%s# Output%s\n' "$C_BOLD" "$C_RST"
  local odir="${OUTPUT_DIR:-./output}"
  if mkdir -p "$odir" 2>/dev/null && [ -w "$odir" ]; then
    printf '  %s[ok]%s writable: %s\n' "$C_GRN" "$C_RST" "$odir"
  else
    printf '  %s[--]%s not writable: %s\n' "$C_RED" "$C_RST" "$odir"; ready=0
  fi

  printf '\n%s==================================================%s\n' "$C_BOLD" "$C_RST"
  if [ "$ready" -eq 1 ]; then
    ok "Core readiness OK."
    echo "  Next: pcfcensus --dry-run        (read-only connectivity to each plane)"
    echo "        pcfcensus demo             (full pipeline on bundled sample data)"
  else
    warn "Not ready — address the items above, then re-run 'pcfcensus doctor'."
  fi
  [ "$ready" -eq 1 ]
}
