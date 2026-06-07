#!/usr/bin/env bash
#
# lib/collect_foundation.sh — Ops Manager inventory (read-only).
#
# Pulls a handful of bulk OM API GETs and normalizes them into:
#   foundation.{json,csv}         one row: OM/director versions, IaaS, SSL mode
#   products.{json,csv}           tiles: staged vs deployed version + drift
#   certificates.{json,csv}       expiry metadata (NEVER values) + days remaining
#   om_networks / availability_zones / vm_types / vm_extensions
#   errands.{json,csv}            per-product errands (name, type, enabled)
#
# Every call goes through om_get/om_query (read-only, GET-forced, fixture-aware).
# CredHub/product secret VALUES are never read — only certificate metadata
# exposed by /api/v0/deployed/certificates.
#
# Sourced by pcfcensus; requires lib/common.sh + lib/om_ro.sh.

collect_foundation() {
  local out="$1" now; now="$(now_epoch)"
  info "Collecting Ops Manager inventory ..."

  local info diag deployed staged pending certs azs nets vmtypes vmext
  info="$(om_get om_info /api/v0/info 2>/dev/null || echo '{}')"
  diag="$(om_get om_diagnostic /api/v0/diagnostic_report 2>/dev/null || echo '{}')"
  deployed="$(om_get om_deployed_products /api/v0/deployed/products 2>/dev/null || echo '[]')"
  staged="$(om_get om_staged_products /api/v0/staged/products 2>/dev/null || echo '[]')"
  pending="$(om_get om_pending_changes /api/v0/staged/pending_changes 2>/dev/null || echo '{}')"
  certs="$(om_get om_certificates /api/v0/deployed/certificates 2>/dev/null || echo '{}')"
  azs="$(om_get om_azs /api/v0/staged/director/availability_zones 2>/dev/null || echo '{}')"
  nets="$(om_get om_networks /api/v0/staged/director/networks 2>/dev/null || echo '{}')"
  vmtypes="$(om_get om_vmtypes /api/v0/vm_types 2>/dev/null || echo '{}')"
  vmext="$(om_get om_vmextensions /api/v0/staged/director/vm_extensions 2>/dev/null || echo '{}')"

  # --- foundation (single row) ---
  printf '%s' "$diag" | "$JQ_BIN" \
    --argjson info "$info" --argjson deployed "$deployed" --argjson pending "$pending" \
    --arg ssl "$([ "${OM_SKIP_SSL_VALIDATION:-false}" = "true" ] && echo skip-verify || echo verify)" '
    . as $d
    | ($deployed | map(select((.type // "") | test("bosh|director"))) | .[0]) as $dir
    | [ { om_version:       ($info.info.version // "unknown"),
          director_version: ($dir.product_version // $d.versions.release_version // "unknown"),
          iaas_type:        ($d.infrastructure_type // "unknown"),
          ssl_mode:         $ssl,
          pending_changes:  ([ ($pending.product_changes // [])[] | select((.action // "unchanged") != "unchanged") ] | length),
          product_count:    ($deployed | length) } ]' \
    | write_table "$out" foundation

  # --- products (deployed vs staged + drift + stemcell from diagnostic) ---
  printf '%s' "$deployed" | "$JQ_BIN" \
    --argjson staged "$staged" --argjson diag "$diag" '
    ( [ $staged[] | { (.guid // .type): (.product_version // "") } ] | add // {} ) as $sv
    | ( [ ($diag.added_products.deployed // [])[] | { (.name // ""): ((.stemcells // [])[0] // {}) } ] | add // {} ) as $stem
    | [ .[] | . as $p
        | (.product_version // "") as $dv
        | ($sv[(.guid // .type)] // $dv) as $sver
        | { name:             (.installation_name // .type // .guid),
            type:             (.type // ""),
            staged_version:   $sver,
            deployed_version: $dv,
            version_drift:    ($sver != $dv),
            stemcell_os:      ($stem[(.type // "")].os // ""),
            stemcell_version: ($stem[(.type // "")].version // ""),
            status:           (if $dv == "" then "staged-only" else "deployed" end),
            guid:             (.guid // "") } ]' \
    | write_table "$out" products

  # --- certificates (metadata only; never values) ---
  printf '%s' "$certs" | "$JQ_BIN" --argjson now "$now" "${JQ_HELPERS}"'
    [ (.certificates // [])[]
      | { location:       (.location // .property_reference // "unknown"),
          subject:        (.subject // .property_reference // ""),
          issuer:         (.issuer // ""),
          is_ca:          (.is_ca // .certificate_authority // false),
          valid_from:     (.valid_from // ""),
          valid_until:    (.valid_until // ""),
          days_remaining: days_until(.valid_until; $now),
          configurable:   (.configurable // false) } ]
    | sort_by(.days_remaining // 1e18)' \
    | write_table "$out" certificates

  # --- availability zones ---
  printf '%s' "$azs" | "$JQ_BIN" '
    [ (.availability_zones // [])[]
      | { name: (.name // ""),
          iaas_configuration: (.iaas_configuration_name // .iaas_configuration_guid // ""),
          cluster: ((.clusters // []) | map(.cluster // .cluster_name // empty) | join(";")) } ]' \
    | write_table "$out" availability_zones

  # --- networks ---
  printf '%s' "$nets" | "$JQ_BIN" '
    [ (.networks // [])[]
      | . as $n
      | { name: (.name // ""),
          subnet_count: ((.subnets // []) | length),
          cidrs: ((.subnets // []) | map(.cidr // empty) | join(";")),
          reserved_ranges: ((.subnets // []) | map(.reserved_ip_ranges // empty) | join(";")),
          dns: (((.subnets // [])[0].dns) // ""),
          gateway: (((.subnets // [])[0].gateway) // "") } ]' \
    | write_table "$out" om_networks

  # --- vm types ---
  printf '%s' "$vmtypes" | "$JQ_BIN" '
    [ (.vm_types // [])[]
      | { name: (.name // ""), cpu: (.cpu // 0), ram_mb: (.ram // 0), ephemeral_disk_mb: (.ephemeral_disk // 0) } ]' \
    | write_table "$out" vm_types

  # --- vm extensions ---
  printf '%s' "$vmext" | "$JQ_BIN" '
    [ (.vm_extensions // [])[]
      | { name: (.name // ""), cloud_properties: ((.cloud_properties // {}) | keys | join(";")) } ]' \
    | write_table "$out" vm_extensions

  # --- errands (per deployed product) ---
  _collect_errands "$out" "$deployed"

  ok "Ops Manager: $(csv_count_rows "${out}/products.csv") product(s), $(csv_count_rows "${out}/certificates.csv") cert(s), $(csv_count_rows "${out}/vm_types.csv") vm_type(s)"
}

# Iterate deployed product guids and pull each product's errands.
_collect_errands() {
  local out="$1" deployed="$2" acc='[]' guid ptype raw
  while IFS=$'\t' read -r guid ptype; do
    [ -n "$guid" ] || continue
    raw="$(om_query "om_errands_${guid}" curl -s -p "/api/v0/staged/products/${guid}/errands" 2>/dev/null || echo '{}')"
    acc="$("$JQ_BIN" -n --argjson acc "$acc" --argjson raw "$raw" --arg p "$ptype" '
      $acc + [ (($raw.errands // [])[])
        | { product: $p, name: (.name // ""),
            type: (if (.pre_delete != null) then "pre-delete" else "post-deploy" end),
            enabled: ((.post_deploy // .pre_delete // false) | tostring) } ]')"
  done < <(printf '%s' "$deployed" | "$JQ_BIN" -r '.[] | "\(.guid // "")\t\(.type // "")"' 2>/dev/null)
  printf '%s' "$acc" | write_table "$out" errands
}
