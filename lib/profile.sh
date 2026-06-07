#!/usr/bin/env bash
#
# lib/profile.sh — named, non-secret configuration profiles (aws-cli style).
#
# Profiles live in ~/.config/pcfcensus/profiles/<name>.env (mode 600) and hold
# only non-secret settings: endpoints, usernames/client-ids, scope, thresholds,
# and which SOURCE each password comes from (prompt|env|keyring). Passwords,
# client secrets, and tokens are NEVER written to a profile.
#
# Sourced by pcfcensus; requires lib/common.sh.

# Keys that may be persisted to a profile: every CONFIG_KEY that is not a secret,
# plus PASSWORD_SOURCE.
profile_persist_keys() {
  local k s skip
  for k in "${CONFIG_KEYS[@]}"; do
    skip=0
    for s in "${SECRET_KEYS[@]}"; do [ "$k" = "$s" ] && { skip=1; break; }; done
    [ "$skip" -eq 0 ] && printf '%s\n' "$k"
  done
  printf 'PASSWORD_SOURCE\n'
}

# configure_apply <name> KEY=VAL [KEY=VAL ...] : non-interactive profile write.
# Merges into any existing profile; refuses to persist secret keys.
configure_apply() {
  local name="$1"; shift
  local dir; dir="$(pcfcensus_profiles_dir)"; mkdir -p "$dir"; chmod 700 "$dir" 2>/dev/null || true
  local file; file="$(pcfcensus_profile_file "$name")"

  declare -A vals=()
  # seed from existing profile so --set merges rather than truncates
  if [ -f "$file" ]; then
    local line k v
    while IFS= read -r line; do
      case "$line" in ''|\#*) continue;; esac
      k="${line%%=*}"; v="${line#*=}"; v="${v%\"}"; v="${v#\"}"
      vals["$k"]="$v"
    done <"$file"
  fi
  local pair key value s
  for pair in "$@"; do
    key="${pair%%=*}"; value="${pair#*=}"
    for s in "${SECRET_KEYS[@]}"; do
      [ "$key" = "$s" ] && die "Refusing to store secret '${key}' in a profile. Export it or use a keyring (PASSWORD_SOURCE=keyring)."
    done
    vals["$key"]="$value"
  done

  umask 077
  { printf '# pcfcensus profile: %s  (non-secret; do not add passwords)\n' "$name"
    local pk
    while IFS= read -r pk; do
      [ -n "${vals[$pk]:-}" ] && printf '%s="%s"\n' "$pk" "${vals[$pk]}"
    done < <(profile_persist_keys)
  } >"$file"
  chmod 600 "$file"
  ok "Wrote profile '${name}' -> ${file}"
}

# cmd_configure <name> : interactive profile creation (TTY).
cmd_configure() {
  local name="${1:-default}"
  info "Configuring profile '${name}' (non-secret values only; secrets are entered at run time)."
  local om_target om_user bosh_env bosh_client cf_api cf_user pwsrc
  _ask() { local prompt="$1" def="$2" var; printf '%s%s%s [%s]: ' "$C_BOLD" "$prompt" "$C_RST" "$def" >&2; read -r var; printf '%s' "${var:-$def}"; }

  om_target="$(_ask 'Ops Manager URL' "${OM_TARGET:-https://opsman.example.com}")"
  om_user="$(_ask 'Ops Manager username' "${OM_USERNAME:-pcfcensus-readonly}")"
  bosh_env="$(_ask 'BOSH director (IP/host)' "${BOSH_ENVIRONMENT:-}")"
  bosh_client="$(_ask 'BOSH client' "${BOSH_CLIENT:-pcfcensus_read}")"
  cf_api="$(_ask 'CF API endpoint' "${CF_API:-https://api.sys.example.com}")"
  cf_user="$(_ask 'CF username' "${CF_USERNAME:-pcfcensus-auditor}")"
  printf '%sPassword source%s (prompt|env|keyring) [prompt]: ' "$C_BOLD" "$C_RST" >&2; read -r pwsrc; pwsrc="${pwsrc:-prompt}"

  configure_apply "$name" \
    "OM_TARGET=${om_target}" "OM_USERNAME=${om_user}" \
    "BOSH_ENVIRONMENT=${bosh_env}" "BOSH_CLIENT=${bosh_client}" \
    "CF_API=${cf_api}" "CF_USERNAME=${cf_user}" \
    "PASSWORD_SOURCE=${pwsrc}"
  info "Next: pcfcensus --profile ${name} doctor   (then --dry-run)"
}

# profile_list : list configured profiles.
profile_list() {
  local dir; dir="$(pcfcensus_profiles_dir)"
  if [ ! -d "$dir" ] || [ -z "$(ls -A "$dir" 2>/dev/null)" ]; then
    info "No profiles yet. Create one: pcfcensus configure [NAME]"; return 0
  fi
  local f n
  for f in "$dir"/*.env; do
    [ -f "$f" ] || continue
    n="$(basename "$f" .env)"
    printf '%s\n' "$n"
  done
}

# profile_show <name> : print a profile (it contains no secrets by construction).
profile_show() {
  local name="${1:-default}" file; file="$(pcfcensus_profile_file "$name")"
  [ -f "$file" ] || die "$EX_USAGE" "Profile '${name}' not found (${file}). Create it: pcfcensus configure ${name}"
  printf '%s# profile: %s (%s)%s\n' "$C_BOLD" "$name" "$file" "$C_RST" >&2
  cat "$file"
}

# --- OS keyring (best-effort; optional) -------------------------------------
# Stores/reads a single secret blob per profile under a fixed service name.
# Linux: secret-tool (libsecret). macOS: security. Absent -> graceful no-op.
keyring_get() { # keyring_get <profile> [field]
  local p="$1" field="${2:-password}"
  if command -v secret-tool >/dev/null 2>&1; then
    secret-tool lookup service pcfcensus profile "$p" field "$field" 2>/dev/null
  elif command -v security >/dev/null 2>&1; then
    security find-generic-password -s "pcfcensus:${p}:${field}" -w 2>/dev/null
  fi
}
