# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Raw resource archive: every read-only response is saved verbatim (redacted)
  under `raw/<plane>/<name>.json` with a `raw/index.json` manifest, plus extra
  vetted-safe endpoints (bosh cloud/runtime-config + recent tasks, cf
  tasks/deployments/service-route-bindings, om stemcell assignments). A
  secret-name guard refuses to persist sensitive resources; `--no-raw` disables.
- Risk rules: apps on EOL stack (high) / deprecated-or-EOL buildpack, suspended
  orgs, risky feature flags (e.g. `diego_docker`), persistent disk pressure
  (`THRESHOLD_DISK_PCT`), and BOSH VM cpu/mem saturation (`THRESHOLD_VM_SAT_PCT`).
- Report: "Fleet by vm_type" rollup and "Utilization hotspots (p95)" (busiest
  apps + BOSH instances) sections in summary.md/html.
- Prometheus/Healthwatch historical p95: when `PROM_URL` is set, per-app cpu/mem
  p95 over `PERF_WINDOW_DAYS` is queried (template-driven via `PROM_CPU_QUERY` /
  `PROM_MEM_QUERY`, GET-only, token-redacted) and flips that app's
  `insufficient_data` to false; uncovered apps stay point-in-time.
- Initial release of **PCF Census** (`pcfcensus`): a strictly read-only inventory
  and upgrade/migration readiness assessment CLI for PCF/Tanzu foundations across
  **Ops Manager**, **BOSH**, and **Cloud Foundry**.
- Per-plane read-only wrappers (`om_ro`, `bosh_ro`, `cf_ro`): allowlist of
  read-only verbs (deny-by-default) and GET-only `curl`, enforced by a build-time
  static guard.
- Collectors: Ops Manager (products/tiles + drift, certificates with expiry,
  networks, AZs, vm_types, vm_extensions, errands); BOSH (deployments, releases,
  stemcells, the instances fleet table, persistent + orphaned disks); Cloud
  Foundry via CAPI v3 (orgs, spaces, apps, app instances, services, brokers,
  offerings, plans, routes, domains, buildpacks, stacks, quotas, isolation
  segments, security groups, feature flags, role counts).
- Utilization: point-in-time CF app stats + BOSH `--vitals`, with an optional
  Prometheus/Healthwatch window (`PROM_URL`) for p95; `insufficient_data` fallback.
- Risk/readiness analysis: severity-sorted blockers with per-entity
  ready/needs-work/blocked status; certificate expiry; EOL flagging against an
  editable support matrix; drift, health, resilience, service, security, quota,
  and footprint rules.
- Right-sizing: app memory tier + BOSH `vm_type` recommendations from p95 usage.
- Output: CSV + JSON per category (single-sourced columns from
  `share/schema.json`), combined `inventory.json`, `summary.md` + self-contained
  `summary.html`, redacted `run.log`; attribution credit line in all outputs.
- Pluggable uploader (local/NFS default, plus `s3://`, `gs://`, `az://`, `sftp://`,
  `https://`/JFrog), cron `schedule`, checksum-verified self-`upgrade`, and shell
  `completion` (bash/zsh/fish).
- `setup.sh` vendors pinned, checksum-verified `om`/`bosh`/`cf`/`jq` and installs
  the CLI; offline/air-gapped supported.
- Offline fixture mode and a 140+ assertion test suite (read-only guard, schema
  conformance, collector normalization, analysis, right-sizing, report, CLI).

[Unreleased]: https://github.com/ivasik-k7/pcfcensus/commits/main
