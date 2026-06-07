#!/usr/bin/env bash
#
# lib/collect_metrics.sh — utilization / right-sizing data (read-only).
#
#   app_instances.{json,csv}   per-instance state + cpu/mem/disk (cf process stats)
#   app_utilization.{json,csv} per-app rollup (avg/peak/p95) + allocated-vs-used
#   vm_utilization.{json,csv}  per-BOSH-instance vitals (cpu/mem/swap/disk/load)
#
# PCF has no built-in long-term TSDB, so this defaults to POINT-IN-TIME metrics
# and flags entities lacking history with insufficient_data (mirrors vminv). If
# PROM_URL is set, a PERF_WINDOW_DAYS window could be used for true p95; absent
# it, peak==p95 from the single sample and insufficient_data=true.
#
# It also enriches apps.{json,csv} with instances_running / crashed_instances.
#
# Sourced by pcfcensus; requires lib/common.sh + lib/cf_ro.sh + lib/bosh_ro.sh.

# jq: extract the leading numeric percentage from a bosh vitals cell like
# "45% (3.6 GB)" or "12.5%" -> number, else null.
JQ_PCT='def pctnum: (. // "" | tostring | (capture("(?<n>[0-9.]+)%") | .n | tonumber)? // null);'

collect_metrics() {
  local out="$1"
  # Base is always point-in-time (insufficient history); per-app Prometheus data,
  # when present, flips an individual app's insufficient_data to false.
  local insufficient="true"
  local window="${PERF_WINDOW_DAYS:-0}"
  [ -n "${PROM_URL:-}" ] && info "Metrics: Prometheus window ${window}d (${PROM_URL})" || info "Metrics: point-in-time (cf stats + bosh vitals); set PROM_URL for historical p95."

  _metrics_cf  "$out" "$insufficient" "$window"
  _metrics_bosh "$out" "$insufficient" "$window"
  ok "Utilization: $(csv_count_rows "${out}/app_instances.csv") app instance(s), $(csv_count_rows "${out}/vm_utilization.csv") VM vital(s)"
}

# --- CF app stats -----------------------------------------------------------
_metrics_cf() {
  local out="$1" insufficient="$2" window="$3"
  [ -f "${out}/apps.json" ] || { printf '[]' | write_table "$out" app_instances; printf '[]' | write_table "$out" app_utilization; return 0; }

  local insts='[]' utils='[]' enrich='{}' guid org space name stats
  while IFS=$'\t' read -r guid org space name; do
    [ -n "$guid" ] || continue
    stats="$(cf_query "cf_app_stats_${guid}" curl "/v3/apps/${guid}/processes/web/stats" -X GET 2>/dev/null || echo '{}')"
    local prom='{}'; [ -n "${PROM_URL:-}" ] && prom="$(_prom_app_p95 "$guid")"
    # per-instance rows
    insts="$("$JQ_BIN" -n --argjson acc "$insts" --argjson s "$stats" \
      --arg org "$org" --arg space "$space" --arg app "$name" '
      $acc + [ ($s.resources // [])[]
        | { org:$org, space:$space, app:$app,
            index:(.index // 0),
            state:(.state // "UNKNOWN"),
            uptime_days: (((.uptime // 0) / 86400) | floor),
            cpu_pct: (((.usage.cpu // 0) * 1000 | floor) / 10),
            mem_used_mb: (((.usage.mem // 0) / 1048576) | floor),
            mem_quota_mb: (((.mem_quota // 0) / 1048576) | floor),
            disk_used_mb: (((.usage.disk // 0) / 1048576) | floor),
            disk_quota_mb: (((.disk_quota // 0) / 1048576) | floor) } ]')"
    # per-app rollup
    utils="$("$JQ_BIN" -n --argjson acc "$utils" --argjson s "$stats" --argjson prom "$prom" \
      --arg org "$org" --arg space "$space" --arg app "$name" \
      --arg insf "$insufficient" --argjson win "$window" '
      ($s.resources // []) as $r
      | ($r | map((.usage.cpu // 0) * 100)) as $cpu
      | ($r | map((.usage.mem // 0) / 1048576)) as $mem
      | ($r | map((.usage.disk // 0) / 1048576)) as $disk
      | ( ($r[0].mem_quota // 0) / 1048576 ) as $memq
      | ($prom.cpu_p95 // null) as $pc
      | ($prom.mem_mb_p95 // null) as $pm
      | $acc + [ { org:$org, space:$space, app:$app,
          window_days:$win, samples:($r|length),
          insufficient_data:(if ($pc != null or $pm != null) then false else ($insf=="true") end),
          cpu_pct_avg: (if ($cpu|length)>0 then (($cpu|add)/($cpu|length)*10|floor)/10 else 0 end),
          cpu_pct_peak: (($cpu|max) // 0),
          cpu_pct_p95: ($pc // (($cpu|max) // 0)),
          mem_mb_avg: (if ($mem|length)>0 then (($mem|add)/($mem|length)|floor) else 0 end),
          mem_mb_peak: (($mem|max) // 0 | floor),
          mem_mb_p95: ($pm // (($mem|max) // 0 | floor)),
          mem_quota_mb: ($memq|floor),
          mem_pct_p95: (if $memq>0 then (($mem|max // 0)/$memq*100|floor) else null end),
          disk_mb_avg: (if ($disk|length)>0 then (($disk|add)/($disk|length)|floor) else 0 end),
          disk_mb_peak: (($disk|max) // 0 | floor),
          disk_mb_p95: (($disk|max) // 0 | floor),
          disk_quota_mb: (($r[0].disk_quota // 0)/1048576|floor) } ]')"
    # enrichment for apps.json: running / crashed counts
    enrich="$("$JQ_BIN" -n --argjson m "$enrich" --argjson s "$stats" --arg g "$guid" '
      $m + { ($g): { running: ([ ($s.resources // [])[] | select(.state=="RUNNING") ] | length),
                     crashed: ([ ($s.resources // [])[] | select(.state=="CRASHED") ] | length) } }')"
  done < <("$JQ_BIN" -r '.[] | "\(.guid)\t\(.org)\t\(.space)\t\(.name)"' "${out}/apps.json")

  printf '%s' "$insts" | write_table "$out" app_instances
  printf '%s' "$utils" | write_table "$out" app_utilization

  # rewrite apps with running/crashed filled in
  "$JQ_BIN" --argjson e "$enrich" '
    [ .[] | . + { instances_running: ($e[.guid].running // .instances_running),
                  crashed_instances: ($e[.guid].crashed // .crashed_instances) } ]' \
    "${out}/apps.json" | write_table "$out" apps
}

# --- BOSH vitals ------------------------------------------------------------
_metrics_bosh() {
  local out="$1" insufficient="$2" window="$3" vitals
  vitals="$(bosh_query bosh_vitals instances --details --vitals --json 2>/dev/null || echo '{}')"
  printf '%s' "$vitals" | "$JQ_BIN" --arg insf "$insufficient" --argjson win "$window" "${JQ_PCT}"'
    (.Tables[0].Rows // []) as $rows
    | [ $rows[]
        | (.instance // "/") as $i | ($i | split("/")) as $p
        | { deployment: (.deployment // ""),
            instance_group: ($p[0] // ""),
            index: (.index // ($p[1] // "")),
            window_days: $win, samples: 1, insufficient_data: ($insf=="true"),
            cpu_user_pct: ((.cpu_user // .vitals_cpu_user) | pctnum),
            cpu_sys_pct:  ((.cpu_sys  // .vitals_cpu_sys)  | pctnum),
            cpu_wait_pct: ((.cpu_wait // .vitals_cpu_wait) | pctnum),
            cpu_pct_p95: null,
            mem_pct_avg: ((.memory_usage // .vitals_memory_usage) | pctnum),
            mem_pct_peak: ((.memory_usage // .vitals_memory_usage) | pctnum),
            mem_pct_p95: ((.memory_usage // .vitals_memory_usage) | pctnum),
            swap_pct: ((.swap_usage // .vitals_swap_usage) | pctnum),
            disk_system_pct: ((.system_disk_usage // .vitals_system_disk_usage) | pctnum),
            disk_ephemeral_pct: ((.ephemeral_disk_usage // .vitals_ephemeral_disk_usage) | pctnum),
            disk_persistent_pct: ((.persistent_disk_usage // .vitals_persistent_disk_usage) | pctnum),
            load_1m: (.load // .vitals_load // "" | tostring | split(",")[0] | (tonumber? // null)) }
        | .cpu_pct_p95 = ((.cpu_user_pct // 0) + (.cpu_sys_pct // 0)) ]' \
    | write_table "$out" vm_utilization

  # enrich persistent_disks usage_pct from vitals (best-effort, by group+index)
  if [ -f "${out}/persistent_disks.json" ] && [ -f "${out}/vm_utilization.json" ]; then
    "$JQ_BIN" --slurpfile v "${out}/vm_utilization.json" '
      ( $v[0] | map({ (.deployment+"|"+.instance_group+"|"+(.index|tostring)): .disk_persistent_pct }) | add // {} ) as $pm
      | [ .[] | . + { usage_pct: ($pm[.deployment+"|"+.instance_group+"|"+(.index|tostring)] // .usage_pct) } ]' \
      "${out}/persistent_disks.json" | write_table "$out" persistent_disks
  fi
}

# --- Prometheus / Healthwatch (optional historical p95) ---------------------
# _prom_scalar <promql> : run an instant query, echo the scalar value (or empty).
# Read-only GET; PROM_TOKEN (Bearer) is honored and redacted.
_prom_scalar() {
  local q="$1" resp; local -a auth=()
  [ -n "${PROM_TOKEN:-}" ] && { auth=(-H "Authorization: Bearer ${PROM_TOKEN}"); redact_register "${PROM_TOKEN}"; }
  command -v curl >/dev/null 2>&1 || return 0
  resp="$(curl -fsSG "${auth[@]}" --data-urlencode "query=${q}" "${PROM_URL%/}/api/v1/query" 2>/dev/null || true)"
  printf '%s' "$resp" | "$JQ_BIN" -r '(.data.result[0].value[1] // empty)' 2>/dev/null
}

# _prom_app_p95 <app-guid> : {cpu_p95, mem_mb_p95} for an app over PERF_WINDOW_DAYS.
# The PromQL is template-driven (PROM_CPU_QUERY / PROM_MEM_QUERY) so it can match
# whatever exporter the foundation runs; %G% = app guid, %W% = window days.
# In fixture mode it reads prom_app_<guid>.json (so the path is unit-testable).
_prom_app_p95() {
  local guid="$1"
  if [ -n "${PCFCENSUS_FIXTURES:-}" ]; then
    cat "${PCFCENSUS_FIXTURES}/prom_app_${guid}.json" 2>/dev/null || echo '{}'
    return 0
  fi
  local w="${PERF_WINDOW_DAYS:-1}"; [ "$w" -gt 0 ] 2>/dev/null || w=1
  local cpuq="${PROM_CPU_QUERY:-quantile_over_time(0.95, cpu{app_guid=\"%G%\"}[%W%d])}"
  local memq="${PROM_MEM_QUERY:-quantile_over_time(0.95, memory{app_guid=\"%G%\"}[%W%d]) / 1048576}"
  cpuq="${cpuq//%G%/$guid}"; cpuq="${cpuq//%W%/$w}"
  memq="${memq//%G%/$guid}"; memq="${memq//%W%/$w}"
  local cpu mem; cpu="$(_prom_scalar "$cpuq")"; mem="$(_prom_scalar "$memq")"
  "$JQ_BIN" -n --argjson c "${cpu:-null}" --argjson m "${mem:-null}" \
    '{cpu_p95: (try ($c|tonumber) catch null), mem_mb_p95: (try ($m|tonumber) catch null)}'
}
