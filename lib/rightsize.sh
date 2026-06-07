#!/usr/bin/env bash
#
# lib/rightsize.sh — right-sizing recommendations from utilization + matrices.
#
#   app_rightsizing.{json,csv}  per-app: configured vs p95, recommended memory
#                               tier (matrices/app_sizing.csv) + instance count
#   vm_rightsizing.{json,csv}   per BOSH instance_group: recommended vm_type
#                               (matrices/vm_type_sizing.csv) from p95 cpu/mem
#
# When utilization history is missing (insufficient_data / point-in-time only),
# the basis is "allocated" and the tool recommends keeping configured capacity
# (mirrors vminv's "sized on allocated capacity" fallback) rather than guessing.
#
# Sourced by pcfcensus; requires lib/common.sh.

APP_SIZING="${ROOT_DIR}/matrices/app_sizing.csv"
VM_SIZING="${ROOT_DIR}/matrices/vm_type_sizing.csv"
HEADROOM="1.3"   # recommend a tier that covers p95 * headroom

compute_rightsizing() {
  local out="$1"
  info "Computing right-sizing recommendations ..."
  local app_sizing vm_sizing
  app_sizing="$(csv_to_json <"$APP_SIZING" 2>/dev/null || echo '[]')"
  vm_sizing="$(csv_to_json <"$VM_SIZING" 2>/dev/null || echo '[]')"

  _rightsize_apps "$out" "$app_sizing"
  _rightsize_vms  "$out" "$vm_sizing"
  ok "Right-sizing: $(csv_count_rows "${out}/app_rightsizing.csv") app(s), $(csv_count_rows "${out}/vm_rightsizing.csv") instance-group(s)"
}

_rightsize_apps() {
  local out="$1" sizing="$2"
  [ -f "${out}/apps.json" ] || { printf '[]' | write_table "$out" app_rightsizing; return 0; }
  "$JQ_BIN" \
    --argjson sizing "$sizing" --argjson hr "$HEADROOM" \
    --slurpfile utilf "${out}/app_utilization.json" '
    ( ($utilf[0] // []) | map({ (.org+"|"+.space+"|"+.app): . }) | add // {} ) as $um
    | ( $sizing | map(.mem_mb|tonumber) | sort ) as $tiers
    | def tier_for($target): ($tiers | map(select(. >= $target)) | first);
    [ .[] | . as $a
      | ($um[.org+"|"+.space+"|"+.name] // null) as $u
      | (($u == null) or ($u.insufficient_data == true)) as $insf
      | (.memory_mb // 0) as $cm
      | (.instances_desired // 0) as $ci
      | ($u.mem_mb_p95 // null) as $p95m
      | ($u.cpu_pct_p95 // null) as $p95c
      | (if $insf then $cm else (tier_for(($p95m // 0) * $hr) // $cm) end) as $recm
      | (if (.state=="STARTED" and $ci==1) then 2 else $ci end) as $reci
      | { org:.org, space:.space, app:.name,
          basis: (if $insf then "allocated" else "p95" end),
          configured_mem_mb: $cm, configured_instances: $ci,
          p95_mem_mb: $p95m, p95_cpu_pct: $p95c,
          rec_mem_mb: $recm, rec_instances: $reci,
          fits: ($recm <= $cm),
          note: (if $insf then "sized on allocated capacity (no history)"
                 elif ($recm < $cm) then "downsize candidate"
                 elif ($reci > $ci) then "add instance for HA"
                 else "right-sized" end) } ]' \
    "${out}/apps.json" | write_table "$out" app_rightsizing
}

_rightsize_vms() {
  local out="$1" sizing="$2"
  [ -f "${out}/vm_utilization.json" ] || { printf '[]' | write_table "$out" vm_rightsizing; return 0; }
  "$JQ_BIN" \
    --argjson sizing "$sizing" --argjson hr "$HEADROOM" \
    --slurpfile instf "${out}/instances.json" '
    ( ($instf[0] // []) | map({ (.deployment+"|"+.instance_group): .vm_type }) | add // {} ) as $vt
    | ( $sizing | map({name:.name, cpu:(.cpu|tonumber), ram_mb:(.ram_mb|tonumber)}) | sort_by(.ram_mb) ) as $cat
    | ( $cat | map({(.name): .ram_mb}) | add // {} ) as $ramOf
    | def vm_for($ram): ($cat | map(select(.ram_mb >= $ram)) | first);
    [ group_by(.deployment + "|" + .instance_group)[]
      | { dep:.[0].deployment, ig:.[0].instance_group,
          insf:(.[0].insufficient_data // true),
          p95c:([ .[].cpu_pct_p95 // 0 ] | max // 0),
          p95m:([ .[].mem_pct_p95 // 0 ] | max // 0) } ]
    | [ .[] | . as $g
        | ($vt[$g.dep+"|"+$g.ig] // "") as $cur
        | ($ramOf[$cur] // null) as $cram
        | (if ($cram == null) then null else (($g.p95m/100)*$cram*$hr) end) as $needmb
        | (if ($g.insf or ($needmb == null)) then null else (vm_for($needmb).name) end) as $rec
        | { deployment:$g.dep, instance_group:$g.ig, vm_type:$cur,
            basis: (if $g.insf then "allocated" else "p95" end),
            configured_ram_mb: ($cram // null),
            p95_cpu_pct: $g.p95c, p95_mem_pct: $g.p95m,
            rec_vm_type: ($rec // $cur),
            fits: (if ($rec==null or $cram==null) then true else (($ramOf[$rec] // $cram) <= $cram) end),
            note: (if $g.insf then "sized on allocated capacity (no history)"
                   elif ($rec != null and $rec != $cur and ($ramOf[$rec] // 0) < $cram) then "downsize candidate"
                   else "right-sized" end) } ]' \
    "${out}/vm_utilization.json" | write_table "$out" vm_rightsizing
}
