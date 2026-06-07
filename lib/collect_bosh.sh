#!/usr/bin/env bash
#
# lib/collect_bosh.sh — BOSH director inventory (read-only).
#
# Parses `bosh <verb> --json` table output (shape: {Tables:[{Rows:[{...}]}]})
# into:
#   deployments.{json,csv}      releases/stemcells/instance counts + cloud-config drift
#   releases.{json,csv}         name/version, used-by, multi-version drift
#   stemcells.{json,csv}        os/version/cpi, used-by, EOL flag (filled by analysis)
#   instances.{json,csv}        the core fleet table (process_state, cids, az, ...)
#   persistent_disks.{json,csv} disk cid per instance (size/usage enriched by metrics)
#   orphaned_disks.{json,csv}   list-only (never deleted)
#
# Every call goes through bosh_query (read-only allowlist + fixture-aware).
#
# Sourced by pcfcensus; requires lib/common.sh + lib/bosh_ro.sh.

# jq: rows of a `bosh --json` table.
JQ_BOSH_ROWS='def rows: (.Tables[0].Rows // []);'

collect_bosh() {
  local out="$1"
  info "Collecting BOSH inventory ..."

  local deployments stemcells releases instances orphaned
  deployments="$(bosh_query bosh_deployments deployments --json 2>/dev/null || echo '{}')"
  stemcells="$(bosh_query bosh_stemcells stemcells --json 2>/dev/null || echo '{}')"
  releases="$(bosh_query bosh_releases releases --json 2>/dev/null || echo '{}')"
  instances="$(bosh_query bosh_instances instances --details --json 2>/dev/null || echo '{}')"
  orphaned="$(bosh_query bosh_orphaned_disks disks --orphaned --json 2>/dev/null || echo '{}')"

  # --- instances (normalize first; other tables reference counts) ---
  local inst_arr
  inst_arr="$(printf '%s' "$instances" | "$JQ_BIN" "$JQ_BOSH_ROWS"'
    [ rows[]
      | (.instance // "/") as $i
      | ($i | split("/")) as $parts
      | { deployment:    (.deployment // ""),
          instance_group:($parts[0] // ""),
          index:         (.index // ($parts[1] // "")),
          id:            ($parts[1] // ""),
          az:            (.az // ""),
          vm_type:       (.vm_type // ""),
          ips:           (.ips // ""),
          state:         (.state // ""),
          process_state: (.process_state // ""),
          active:        (.active // ""),
          ignore:        (.ignore // "false"),
          bootstrap:     (.bootstrap // "false"),
          vm_cid:        (.vm_cid // ""),
          disk_cid:      (.disk_cid // .disk_cids // ""),
          agent_id:      (.agent_id // ""),
          stemcell:      (.stemcell // ""),
          uptime_days:   null } ]')"
  # scope filter (post-hoc): --deployment
  if [ -n "${SCOPE_DEPLOYMENT:-}" ]; then
    inst_arr="$("$JQ_BIN" --arg d "$SCOPE_DEPLOYMENT" 'map(select(.deployment==$d))' <<<"$inst_arr")"
  fi
  printf '%s' "$inst_arr" | write_table "$out" instances

  # per-deployment instance counts
  local counts; counts="$("$JQ_BIN" 'group_by(.deployment) | map({key:.[0].deployment, value:length}) | from_entries' <<<"$inst_arr")"

  # --- deployments ---
  printf '%s' "$deployments" | "$JQ_BIN" --argjson counts "$counts" "${JQ_BOSH_ROWS}"'
    [ rows[]
      | (.name // "") as $name
      | (.cloud_config // "none") as $cc
      | { name: $name,
          release_set:  ((.release_s // .releases // "") | gsub("\n"; ";")),
          stemcell_set: ((.stemcell_s // .stemcells // "") | gsub("\n"; ";")),
          instance_count: ($counts[$name] // 0),
          vm_count:       ($counts[$name] // 0),
          cloud_config:   $cc,
          teams:          ((.team_s // .teams // "") | gsub("\n"; ";")),
          drift:          ($cc != "latest" and $cc != "none") } ]' \
    | write_table "$out" deployments

  # release-name -> set of versions in use across deployments (for drift)
  local rel_usage
  rel_usage="$(printf '%s' "$deployments" | "$JQ_BIN" "$JQ_BOSH_ROWS"'
    [ rows[] | (.name // "") as $d | ((.release_s // .releases // "") | split("\n")[] | select(length>0))
      | { dep:$d, rel:. } ]
    | reduce .[] as $x ({}; .[($x.rel|split("/")[0])] += [{dep:$x.dep, ver:($x.rel|split("/")[1])}] )')"

  # --- releases ---
  printf '%s' "$releases" | "$JQ_BIN" --argjson usage "$rel_usage" "${JQ_BOSH_ROWS}"'
    [ rows[]
      | (.name // "") as $n
      | ($usage[$n] // []) as $u
      | { name: $n,
          version: ((.version // "") | gsub("\\*";"")),
          used_by_count: ($u | length),
          used_by: ($u | map(.dep) | unique | join(";")),
          multi_version_drift: (($u | map(.ver) | unique | length) > 1) } ]
    | unique_by(.name + "|" + .version)' \
    | write_table "$out" releases

  # stemcell -> deployments using it
  local stem_usage
  stem_usage="$(printf '%s' "$deployments" | "$JQ_BIN" "$JQ_BOSH_ROWS"'
    [ rows[] | (.name // "") as $d | ((.stemcell_s // .stemcells // "") | split("\n")[] | select(length>0))
      | { dep:$d, stem:. } ]
    | reduce .[] as $x ({}; .[$x.stem] += [$x.dep])')"

  # --- stemcells (eol left blank here; analysis fills against the support matrix) ---
  printf '%s' "$stemcells" | "$JQ_BIN" --argjson usage "$stem_usage" "${JQ_BOSH_ROWS}"'
    [ rows[]
      | (.os // "") as $os
      | (.version // "") as $v
      | ([ $usage | to_entries[] | select(.key | test($v; "x")) | .value[] ] | unique) as $deps
      | { os: $os,
          version: ($v | gsub("\\*";"")),
          cpi: (.cpi // ""),
          used_by_count: ($deps | length),
          used_by: ($deps | join(";")),
          eol: "" } ]' \
    | write_table "$out" stemcells

  # --- persistent disks (size/usage enriched later by the vitals pass) ---
  printf '%s' "$inst_arr" | "$JQ_BIN" '
    [ .[] | select((.disk_cid // "") | length > 0)
      | { deployment: .deployment, instance_group: .instance_group, index: .index,
          size_mb: null, cid: .disk_cid, usage_pct: null } ]' \
    | write_table "$out" persistent_disks

  # --- orphaned disks (list only) ---
  printf '%s' "$orphaned" | "$JQ_BIN" "$JQ_BOSH_ROWS"'
    [ rows[]
      | { disk_cid: (.disk_cid // .cid // ""),
          size_mb: (.size // .size_mb // 0),
          deployment: (.deployment_name // .deployment // ""),
          instance_group: (.instance_name // .instance_group // ""),
          orphaned_at: (.orphaned_at // "") } ]' \
    | write_table "$out" orphaned_disks

  ok "BOSH: $(csv_count_rows "${out}/deployments.csv") deployment(s), $(csv_count_rows "${out}/instances.csv") instance(s), $(csv_count_rows "${out}/stemcells.csv") stemcell(s)"
}
