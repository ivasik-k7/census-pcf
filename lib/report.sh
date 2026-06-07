#!/usr/bin/env bash
#
# lib/report.sh — human-readable assessment report (summary.md + summary.html).
#
# Reads the per-category JSON the collectors/analysis wrote and renders a
# self-contained report: estate totals, readiness (ready/needs-work/blocked),
# top blockers, certificates expiring soon, EOL summary, per-org / per-deployment
# rollups, and a right-sizing summary. Carries the attribution credit line.
#
# Sourced by pcfcensus; requires lib/common.sh.

generate_report() {
  local out="$1"
  info "Generating assessment report ..."
  local R; R="$(_report_stats "$out")"
  _report_md   "$out" "$R"
  _report_html "$out" "$R"
  ok "Report: ${out}/summary.md + summary.html"
}

_tj() { local j; j="$(cat "${1}/${2}.json" 2>/dev/null || true)"; [ -n "$j" ] && printf "%s" "$j" || echo "[]"; }

# Compute one stats object the renderers consume.
_report_stats() {
  local out="$1"
  "$JQ_BIN" -n \
    --argjson foundation "$(_tj "$out" foundation)" \
    --argjson products "$(_tj "$out" products)" \
    --argjson certs "$(_tj "$out" certificates)" \
    --argjson deployments "$(_tj "$out" deployments)" \
    --argjson instances "$(_tj "$out" instances)" \
    --argjson stemcells "$(_tj "$out" stemcells)" \
    --argjson orgs "$(_tj "$out" orgs)" \
    --argjson spaces "$(_tj "$out" spaces)" \
    --argjson apps "$(_tj "$out" apps)" \
    --argjson services "$(_tj "$out" services)" \
    --argjson stacks "$(_tj "$out" stacks)" \
    --argjson buildpacks "$(_tj "$out" buildpacks)" \
    --argjson blockers "$(_tj "$out" blockers)" \
    --argjson appru "$(_tj "$out" app_rightsizing)" \
    --argjson appu "$(_tj "$out" app_utilization)" \
    --argjson vmu "$(_tj "$out" vm_utilization)" \
    "${JQ_HELPERS}"'
    ( $blockers | group_by(.plane+"|"+.entity_type+"|"+.entity)
      | map({ worst: (if any(.[]; .severity=="high") then "blocked" else "needs-work" end) }) ) as $byentity
    | ($byentity | map(select(.worst=="blocked")) | length) as $blocked
    | ($byentity | map(select(.worst=="needs-work")) | length) as $needswork
    | ( ($apps|length) + ($instances|length) + ($services|length) + ($products|length) + ($stemcells|length) + ($certs|length) ) as $assessable
    | {
      foundation: ($foundation[0] // {}),
      counts: {
        products: ($products|length),
        deployments: ($deployments|length),
        bosh_instances: ($instances|length),
        bosh_unhealthy: ([ $instances[] | select((.process_state != "") and (.process_state != "running")) ] | length),
        stemcells: ($stemcells|length),
        orgs: ($orgs|length), spaces: ($spaces|length),
        apps: ($apps|length),
        apps_started: ([ $apps[] | select(.state=="STARTED") ] | length),
        apps_stopped: ([ $apps[] | select(.state=="STOPPED") ] | length),
        services: ($services|length)
      },
      memory: {
        allocated_mb: ([ $apps[] | (.memory_mb // 0) * (.instances_desired // 0) ] | add // 0),
        used_mb: ([ $appu[] | .mem_mb_p95 // 0 ] | add // 0)
      },
      readiness: { blocked:$blocked, needs_work:$needswork, ready: ([$assessable - $blocked - $needswork, 0] | max) },
      blockers_by_severity: ($blockers | group_by(.severity) | map({key:.[0].severity, value:length}) | from_entries),
      top_blockers: ($blockers[0:15]),
      certs_soon: ([ $certs[] | select(.days_remaining != null and .days_remaining < 90) ][0:15]),
      eol: ( [ ($stemcells[] | select(.eol=="eol" or .eol=="deprecated") | {kind:"stemcell", name:"\(.os)/\(.version)", status:.eol}),
               ($stacks[]    | select(.eol=="eol" or .eol=="deprecated") | {kind:"stack", name:.name, status:.eol}),
               ($buildpacks[]| select(.eol=="eol" or .eol=="deprecated") | {kind:"buildpack", name:.name, status:.eol}) ] ),
      by_org: ([ $orgs[] | {name, app_count, memory_used_mb, memory_quota_mb,
                            pct: (pct(.memory_used_mb; .memory_quota_mb)) } ] | sort_by(-(.app_count))),
      by_deployment: ([ $deployments[] | . as $d | {name:$d.name, instance_count:$d.instance_count,
                            unhealthy: ([ $instances[] | select(.deployment==$d.name and .process_state!="" and .process_state!="running") ] | length) } ]),
      by_vm_type: ($instances | group_by(.vm_type) | map({vm_type:.[0].vm_type, count:length}) | sort_by(-.count)),
      busy_apps: ([ $appu[] | {name:(.org+"/"+.space+"/"+.app), mem_pct:.mem_pct_p95, cpu:.cpu_pct_p95} ]
                  | map(select(.mem_pct != null)) | sort_by(-(.mem_pct))[0:5]),
      busy_vms: ([ $vmu[] | {name:(.deployment+"/"+.instance_group+"/"+(.index|tostring)), mem_pct:(.mem_pct_p95 // 0), cpu:(.cpu_pct_p95 // 0)} ]
                  | sort_by(-(.mem_pct))[0:5]),
      rightsizing: {
        downsize: ([ $appru[] | select(.note=="downsize candidate") ] | length),
        add_ha: ([ $appru[] | select(.rec_instances > .configured_instances) ] | length),
        no_history: ([ $appru[] | select(.basis=="allocated") ] | length)
      }
    }'
}

_report_md() {
  local out="$1" R="$2"; local md="${out}/summary.md"
  {
    printf '# PCF Census — Foundation Assessment\n\n'
    printf '_%s_\n\n' "$(credit_line)"
    printf 'Generated %s · run `%s`\n\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(basename "$out")"

    printf '## Foundation\n\n'
    "$JQ_BIN" -r '.foundation | "- Ops Manager: **\(.om_version // "?")**\n- BOSH director: **\(.director_version // "?")**\n- IaaS: **\(.iaas_type // "?")**\n- TLS mode: **\(.ssl_mode // "?")**\n- Pending changes: **\(.pending_changes // 0)**"' <<<"$R"
    printf '\n\n## Estate totals\n\n| Metric | Count |\n|---|---:|\n'
    "$JQ_BIN" -r '.counts | to_entries[] | "| \(.key) | \(.value) |"' <<<"$R"
    "$JQ_BIN" -r '"| app memory allocated (MB) | \(.memory.allocated_mb) |\n| app memory used p95 (MB) | \(.memory.used_mb) |"' <<<"$R"

    printf '\n## Readiness\n\n| Status | Entities |\n|---|---:|\n'
    "$JQ_BIN" -r '.readiness | "| ✅ ready | \(.ready) |\n| ⚠️ needs-work | \(.needs_work) |\n| ⛔ blocked | \(.blocked) |"' <<<"$R"

    printf '\n## Top blockers'
    "$JQ_BIN" -r '.blockers_by_severity as $s | " (high: \($s.high // 0), medium: \($s.medium // 0), low: \($s.low // 0))"' <<<"$R"
    printf '\n\n| Severity | Plane | Entity | Finding | Detail |\n|---|---|---|---|---|\n'
    "$JQ_BIN" -r '.top_blockers[] | "| \(.severity) | \(.plane) | \(.entity) | \(.blocker) | \(.detail) |"' <<<"$R"

    printf '\n## Certificates expiring soon\n\n| Location | Days remaining | Until |\n|---|---:|---|\n'
    "$JQ_BIN" -r '.certs_soon[] | "| \(.location) | \(.days_remaining) | \(.valid_until // "") |"' <<<"$R"

    printf '\n## EOL / unsupported\n\n| Kind | Name | Status |\n|---|---|---|\n'
    "$JQ_BIN" -r '.eol[] | "| \(.kind) | \(.name) | \(.status) |"' <<<"$R"

    printf '\n## Per-org rollup\n\n| Org | Apps | Mem used (MB) | Mem quota (MB) | %% |\n|---|---:|---:|---:|---:|\n'
    "$JQ_BIN" -r '.by_org[] | "| \(.name) | \(.app_count) | \(.memory_used_mb) | \(.memory_quota_mb) | \(.pct // "—") |"' <<<"$R"

    printf '\n## Per-deployment rollup\n\n| Deployment | Instances |\n|---|---:|\n'
    "$JQ_BIN" -r '.by_deployment[] | "| \(.name) | \(.instance_count) |"' <<<"$R"

    printf '\n## Fleet by vm_type\n\n| vm_type | Instances |\n|---|---:|\n'
    "$JQ_BIN" -r '.by_vm_type[] | "| \(.vm_type) | \(.count) |"' <<<"$R"

    printf '\n## Utilization hotspots (p95)\n\nBusiest apps by memory:\n\n| App | Mem %% | CPU %% |\n|---|---:|---:|\n'
    "$JQ_BIN" -r '.busy_apps[] | "| \(.name) | \(.mem_pct // "—") | \(.cpu // "—") |"' <<<"$R"
    printf '\nBusiest BOSH instances by memory:\n\n| Instance | Mem %% | CPU %% |\n|---|---:|---:|\n'
    "$JQ_BIN" -r '.busy_vms[] | "| \(.name) | \(.mem_pct) | \(.cpu) |"' <<<"$R"

    printf '\n## Right-sizing summary\n\n'
    "$JQ_BIN" -r '.rightsizing | "- Downsize candidates: **\(.downsize)**\n- Apps to add an instance for HA: **\(.add_ha)**\n- Sized on allocated capacity (no history): **\(.no_history)**"' <<<"$R"

    printf '\n\n---\n_%s_\n' "$(credit_line)"
  } >"$md"
}

_report_html() {
  local out="$1" R="$2"; local html="${out}/summary.html"
  {
    cat <<HEAD
<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="generator" content="pcfcensus">
<title>PCF Census — Assessment</title>
<style>
  body{font:14px/1.5 -apple-system,Segoe UI,Roboto,Helvetica,Arial,sans-serif;margin:2rem;color:#1b1f23;max-width:1100px}
  h1{margin-bottom:.2rem} .sub{color:#586069;margin:.2rem 0 1.5rem}
  h2{border-bottom:1px solid #e1e4e8;padding-bottom:.3rem;margin-top:2rem}
  table{border-collapse:collapse;width:100%;margin:.5rem 0 1rem;font-size:13px}
  th,td{border:1px solid #e1e4e8;padding:.35rem .6rem;text-align:left}
  th{background:#f6f8fa} td.n{text-align:right}
  .high{color:#fff;background:#cb2431} .medium{background:#ffd33d} .low{background:#dbedff}
  .pill{padding:.1rem .5rem;border-radius:10px;font-weight:600;font-size:12px}
  .ready{color:#22863a} .blocked{color:#cb2431} .needs{color:#b08800}
  footer{margin-top:2rem;color:#586069;border-top:1px solid #e1e4e8;padding-top:.5rem;font-size:12px}
</style></head><body>
<h1>PCF Census — Foundation Assessment</h1>
<div class="sub">$(credit_line) · generated $(date -u +%Y-%m-%dT%H:%M:%SZ) · run $(basename "$out")</div>
HEAD

    "$JQ_BIN" -r '.foundation |
      "<h2>Foundation</h2><table>" +
      "<tr><th>Ops Manager</th><td>\(.om_version // "?")</td></tr>" +
      "<tr><th>BOSH director</th><td>\(.director_version // "?")</td></tr>" +
      "<tr><th>IaaS</th><td>\(.iaas_type // "?")</td></tr>" +
      "<tr><th>TLS mode</th><td>\(.ssl_mode // "?")</td></tr>" +
      "<tr><th>Pending changes</th><td>\(.pending_changes // 0)</td></tr></table>"' <<<"$R"

    "$JQ_BIN" -r '"<h2>Readiness</h2><p>" +
      "<span class=\"pill ready\">✅ ready \(.readiness.ready)</span> " +
      "<span class=\"pill needs\">⚠️ needs-work \(.readiness.needs_work)</span> " +
      "<span class=\"pill blocked\">⛔ blocked \(.readiness.blocked)</span></p>"' <<<"$R"

    "$JQ_BIN" -r '"<h2>Estate totals</h2><table><tr><th>Metric</th><th>Count</th></tr>" +
      ([ .counts | to_entries[] | "<tr><th>\(.key)</th><td class=\"n\">\(.value)</td></tr>" ] | join("")) +
      "<tr><th>app memory allocated (MB)</th><td class=\"n\">\(.memory.allocated_mb)</td></tr>" +
      "<tr><th>app memory used p95 (MB)</th><td class=\"n\">\(.memory.used_mb)</td></tr></table>"' <<<"$R"

    "$JQ_BIN" -r '"<h2>Top blockers</h2><table><tr><th>Severity</th><th>Plane</th><th>Entity</th><th>Finding</th><th>Detail</th></tr>" +
      ([ .top_blockers[] | "<tr><td><span class=\"pill \(.severity)\">\(.severity)</span></td><td>\(.plane)</td><td>\(.entity)</td><td>\(.blocker)</td><td>\(.detail)</td></tr>" ] | join("")) + "</table>"' <<<"$R"

    "$JQ_BIN" -r '"<h2>Certificates expiring soon</h2><table><tr><th>Location</th><th>Days</th><th>Until</th></tr>" +
      ([ .certs_soon[] | "<tr><td>\(.location)</td><td class=\"n\">\(.days_remaining)</td><td>\(.valid_until // "")</td></tr>" ] | join("")) + "</table>"' <<<"$R"

    "$JQ_BIN" -r '"<h2>EOL / unsupported</h2><table><tr><th>Kind</th><th>Name</th><th>Status</th></tr>" +
      ([ .eol[] | "<tr><td>\(.kind)</td><td>\(.name)</td><td>\(.status)</td></tr>" ] | join("")) + "</table>"' <<<"$R"

    "$JQ_BIN" -r '"<h2>Per-org rollup</h2><table><tr><th>Org</th><th>Apps</th><th>Mem used</th><th>Mem quota</th><th>%</th></tr>" +
      ([ .by_org[] | "<tr><td>\(.name)</td><td class=\"n\">\(.app_count)</td><td class=\"n\">\(.memory_used_mb)</td><td class=\"n\">\(.memory_quota_mb)</td><td class=\"n\">\(.pct // "—")</td></tr>" ] | join("")) + "</table>"' <<<"$R"

    "$JQ_BIN" -r '"<h2>Fleet by vm_type</h2><table><tr><th>vm_type</th><th>Instances</th></tr>" +
      ([ .by_vm_type[] | "<tr><td>\(.vm_type)</td><td class=\"n\">\(.count)</td></tr>" ] | join("")) + "</table>"' <<<"$R"

    "$JQ_BIN" -r '"<h2>Utilization hotspots (p95)</h2>" +
      "<table><tr><th>Busiest app</th><th>Mem %</th><th>CPU %</th></tr>" +
      ([ .busy_apps[] | "<tr><td>\(.name)</td><td class=\"n\">\(.mem_pct // "—")</td><td class=\"n\">\(.cpu // "—")</td></tr>" ] | join("")) +
      "</table><table><tr><th>Busiest BOSH instance</th><th>Mem %</th><th>CPU %</th></tr>" +
      ([ .busy_vms[] | "<tr><td>\(.name)</td><td class=\"n\">\(.mem_pct)</td><td class=\"n\">\(.cpu)</td></tr>" ] | join("")) + "</table>"' <<<"$R"

    "$JQ_BIN" -r '"<h2>Right-sizing summary</h2><ul>" +
      "<li>Downsize candidates: <b>\(.rightsizing.downsize)</b></li>" +
      "<li>Apps to add an instance for HA: <b>\(.rightsizing.add_ha)</b></li>" +
      "<li>Sized on allocated capacity (no history): <b>\(.rightsizing.no_history)</b></li></ul>"' <<<"$R"

    printf '<footer>%s</footer></body></html>\n' "$(credit_line)"
  } >"$html"
}
