# Required roles & scopes (least privilege)

pcfcensus is read-only; use dedicated read-only identities as defence in depth.
The three planes are configured **directly and independently**.

## Ops Manager (`om`)

Either:
- An admin user with **read** access (the Ops Manager UI admin or a UAA user), or
- A UAA client with read scopes (`opsman.admin` is broad; prefer a read-only
  custom client where your version supports it).

Set `OM_TARGET` and either `OM_USERNAME`/`OM_PASSWORD` or `OM_CLIENT_ID`/`OM_CLIENT_SECRET`.

Used only for GET on: `/api/v0/info`, `/api/v0/diagnostic_report`,
`/api/v0/deployed/products`, `/api/v0/staged/products`,
`/api/v0/staged/pending_changes`, `/api/v0/deployed/certificates`,
`/api/v0/staged/director/{availability_zones,networks,vm_extensions}`,
`/api/v0/vm_types`, `/api/v0/staged/products/{guid}/errands`.

## BOSH (`bosh`)

A director UAA client restricted to read scopes, e.g.:

```
bosh.<DIRECTOR_UUID>.read    (or bosh.read on older directors)
```

Set `BOSH_ENVIRONMENT`, `BOSH_CLIENT`, `BOSH_CLIENT_SECRET`, `BOSH_CA_CERT`.

Used only for: `environment`, `deployments`, `releases`, `stemcells`, `vms`,
`instances --details [--vitals]`, `disks --orphaned` (all `--json`).

## Cloud Foundry (`cf`)

Either:
- A user granted the **global auditor** role, or `OrgAuditor` + `SpaceAuditor` on
  the orgs/spaces you scan, or
- A UAA client with read scopes (`cloud_controller.read`, plus
  `cloud_controller.global_auditor` for estate-wide reads).

Set `CF_API` and either `CF_USERNAME`/`CF_PASSWORD` or `CF_CLIENT_ID`/`CF_CLIENT_SECRET`.

Used only for CAPI **v3** GETs (organizations, spaces, apps, processes + stats,
service_instances, service_brokers/offerings/plans, routes, domains, buildpacks,
stacks, organization_quotas, space_quotas, security_groups, feature_flags,
isolation_segments, roles, service_credential_bindings).

## Optional: Prometheus / Healthwatch (historical p95)

Set `PROM_URL` (and `PROM_TOKEN` for Bearer auth) to pull a `PERF_WINDOW_DAYS`
window of per-app p95 cpu/memory instead of point-in-time only. Metric names
vary by exporter, so the PromQL is template-driven — override the defaults to
match your deployment (`%G%` = app guid, `%W%` = window days):

```bash
export PROM_URL="https://healthwatch.example.com/prometheus"
export PROM_CPU_QUERY='quantile_over_time(0.95, app_cpu{app_id="%G%"}[%W%d])'
export PROM_MEM_QUERY='quantile_over_time(0.95, app_memory_bytes{app_id="%G%"}[%W%d]) / 1048576'
```

Only `GET /api/v1/query` is issued. Apps with no matching series stay
point-in-time (`insufficient_data=true`).

## Verifying

```bash
pcfcensus --profile <name> doctor      # checks endpoints + credential source
pcfcensus --profile <name> --dry-run   # read-only connectivity to each reachable plane
```
