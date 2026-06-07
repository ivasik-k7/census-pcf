#!/usr/bin/env bash
#
# lib/schedule.sh — manage a recurring read-only scan+upload via the user crontab.
# Each schedule runs `pcfcensus schedule run --profile P`, which performs a full
# scan and (if UPLOAD_DEST is set) ships the run. Entries are tagged with a
# marker comment so pcfcensus only ever manages its own crontab lines.
#
# Sourced by pcfcensus; requires lib/common.sh.

# Five presets (cron expr | description). --preset N picks the Nth.
CRON_PRESETS=(
  "0 * * * *|hourly (top of the hour)"
  "*/15 * * * *|every 15 minutes"
  "0 2 * * *|daily at 02:00"
  "0 2 * * 1|weekly on Monday 02:00"
  "0 2 1 * *|monthly on the 1st 02:00"
)
_CRON_TAG="# pcfcensus-schedule"

_self_cmd() { # absolute path to the installed/located CLI
  if command -v pcfcensus >/dev/null 2>&1; then command -v pcfcensus; else printf '%s/pcfcensus' "$SELF_DIR"; fi
}

_crontab_read()  { crontab -l 2>/dev/null || true; }
_crontab_write() { local content="$1"; printf '%s\n' "$content" | crontab - ; }

schedule_list() {
  local lines; lines="$(_crontab_read | grep -F "$_CRON_TAG" || true)"
  if [ -z "$lines" ]; then info "No pcfcensus schedules installed."; return 0; fi
  printf '%s\n' "$lines" | sed 's/  *'"$_CRON_TAG"'.*//'
}

# schedule_add <profile> <cron-expr> <preset-index>
schedule_add() {
  local profile="${1:-default}" cron="${2:-}" preset="${3:-}"
  command -v crontab >/dev/null 2>&1 || die "crontab not available on this host."

  if [ -z "$cron" ] && [ -n "$preset" ]; then
    local idx=$(( preset - 1 ))
    [ "$idx" -ge 0 ] && [ "$idx" -lt "${#CRON_PRESETS[@]}" ] || die "Invalid --preset (1-${#CRON_PRESETS[@]})."
    cron="${CRON_PRESETS[$idx]%%|*}"
  fi
  if [ -z "$cron" ]; then
    if [ -t 0 ]; then
      echo "Choose a schedule:" >&2; local i=1 p
      for p in "${CRON_PRESETS[@]}"; do printf '  %d) %s\n' "$i" "${p#*|}" >&2; i=$((i+1)); done
      printf 'Preset [1-%d]: ' "${#CRON_PRESETS[@]}" >&2; read -r preset
      schedule_add "$profile" "" "$preset"; return $?
    fi
    die "Provide --cron \"EXPR\" or --preset N (1-${#CRON_PRESETS[@]})."
  fi

  local cmd line; cmd="$(_self_cmd)"
  line="${cron} ${cmd} schedule run --profile ${profile} >> \"\${HOME}/.pcfcensus-schedule.log\" 2>&1 ${_CRON_TAG}:${profile}"
  local current; current="$(_crontab_read | grep -vF "${_CRON_TAG}:${profile}" || true)"
  _crontab_write "$(printf '%s\n%s' "$current" "$line" | sed '/^$/d')"
  ok "Scheduled '${profile}': ${cron}"
  info "  Logs: \${HOME}/.pcfcensus-schedule.log    Manage: pcfcensus schedule list|remove"
}

# schedule_remove [profile] : remove one profile's schedule, or all if empty.
schedule_remove() {
  local profile="${1:-}"
  command -v crontab >/dev/null 2>&1 || die "crontab not available on this host."
  local match="$_CRON_TAG"; [ -n "$profile" ] && match="${_CRON_TAG}:${profile}"
  local current; current="$(_crontab_read | grep -vF "$match" || true)"
  _crontab_write "$(printf '%s' "$current" | sed '/^$/d')"
  ok "Removed pcfcensus schedule(s)${profile:+ for profile '$profile'}."
}
