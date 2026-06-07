#!/usr/bin/env bash
#
# lib/collect_raw.sh — capture ADDITIONAL read-only resources, as-is.
#
# The collectors already auto-archive every response they fetch into
# RUN_DIR/raw/<plane>/<name>.json (see raw_save in common.sh). This pass widens
# coverage with extra read-only endpoints that aren't normalized into a schema
# table, so the raw/ archive is a faithful, near-complete snapshot of the
# foundation's resources.
#
# SAFETY: only vetted NON-SECRET endpoints are requested here. Endpoints known
# to return secret material are deliberately NOT fetched:
#   - Ops Manager: /staged|deployed/.../properties, /director/properties,
#     /iaas_configurations, /credentials, product/director manifests
#   - BOSH: cpi-config (IaaS creds), deployment manifests
#   - Cloud Foundry: /v3/apps/:guid/env, environment_variable_groups
# raw_save() also refuses to write any resource whose name hints at secrets.
#
# Sourced by pcfcensus; requires lib/common.sh + the read-only wrappers.

collect_raw() {
  local out="$1"
  raw_enabled || { info "Raw capture disabled (--no-raw)."; return 0; }
  info "Capturing additional read-only resources (verbatim) ..."

  # --- BOSH (non-secret config + activity) ---
  bosh_query bosh_cloud_config   cloud-config   --json >/dev/null 2>&1 || true
  bosh_query bosh_runtime_config runtime-config --json >/dev/null 2>&1 || true
  bosh_query bosh_tasks_recent   tasks --recent --json >/dev/null 2>&1 || true

  # --- Cloud Foundry (non-secret v3 lists) ---
  cf_get_paginated cf_tasks                 /v3/tasks                    >/dev/null 2>&1 || true
  cf_get_paginated cf_deployments           /v3/deployments              >/dev/null 2>&1 || true
  cf_get_paginated cf_service_route_bindings /v3/service_route_bindings  >/dev/null 2>&1 || true

  # --- Ops Manager (non-secret) ---
  om_get om_stemcell_assignments /api/v0/stemcell_assignments >/dev/null 2>&1 || true

  ok "Extra raw resources captured (vetted non-secret endpoints only)."
}
