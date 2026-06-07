#!/usr/bin/env bash
#
# lib/collect_cf.sh — Cloud Foundry inventory (read-only, CAPI v3).
#
# Breadth comes from `cf curl` GETs against v3 list endpoints (paginated by
# cf_get_paginated), joined with jq to resolve relationships — no per-entity
# round-trips. Populates: orgs, spaces, apps, services, service_brokers,
# service_offerings, service_plans, routes, domains, buildpacks, stacks, quotas,
# isolation_segments, security_groups, feature_flags, roles.
#
# Per-instance app stats (app_instances) and CPU/mem/disk usage are collected by
# lib/collect_metrics.sh, which also enriches apps.{json,csv} with running/
# crashed instance counts. EOL flags are filled by lib/analyze_risks.sh.
#
# Sourced by pcfcensus; requires lib/common.sh + lib/cf_ro.sh.

collect_cf() {
  local out="$1"
  info "Collecting Cloud Foundry inventory (CAPI v3) ..."

  # --- list fetches (each returns a JSON array of resources) ---
  local orgs spaces apps procs routes domains buildpacks stacks oquotas squotas \
        sgroups fflags isegs sinst sbrokers soffer splans sbind roles
  orgs="$(cf_get_paginated cf_orgs /v3/organizations || echo '[]')"
  spaces="$(cf_get_paginated cf_spaces /v3/spaces || echo '[]')"
  apps="$(cf_get_paginated cf_apps /v3/apps || echo '[]')"
  procs="$(cf_get_paginated cf_processes /v3/processes || echo '[]')"
  routes="$(cf_get_paginated cf_routes /v3/routes || echo '[]')"
  domains="$(cf_get_paginated cf_domains /v3/domains || echo '[]')"
  buildpacks="$(cf_get_paginated cf_buildpacks /v3/buildpacks || echo '[]')"
  stacks="$(cf_get_paginated cf_stacks /v3/stacks || echo '[]')"
  oquotas="$(cf_get_paginated cf_org_quotas /v3/organization_quotas || echo '[]')"
  squotas="$(cf_get_paginated cf_space_quotas /v3/space_quotas || echo '[]')"
  sgroups="$(cf_get_paginated cf_security_groups /v3/security_groups || echo '[]')"
  fflags="$(cf_get_paginated cf_feature_flags /v3/feature_flags || echo '[]')"
  isegs="$(cf_get_paginated cf_isolation_segments /v3/isolation_segments || echo '[]')"
  sinst="$(cf_get_paginated cf_service_instances /v3/service_instances || echo '[]')"
  sbrokers="$(cf_get_paginated cf_service_brokers /v3/service_brokers || echo '[]')"
  soffer="$(cf_get_paginated cf_service_offerings /v3/service_offerings || echo '[]')"
  splans="$(cf_get_paginated cf_service_plans /v3/service_plans || echo '[]')"
  sbind="$(cf_get_paginated cf_service_bindings '/v3/service_credential_bindings?type=app' || echo '[]')"
  roles="$(cf_get_paginated cf_roles /v3/roles || echo '[]')"

  # --- lookup maps ---
  local org_name space_org space_name
  org_name="$("$JQ_BIN" 'map({(.guid): .name}) | add // {}' <<<"$orgs")"
  space_org="$("$JQ_BIN" 'map({(.guid): (.relationships.organization.data.guid // "")}) | add // {}' <<<"$spaces")"
  space_name="$("$JQ_BIN" 'map({(.guid): .name}) | add // {}' <<<"$spaces")"

  # web process (or first) per app: instances/mem/disk/health-check
  local app_proc
  app_proc="$("$JQ_BIN" '
    group_by(.relationships.app.data.guid)
    | map( (.[] | select(.type=="web")) // .[0] | {(.relationships.app.data.guid): .} )
    | add // {}' <<<"$procs")"
  # total allocated memory per app = sum over its processes of memory*instances
  local app_alloc
  app_alloc="$("$JQ_BIN" '
    reduce .[] as $p ({}; .[$p.relationships.app.data.guid] += (($p.memory_in_mb // 0) * ($p.instances // 0)))' <<<"$procs")"
  # routes bound per app (from inline destinations), and per-route app count
  local app_routes
  app_routes="$("$JQ_BIN" '
    reduce .[] as $r ({}; reduce (($r.destinations // [])[]) as $d (.; .[$d.app.guid // $d.app_guid // ""] += 1))' <<<"$routes")"

  # --- orgs ---
  printf '%s' "$orgs" | "$JQ_BIN" \
    --argjson spaces "$spaces" --argjson apps "$apps" --argjson alloc "$app_alloc" \
    --argjson oquotas "$oquotas" --argjson sorg "$space_org" '
    ( [ $spaces[] | {key:.guid, org:(.relationships.organization.data.guid // "")} ] ) as $sp
    | ( [ $oquotas[] | {(.guid): .} ] | add // {} ) as $qm
    | [ .[] | . as $o
        | ([ $sp[] | select(.org==$o.guid) ] | length) as $nspaces
        | ([ $apps[] | select(($sorg[.relationships.space.data.guid] // "")==$o.guid) ]) as $oapps
        | ($o.relationships.quota.data.guid // "") as $qg
        | { name: $o.name, guid: $o.guid,
            status: (if ($o.suspended // false) then "suspended" else "active" end),
            quota: ($qm[$qg].name // ""),
            space_count: $nspaces,
            app_count: ($oapps | length),
            memory_used_mb: ([ $oapps[] | $alloc[.guid] // 0 ] | add // 0),
            memory_quota_mb: ($qm[$qg].apps.total_memory_in_mb // -1) } ]' \
    | write_table "$out" orgs

  # --- spaces ---
  printf '%s' "$spaces" | "$JQ_BIN" \
    --argjson apps "$apps" --argjson sinst "$sinst" --argjson orgname "$org_name" '
    [ .[] | . as $s
      | { org: ($orgname[($s.relationships.organization.data.guid // "")] // ""),
          name: $s.name, guid: $s.guid,
          app_count: ([ $apps[] | select(.relationships.space.data.guid==$s.guid) ] | length),
          service_count: ([ $sinst[] | select(.relationships.space.data.guid==$s.guid) ] | length),
          isolation_segment: ($s.relationships.isolation_segment.data.guid // "") } ]' \
    | write_table "$out" spaces

  # --- apps (running/crashed/ports enriched later by metrics) ---
  printf '%s' "$apps" | "$JQ_BIN" \
    --argjson orgname "$org_name" --argjson sporg "$space_org" --argjson spname "$space_name" \
    --argjson proc "$app_proc" --argjson aroutes "$app_routes" '
    [ .[] | . as $a
      | ($a.relationships.space.data.guid // "") as $sg
      | ($proc[$a.guid] // {}) as $p
      | { org:   ($orgname[($sporg[$sg] // "")] // ""),
          space: ($spname[$sg] // ""),
          name:  $a.name, guid: $a.guid,
          state: ($a.state // ""),
          instances_desired: ($p.instances // 0),
          instances_running: null,
          crashed_instances: null,
          memory_mb: ($p.memory_in_mb // 0),
          disk_mb:   ($p.disk_in_mb // 0),
          lifecycle: ($a.lifecycle.type // ""),
          buildpacks: ((($a.lifecycle.data.buildpacks) // []) | join(";")),
          stack: ($a.lifecycle.data.stack // ""),
          route_count: ($aroutes[$a.guid] // 0),
          health_check_type: ($p.health_check.type // ""),
          detected_ports: "",
          last_uploaded: ($a.created_at // ""),
          last_updated:  ($a.updated_at // "") } ]
    | if (env.SCOPE_ORG // "") != "" then map(select(.org==env.SCOPE_ORG)) else . end
    | if (env.SCOPE_SPACE // "") != "" then map(select(.space==env.SCOPE_SPACE)) else . end
    | if (env.SCOPE_APP_GLOB // "") != "" then
        (env.SCOPE_APP_GLOB | gsub("\\.";"\\.") | gsub("\\*";".*") | gsub("\\?";".")) as $re
        | map(select(.name | test("^"+$re+"$"))) else . end' \
    | write_table "$out" apps

  # --- services (service instances) ---
  printf '%s' "$sinst" | "$JQ_BIN" \
    --argjson orgname "$org_name" --argjson sporg "$space_org" --argjson spname "$space_name" \
    --argjson splans "$splans" --argjson soffer "$soffer" --argjson sbrokers "$sbrokers" --argjson sbind "$sbind" '
    ( [ $splans[]  | {(.guid): .} ] | add // {} ) as $pm
    | ( [ $soffer[]  | {(.guid): .} ] | add // {} ) as $om
    | ( [ $sbrokers[]| {(.guid): .name} ] | add // {} ) as $bm
    | ( reduce $sbind[] as $b ({}; .[$b.relationships.service_instance.data.guid] += 1) ) as $bind
    | [ .[] | . as $si
        | ($si.relationships.space.data.guid // "") as $sg
        | ($si.relationships.service_plan.data.guid // "") as $pg
        | ($pm[$pg] // {}) as $plan
        | ($om[($plan.relationships.service_offering.data.guid // "")] // {}) as $off
        | { name: $si.name,
            org:   ($orgname[($sporg[$sg] // "")] // ""),
            space: ($spname[$sg] // ""),
            offering: ($off.name // ($si.type // "")),
            plan: ($plan.name // ""),
            broker: ($bm[($off.relationships.service_broker.data.guid // "")] // ""),
            bound_app_count: ($bind[$si.guid] // 0),
            last_operation_type: ($si.last_operation.type // ""),
            last_operation_state: ($si.last_operation.state // ""),
            upgrade_available: ($si.upgrade_available // false),
            syslog_drain: ((($si.syslog_drain_url // "") | length) > 0),
            guid: $si.guid } ]' \
    | write_table "$out" services

  # --- service brokers / offerings / plans ---
  printf '%s' "$sbrokers" | "$JQ_BIN" '
    [ .[] | { name:.name, url:(.url // ""),
              space_scoped: (((.relationships.space.data.guid // "") | length) > 0),
              guid:.guid } ]' | write_table "$out" service_brokers
  printf '%s' "$soffer" | "$JQ_BIN" --argjson splans "$splans" --argjson sbrokers "$sbrokers" '
    ( [ $sbrokers[] | {(.guid): .name} ] | add // {} ) as $bm
    | [ .[] | . as $o
        | { name:.name,
            broker: ($bm[(.relationships.service_broker.data.guid // "")] // ""),
            available: (.available // true),
            shareable: (.shareable // false),
            plan_count: ([ $splans[] | select(.relationships.service_offering.data.guid==$o.guid) ] | length),
            guid:.guid } ]' | write_table "$out" service_offerings
  printf '%s' "$splans" | "$JQ_BIN" --argjson soffer "$soffer" '
    ( [ $soffer[] | {(.guid): .name} ] | add // {} ) as $om
    | [ .[] | { offering: ($om[(.relationships.service_offering.data.guid // "")] // ""),
                name:.name, free:(.free // false), available:(.available // true),
                public: ((.visibility_type // "") == "public"), guid:.guid } ]' \
    | write_table "$out" service_plans

  # --- routes / domains ---
  printf '%s' "$routes" | "$JQ_BIN" \
    --argjson domains "$domains" --argjson spname "$space_name" --argjson sporg "$space_org" --argjson orgname "$org_name" '
    ( [ $domains[] | {(.guid): .name} ] | add // {} ) as $dm
    | [ .[] | . as $r
        | ($r.relationships.space.data.guid // "") as $sg
        | (($r.destinations // []) | length) as $nd
        | { host: ($r.host // ""),
            domain: ($dm[($r.relationships.domain.data.guid // "")] // ""),
            path: ($r.path // ""),
            org: ($orgname[($sporg[$sg] // "")] // ""),
            space: ($spname[$sg] // ""),
            bound_app_count: $nd,
            orphaned: ($nd == 0),
            guid: $r.guid } ]' \
    | write_table "$out" routes
  printf '%s' "$domains" | "$JQ_BIN" --argjson orgname "$org_name" '
    [ .[] | { name:.name,
              kind: (if (.relationships.organization.data.guid // null) then "private" else "shared" end),
              internal: (.internal // false),
              org: ($orgname[(.relationships.organization.data.guid // "")] // ""),
              guid:.guid } ]' \
    | write_table "$out" domains

  # --- buildpacks / stacks (eol filled by analysis) ---
  printf '%s' "$buildpacks" | "$JQ_BIN" '
    [ .[] | { name:.name, position:(.position // 0), enabled:(.enabled // true),
              locked:(.locked // false), stack:(.stack // ""),
              filename:(.filename // ""), eol:"", guid:.guid } ]
    | sort_by(.position)' | write_table "$out" buildpacks
  printf '%s' "$stacks" | "$JQ_BIN" '
    [ .[] | { name:.name, description:(.description // ""), eol:"", guid:.guid } ]' \
    | write_table "$out" stacks

  # --- quotas (org + space) ---
  "$JQ_BIN" -n --argjson o "$oquotas" --argjson s "$squotas" '
    [ $o[] | { scope:"org", name:.name,
               memory_limit_mb:(.apps.total_memory_in_mb // -1),
               instance_memory_limit_mb:(.apps.per_process_memory_in_mb // -1),
               app_instance_limit:(.apps.total_instances // -1),
               total_routes:(.routes.total_routes // -1),
               total_services:(.services.total_service_instances // -1),
               total_reserved_ports:(.routes.total_reserved_ports // -1),
               guid:.guid } ]
    + [ $s[] | { scope:"space", name:.name,
               memory_limit_mb:(.apps.total_memory_in_mb // -1),
               instance_memory_limit_mb:(.apps.per_process_memory_in_mb // -1),
               app_instance_limit:(.apps.total_instances // -1),
               total_routes:(.routes.total_routes // -1),
               total_services:(.services.total_service_instances // -1),
               total_reserved_ports:(.routes.total_reserved_ports // -1),
               guid:.guid } ]' \
    | write_table "$out" quotas

  # --- isolation segments / security groups / feature flags ---
  printf '%s' "$isegs" | "$JQ_BIN" '[ .[] | { name:.name, org_count:"", guid:.guid } ]' \
    | write_table "$out" isolation_segments
  printf '%s' "$sgroups" | "$JQ_BIN" '
    [ .[] | { name:.name,
              running_default:(.globally_enabled.running // false),
              staging_default:(.globally_enabled.staging // false),
              rule_count:((.rules // []) | length),
              allows_all_dest:([ (.rules // [])[] | select((.destination // "") | test("0\\.0\\.0\\.0/0$")) ] | length > 0),
              guid:.guid } ]' \
    | write_table "$out" security_groups
  printf '%s' "$fflags" | "$JQ_BIN" '[ .[] | { name:.name, enabled:(.enabled // false) } ]' \
    | write_table "$out" feature_flags

  # --- roles (counts by org/space role type; PII-light) ---
  printf '%s' "$roles" | "$JQ_BIN" '
    [ .[] | { level: (if (.relationships.space.data.guid // null) then "space" else "org" end),
              scope: ((.relationships.space.data.guid // .relationships.organization.data.guid) // ""),
              role_type: (.type // "") } ]
    | group_by(.level + "|" + .role_type)
    | [ .[] | { level: .[0].level, scope: "*", role_type: .[0].role_type, user_count: length } ]' \
    | write_table "$out" roles

  ok "Cloud Foundry: $(csv_count_rows "${out}/orgs.csv") org(s), $(csv_count_rows "${out}/apps.csv") app(s), $(csv_count_rows "${out}/services.csv") service(s)"
}
