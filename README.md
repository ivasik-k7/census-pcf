# PCF Census (`pcfcensus`)

`pcfcensus` performs a **strictly read-only** inventory and upgrade/migration
readiness assessment of a Pivotal / VMware Tanzu (PCF / TAS) foundation — across
**Ops Manager**, **BOSH**, and **Cloud Foundry**. It captures configuration,
utilization, and risk across the estate and emits machine-readable data
(CSV + JSON) plus a human-readable assessment report, then optionally ships the
run to external object storage.

## Read-only guarantee

pcfcensus **never** creates, modifies, scales, stops, starts, restages, pushes,
deletes, binds, configures, applies changes, or runs errands/tasks against any
plane — only read/query/GET calls. It's **enforced, not just promised**:

- All control-plane access goes through one wrapper per CLI — `om_ro`,
  `bosh_ro`, `cf_ro` — each an **allowlist of read-only verbs** (deny-by-default).
- `om curl` and `cf curl` are **forced to HTTP GET**: any `-X POST|PUT|PATCH|DELETE`
  or request body is refused before execution.
- A build-time test ([tests/test_readonly.sh](tests/test_readonly.sh)) greps the
  whole codebase and **fails the build** if any mutating verb appears, or if a
  control-plane binary is invoked outside its wrapper.
- CredHub / product **secret values are never read** — only certificate metadata
  (subject/issuer/expiry) exposed by Ops Manager.

Use dedicated **read-only identities** as defence in depth (see below).

## Quick start

```bash
./setup.sh                  # downloads pinned om/bosh/cf/jq (checksum-verified), installs the CLI
pcfcensus demo              # see the FULL pipeline on bundled sample data — no foundation, no creds
pcfcensus configure prod    # set OM/BOSH/CF endpoints + read-only accounts (aws-cli style)
pcfcensus doctor            # readiness check — tells you exactly what's missing
pcfcensus --profile prod --dry-run   # safe first contact: read-only connectivity to each plane
pcfcensus --profile prod             # full scan
```

Requires **bash 4+** (macOS: `brew install bash`), plus `curl`/`wget` and `tar`.
No root needed — tools install into `./bin`.

## Commands

| Command                                     | What                                                                 |
| ------------------------------------------- | -------------------------------------------------------------------- |
| `pcfcensus [scan]`                          | collect inventory + utilization + risk/readiness analysis            |
| `pcfcensus demo`                            | full scan on bundled fixtures (no foundation/credentials)            |
| `pcfcensus configure [P]`                   | create/update a profile — interactive or `--set KEY=VAL`             |
| `pcfcensus config`                          | print effective config + credential **source** (never values)        |
| `pcfcensus doctor`                          | diagnose readiness + next steps (offline)                            |
| `pcfcensus profiles [show P]`               | list / print profiles                                                |
| `pcfcensus upload DIR --dest URL`           | ship a run to a path, s3://, gs://, az://, sftp://, https:// (JFrog) |
| `pcfcensus schedule add\|list\|remove\|run` | cron job that scans + uploads (5 presets)                            |
| `pcfcensus upgrade`                         | self-update from GitHub Releases (checksum-verified)                 |
| `pcfcensus completion bash\|zsh\|fish`      | shell completion                                                     |

`pcfcensus help` (or `pcfcensus <command> --help`) prints the full reference.
Global flags: `-p/--profile`, `-n/--dry-run`, `--org/--space/--deployment/--app`,
`--perf-days`, `--format json`, `-q/-v`, `--no-color`, `--fixtures DIR`.

## Required roles / scopes (least privilege)

| Plane             | Identity                                                                         | What it needs                                                                                                                                                                |
| ----------------- | -------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Ops Manager**   | admin **read** user, or a UAA client with read scopes                            | `OM_USERNAME`/`OM_PASSWORD` **or** `OM_CLIENT_ID`/`OM_CLIENT_SECRET`. Used only for GET on `/api/v0/*` (info, products, certificates, networks, vm_types, errands).          |
| **BOSH**          | a director UAA client with `bosh.*.read`                                         | `BOSH_CLIENT`/`BOSH_CLIENT_SECRET`, `BOSH_ENVIRONMENT`, `BOSH_CA_CERT`. Read commands only (`deployments`, `vms`, `instances`, `stemcells`, `releases`, `disks --orphaned`). |
| **Cloud Foundry** | **global auditor** (or `OrgAuditor`+`SpaceAuditor`), or a read-scoped UAA client | `CF_USERNAME`/`CF_PASSWORD` **or** `CF_CLIENT_ID`/`CF_CLIENT_SECRET`. CAPI **v3** GETs only.                                                                                 |

Credentials for the three planes are configured **directly and independently**.

## Configuration & credentials

Profiles (non-secret) live in `~/.config/pcfcensus/profiles/<name>.env`. Passwords,
client secrets, and tokens are **never stored in a profile** — supply them via
environment variables, the OS keyring, or an interactive prompt (chosen at
`configure` time). Logs are redacted; secrets never reach `run.log` or stdout.
`.env`/profiles are mode 600.

Override precedence: **CLI flag › env var › `--profile` › repo `.env` › defaults**.

See [config.example.env](config.example.env) for every setting.

## What it collects

- **Ops Manager** — OM/director versions, IaaS, SSL mode, pending changes; tiles
  (staged vs deployed + drift, assigned stemcell); certificates (subject/issuer/
  **expiry + days remaining**); networks, AZs, vm_types, vm_extensions; errands.
- **BOSH** — deployments (releases/stemcells, cloud-config drift); releases
  (used-by, multi-version drift); stemcells (os/version/cpi, used-by, EOL); the
  core **instances** fleet table (process_state, az, vm_type, ips, cids, agent,
  stemcell, ignore/bootstrap); persistent + orphaned disks.
- **Cloud Foundry** (CAPI v3) — orgs, spaces, apps (state, instances, memory/disk,
  buildpacks, stack, routes, health check), per-instance app stats, services
  (offering/plan/broker, bound apps, last operation, **upgrade available**),
  brokers/offerings/plans, routes (incl. orphaned), domains, buildpacks, stacks
  (cflinuxfs3→fs4), quotas, isolation segments, security groups (ASGs),
  feature flags, role counts.
- **Utilization** — point-in-time CF app stats + BOSH `--vitals` (cpu/mem/disk),
  rolled up per app / instance group. Set `PROM_URL` for a Prometheus/Healthwatch
  window with true p95; absent it, entities are flagged `insufficient_data` and
  sized on allocated capacity.

## Risk / readiness analysis (the headline feature)

Each entity is assessed for upgrade/operations/migration risk with a severity
(**high/medium/low**) and a per-entity status (**ready / needs-work / blocked**),
consolidated into a severity-sorted `blockers` table. Rules (editable in
[matrices/](matrices/) + config thresholds) cover:

- Certificates expiring within N days · EOL/unsupported tiles, stemcells,
  buildpacks, **stacks (cflinuxfs3→cflinuxfs4)** · staged≠deployed + cloud-config
  drift · unhealthy BOSH instances · crashed / 0-running / stopped apps ·
  single-instance (no HA), no-route, weak health-check apps · failed service ops
  and **upgrade-available** services · ASGs allowing `0.0.0.0/0` · orgs at/over
  quota · oversized apps · orphaned routes/disks.

## Right-sizing

Maps each app to a recommended memory tier ([matrices/app_sizing.csv](matrices/app_sizing.csv))
and each BOSH instance group to a candidate `vm_type`
([matrices/vm_type_sizing.csv](matrices/vm_type_sizing.csv)) from observed p95 usage.
With no metrics history the basis is "allocated" and configured capacity is kept.

## Output

Each run writes `./output/<UTC-timestamp>/`: a CSV **and** JSON per category, a
combined `inventory.json`, a `summary.md` + self-contained `summary.html`
assessment report (estate totals, readiness, top blockers, certs expiring soon,
EOL summary, per-org/per-deployment/vm_type rollups, utilization hotspots,
right-sizing summary), and a redacted `run.log`. Column order is single-sourced
from [share/schema.json](share/schema.json) and guarded by a test so output can't
drift.

Alongside the curated tables, every read-only response is archived **as-is** under
`raw/<plane>/<name>.json` (Ops Manager / BOSH / Cloud Foundry), with a
`raw/index.json` manifest — so nothing the tool reads is lost. The raw layer is
redacted and **never** writes secret-bearing resources (product/director
properties, credentials, IaaS config, app env, manifests) by design. Disable it
with `--no-raw`.

`--format json` puts a machine-readable result (run dir, counts, partial flag) on
stdout; human output always goes to stderr.

## Upload & schedule

```bash
pcfcensus upload ./output/2026... --dest /mnt/share/pcfcensus     # default: local/NFS
pcfcensus --profile prod --dest s3://bucket/pcfcensus             # ship at end of scan
pcfcensus schedule add --profile prod --preset 3                  # daily 02:00 scan + upload
```

Schemes: a local/NFS path (default), `s3://`, `gs://`, `az://`, `sftp://`,
`https://` (PUT / JFrog Artifactory). Auth via the ambient chain (`AWS_*`, gcloud,
az, ssh) or `UPLOAD_TOKEN` (Bearer).

## Exit codes

`0` ok · `2` usage/bad args · `3` connectivity/auth · `4` partial data ·
`130` interrupted · `1` other.

## Testing

```bash
./tests/run_tests.sh        # 140+ offline assertions, no live foundation
```

Everything is developed against mock fixtures in [tests/fixtures/](tests/fixtures/).
Set `PCFCENSUS_FIXTURES=<dir>` (or `--fixtures`) to run the whole pipeline offline.

## Project layout

```
setup.sh                 installer (om/bosh/cf/jq + CLI), idempotent
pcfcensus                main bash entrypoint
lib/                     common, the three read-only wrappers, collectors, analysis, report, ops
share/schema.json        single source of truth for output columns
matrices/                editable EOL/support + sizing tables
tests/                   fixture-based suite + read-only guard + schema conformance
docs/                    design notes
```

## Versioning & releases

Version is **git-tag driven** (`git describe`): on a tag it's `1.2.3`; between
tags `1.2.3-N-g<hash>`; with no tags `<VERSION>-g<hash>`. An installed release
tarball reports the `VERSION` it shipped with. Check it: `pcfcensus version`.

CI ([.github/workflows](.github/workflows)) lints (`bash -n` + shellcheck) and runs
the full fixture suite on Linux + macOS; `build.yml` produces source + **offline
bundle** artifacts; `release.yml` (tag-driven) publishes a tarball + a
`checksums.txt` that `pcfcensus upgrade` verifies.

### Air-gapped install

```bash
tar xzf pcfcensus-<ver>-offline-linux-amd64.tgz && cd pcfcensus
./setup.sh --offline        # tools already bundled — no download
./pcfcensus demo
```

## License & project

Licensed under the **Apache License 2.0** — see [LICENSE](LICENSE) and [NOTICE](NOTICE).

- Contributing: [CONTRIBUTING.md](CONTRIBUTING.md) · Conduct: [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)
- Security: [SECURITY.md](SECURITY.md) (report privately) · Changes: [CHANGELOG.md](CHANGELOG.md)

© 2026 Ivan Kovtun.
