#!/usr/bin/env bash
#
# lib/analyze_risks.sh — upgrade/operations/migration risk & readiness analysis.
#
# Pure analysis over the collected tables (no foundation contact). Produces:
#   blockers.{json,csv}   severity-sorted findings: plane, entity, type,
#                         severity (high|medium|low), blocker, detail, status
#                         (ready|needs-work|blocked, per-entity rollup)
# and fills the `eol` column on stemcells / buildpacks / stacks using the
# editable matrices/support_matrix.csv.
#
# Rules are intentionally legible (one jq object per finding). Thresholds come
# from config: THRESHOLD_CERT_EXPIRY_DAYS, THRESHOLD_QUOTA_PCT,
# THRESHOLD_LARGE_APP_MB, SINGLE_INSTANCE_POLICY.
#
# Sourced by pcfcensus; requires lib/common.sh.

SUPPORT_MATRIX="${ROOT_DIR}/matrices/support_matrix.csv"

analyze_risks() {
  local out="$1"
  info "Analyzing risks & readiness ..."
  local matrix; matrix="$(csv_to_json <"$SUPPORT_MATRIX" 2>/dev/null || echo '[]')"

  _fill_eol "$out" "$matrix"
  _build_blockers "$out" "$matrix"

  local n hi; n="$(csv_count_rows "${out}/blockers.csv")"
  hi="$("$JQ_BIN" '[.[]|select(.severity=="high")]|length' "${out}/blockers.json" 2>/dev/null || echo 0)"
  ok "Risk analysis: ${n} finding(s), ${hi} high-severity."
}

# Fill eol on stemcells / buildpacks / stacks from the support matrix.
_fill_eol() {
  local out="$1" matrix="$2"
  local mjq="$JQ_HELPERS"'
    def mstatus($kind; $name):
      ( ($name|ascii_downcase) as $nn
        | $m[] | select(.kind==$kind)
        | (.name|ascii_downcase) as $mn
        | select($nn == $mn or ($nn | contains($mn)))
        | .status ) // "unknown";'
  if [ -f "${out}/stemcells.json" ]; then
    "$JQ_BIN" --argjson m "$matrix" "$mjq"'[ .[] | .eol = mstatus("stemcell_os"; .os) ]' "${out}/stemcells.json" | write_table "$out" stemcells
  fi
  if [ -f "${out}/buildpacks.json" ]; then
    "$JQ_BIN" --argjson m "$matrix" "$mjq"'[ .[] | .eol = mstatus("buildpack"; .name) ]' "${out}/buildpacks.json" | write_table "$out" buildpacks
  fi
  if [ -f "${out}/stacks.json" ]; then
    "$JQ_BIN" --argjson m "$matrix" "$mjq"'[ .[] | .eol = mstatus("stack"; .name) ]' "${out}/stacks.json" | write_table "$out" stacks
  fi
}

_tj() { local j; j="$(cat "${1}/${2}.json" 2>/dev/null || true)"; [ -n "$j" ] && printf "%s" "$j" || echo "[]"; }

_build_blockers() {
  local out="$1" matrix="$2"
  "$JQ_BIN" -n \
    --argjson m "$matrix" \
    --argjson certs   "$(_tj "$out" certificates)" \
    --argjson products "$(_tj "$out" products)" \
    --argjson stemcells "$(_tj "$out" stemcells)" \
    --argjson buildpacks "$(_tj "$out" buildpacks)" \
    --argjson stacks "$(_tj "$out" stacks)" \
    --argjson instances "$(_tj "$out" instances)" \
    --argjson apps "$(_tj "$out" apps)" \
    --argjson services "$(_tj "$out" services)" \
    --argjson sgroups "$(_tj "$out" security_groups)" \
    --argjson orgs "$(_tj "$out" orgs)" \
    --argjson routes "$(_tj "$out" routes)" \
    --argjson odisks "$(_tj "$out" orphaned_disks)" \
    --argjson deployments "$(_tj "$out" deployments)" \
    --argjson fflags "$(_tj "$out" feature_flags)" \
    --argjson pdisks "$(_tj "$out" persistent_disks)" \
    --argjson vmutil "$(_tj "$out" vm_utilization)" \
    --argjson cert_days "${THRESHOLD_CERT_EXPIRY_DAYS:-30}" \
    --argjson quota_pct "${THRESHOLD_QUOTA_PCT:-90}" \
    --argjson large_app "${THRESHOLD_LARGE_APP_MB:-4096}" \
    --argjson disk_pct "${THRESHOLD_DISK_PCT:-80}" \
    --argjson vm_sat "${THRESHOLD_VM_SAT_PCT:-85}" \
    --arg single_policy "${SINGLE_INSTANCE_POLICY:-warn}" \
    "${JQ_HELPERS}"'
    def status($sev): if $sev=="high" then "blocked" else "needs-work" end;
    def F($plane;$entity;$etype;$sev;$blk;$detail):
      { plane:$plane, entity:$entity, entity_type:$etype, severity:$sev, blocker:$blk, detail:$detail, status:status($sev) };
    def mstatus($kind; $name):
      ( ($name|ascii_downcase) as $nn
        | $m[] | select(.kind==$kind)
        | (.name|ascii_downcase) as $mn
        | select($nn == $mn or ($nn | contains($mn)))
        | .status ) // "unknown";

    [
      # --- certificates ---
      ( $certs[] | select(.days_remaining != null)
        | if   (.days_remaining < 0)             then F("opsman";.location;"certificate";"high";"certificate expired";"expired \(-.days_remaining)d ago")
          elif (.days_remaining < $cert_days)    then F("opsman";.location;"certificate";"high";"certificate expiring soon";"\(.days_remaining)d remaining")
          elif (.days_remaining < ($cert_days*3)) then F("opsman";.location;"certificate";"medium";"certificate expiring";"\(.days_remaining)d remaining")
          else empty end ),

      # --- tiles: version drift + EOL ---
      ( $products[] | select(.version_drift == true)
        | F("opsman";.name;"tile";"medium";"staged≠deployed (pending changes)";"staged \(.staged_version) vs deployed \(.deployed_version)") ),
      ( $products[] | (mstatus("tile";.type)) as $s | select($s=="eol" or $s=="deprecated")
        | F("opsman";.name;"tile";(if $s=="eol" then "high" else "medium" end);"tile \($s)";"version \(.deployed_version)") ),

      # --- stemcells EOL ---
      ( $stemcells[] | select((.eol=="eol") or (.eol=="deprecated"))
        | F("bosh";"\(.os)/\(.version)";"stemcell";(if .eol=="eol" then "high" else "medium" end);"stemcell \(.eol)";"used by \(.used_by_count) deployment(s)") ),

      # --- stacks / buildpacks EOL ---
      ( $stacks[] | select((.eol=="eol") or (.eol=="deprecated"))
        | F("cf";.name;"stack";(if .eol=="eol" then "high" else "medium" end);"stack \(.eol)";"migrate workloads off \(.name)") ),
      ( $buildpacks[] | select((.eol=="eol") or (.eol=="deprecated"))
        | F("cf";.name;"buildpack";"medium";"buildpack \(.eol)";"position \(.position)") ),

      # --- BOSH instance health ---
      ( $instances[] | select((.process_state != "") and (.process_state != "running"))
        | F("bosh";"\(.deployment)/\(.instance_group)/\(.index)";"instance";"high";"instance not running";"process_state=\(.process_state)") ),
      ( $deployments[] | select(.drift == true)
        | F("bosh";.name;"deployment";"medium";"cloud-config drift";"cloud_config=\(.cloud_config)") ),

      # --- CF app health & resilience ---
      ( $apps[] | select(.state=="STARTED" and (.instances_running != null) and (.instances_running == 0))
        | F("cf";"\(.org)/\(.space)/\(.name)";"app";"high";"started but 0 running";"desired \(.instances_desired)") ),
      ( $apps[] | select((.crashed_instances != null) and (.crashed_instances > 0))
        | F("cf";"\(.org)/\(.space)/\(.name)";"app";"high";"crashed instances";"\(.crashed_instances) crashed") ),
      ( $apps[] | select(.state=="STOPPED")
        | F("cf";"\(.org)/\(.space)/\(.name)";"app";"low";"app stopped";"state=STOPPED") ),
      ( $apps[] | select(.state=="STARTED" and .instances_desired==1 and ($single_policy=="warn"))
        | F("cf";"\(.org)/\(.space)/\(.name)";"app";"low";"single instance (no HA)";"instances_desired=1") ),
      ( $apps[] | select(.state=="STARTED" and (.route_count==0) and (.lifecycle!="docker"))
        | F("cf";"\(.org)/\(.space)/\(.name)";"app";"low";"no routes mapped";"route_count=0") ),
      ( $apps[] | select(.memory_mb > $large_app)
        | F("cf";"\(.org)/\(.space)/\(.name)";"app";"low";"large app memory";"\(.memory_mb) MB > \($large_app) MB") ),
      ( $apps[] | select((.health_check_type=="") or (.health_check_type=="process"))
        | select(.state=="STARTED")
        | F("cf";"\(.org)/\(.space)/\(.name)";"app";"low";"weak health check";"health_check=\(.health_check_type // "none")") ),

      # --- apps on EOL stack / buildpack (per-app, actionable) ---
      ( ($stacks | map(select(.eol=="eol") | .name)) as $eolstacks
        | $apps[] | select(.state=="STARTED") | select(.stack as $s | ($eolstacks | index($s)))
        | F("cf";"\(.org)/\(.space)/\(.name)";"app";"high";"app on EOL stack";"stack=\(.stack)") ),
      ( ($buildpacks | map(select(.eol=="eol" or .eol=="deprecated") | (.name|ascii_downcase))) as $eolbp
        | $apps[] | select(.state=="STARTED")
        | . as $a | ((.buildpacks // "") | split(";") | map(ascii_downcase)) as $abp
        | select([ $abp[] | select(. as $x | $eolbp | index($x)) ] | length > 0)
        | F("cf";"\($a.org)/\($a.space)/\($a.name)";"app";"medium";"app on deprecated/EOL buildpack";"buildpacks=\($a.buildpacks)") ),

      # --- suspended orgs ---
      ( $orgs[] | select(.status=="suspended")
        | F("cf";.name;"org";"medium";"org suspended";"apps cannot start") ),

      # --- risky feature flags ---
      ( $fflags[] | select(.name=="diego_docker" and .enabled==true)
        | F("cf";"diego_docker";"feature_flag";"low";"docker apps enabled";"verify image provenance / supply chain") ),

      # --- persistent disk pressure ---
      ( $pdisks[] | select((.usage_pct != null) and ((.usage_pct|tonumber? // 0) >= $disk_pct))
        | F("bosh";"\(.deployment)/\(.instance_group)/\(.index)";"persistent_disk";"medium";"persistent disk near full";"\(.usage_pct)% used") ),

      # --- BOSH VM saturation (needs metrics) ---
      ( $vmutil[] | select(((.mem_pct_p95|tonumber? // 0) >= $vm_sat) or ((.cpu_pct_p95|tonumber? // 0) >= $vm_sat))
        | F("bosh";"\(.deployment)/\(.instance_group)/\(.index)";"instance";"medium";"VM resource saturation";"cpu \(.cpu_pct_p95 // 0)% / mem \(.mem_pct_p95 // 0)% p95") ),

      # --- services ---
      ( $services[] | select(.last_operation_state=="failed")
        | F("cf";"\(.org)/\(.space)/\(.name)";"service";"high";"last operation failed";"\(.last_operation_type) failed") ),
      ( $services[] | select(.upgrade_available==true)
        | F("cf";"\(.org)/\(.space)/\(.name)";"service";"medium";"service upgrade available";"offering=\(.offering)") ),

      # --- security groups ---
      ( $sgroups[] | select(.allows_all_dest==true and (.running_default==true or .staging_default==true))
        | F("cf";.name;"security_group";"high";"open egress (0.0.0.0/0) bound globally";"running=\(.running_default) staging=\(.staging_default)") ),
      ( $sgroups[] | select(.allows_all_dest==true and (.running_default==false and .staging_default==false))
        | F("cf";.name;"security_group";"medium";"open egress (0.0.0.0/0) rule present";"\(.rule_count) rule(s)") ),

      # --- quotas / footprint ---
      ( $orgs[] | select(.memory_quota_mb > 0 and (pct(.memory_used_mb; .memory_quota_mb) != null) and (pct(.memory_used_mb; .memory_quota_mb) >= $quota_pct))
        | F("cf";.name;"org";"medium";"org memory near/over quota";"\(pct(.memory_used_mb; .memory_quota_mb))% of \(.memory_quota_mb) MB") ),
      ( $routes[] | select(.orphaned==true)
        | F("cf";"\(.host).\(.domain)\(.path)";"route";"low";"orphaned route (no apps)";"\(.org)/\(.space)") ),
      ( $odisks[]
        | F("bosh";.disk_cid;"orphaned_disk";"low";"orphaned persistent disk";"\(.size_mb) MB, was \(.deployment)") )
    ]
    | map(.sev_rank = (if .severity=="high" then 0 elif .severity=="medium" then 1 else 2 end))
    | sort_by(.sev_rank, .plane, .entity)
    | map(del(.sev_rank))' \
    | write_table "$out" blockers
}
