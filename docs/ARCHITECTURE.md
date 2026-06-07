# pcfcensus architecture

A single-binary-free bash tool that orchestrates the official `om`, `bosh`, and
`cf` CLIs (+ `jq`) read-only, normalizes their output against a single schema,
analyzes risk/readiness, and renders a report.

## Pipeline

```
parse args ─▶ resolve config/profile ─▶ prepare_connection (resolve secrets, login)
   │
   └─▶ scan:
         collect_foundation   (Ops Manager)   ┐
         collect_bosh         (BOSH)          ├─▶ per-table  <name>.json + <name>.csv
         collect_cf           (Cloud Foundry) ┘
         collect_metrics      (cf stats + bosh vitals; enriches apps)
         analyze_risks        (blockers + readiness; fills eol)
         compute_rightsizing  (app + vm_type recommendations)
         generate_report      (summary.md + summary.html)
         assemble_inventory   (inventory.json from all tables)
         [upload_run]         (optional --dest)
```

Each collector is non-fatal: a failure is logged (redacted), the run continues,
and the process exits `4` (partial).

## Read-only enforcement (the safety core)

Three chokepoints — `lib/om_ro.sh`, `lib/bosh_ro.sh`, `lib/cf_ro.sh`:

- A **deny-by-default allowlist** of read-only verbs per plane. A verb not on the
  list is refused before execution.
- `om curl` / `cf curl` are **forced to GET**: `_om_assert_get` / `_cf_assert_get`
  reject `-X` (non-GET) and any request body.
- The control-plane binary is referenced only inside its wrapper (and defined in
  `common.sh`). `tests/test_readonly.sh` statically greps the tree and fails the
  build on any mutating verb or stray binary reference.
- `om credentials` and `om bosh-env` are intentionally **excluded** so secret
  values are never read.

## Fixture mode

`PCFCENSUS_FIXTURES=<dir>` (or `--fixtures`, or `demo`) makes every named query
(`om_query`/`bosh_query`/`cf_query`) return `<dir>/<name>.json` instead of
contacting a foundation. The verb is still validated against the allowlist, so
tests exercise the guard. The entire pipeline runs offline this way.

## Schema is the single source of truth

`share/schema.json` defines every table's columns (CSV order) and its key in
`inventory.json`. Collectors build CSV headers from it via `schema_keys`, and
`write_table` emits the `.json`/`.csv` pair. `tests/test_pipeline.sh` asserts every
emitted CSV header equals the schema, so output can't drift.

## Raw resource archive

Every `*_query` (and `cf_get_paginated`) tees its response into
`RUN_DIR/raw/<plane>/<name>.json` via `raw_save` (common.sh), so the foundation's
resources are captured **as-is**, not only the normalized tables. `collect_raw.sh`
widens coverage with extra vetted-safe endpoints. `raw_save`:
- runs output through `redact` (scrubs any registered secret), and
- refuses any resource whose name hints at secret material (`*properties*`,
  `*cred*`, `*secret*`, `*manifest*`, `*_env*`, `*iaas*`, `*token*`) — defence in
  depth on top of the collectors never requesting such endpoints.

`raw_index` writes `raw/index.json` (file + byte size). `--no-raw` disables the
whole archive (`RAW_DIR` stays unset → `raw_save` is a no-op).

## Config & secrets

`load_config` sources a profile/.env but lets pre-existing env vars win
(env > file); CLI flags win over both. Secrets are resolved at run time from env,
the OS keyring, or a prompt, registered for redaction, and exported to the env
each CLI reads. Profiles never contain secrets.

## Adding a collector / table / rule

1. Add the table + columns to `share/schema.json`.
2. In the relevant `collect_*.sh`, fetch via the read-only wrapper and pipe the
   normalized array through `write_table "$out" <table>`.
3. Add a fixture under `tests/fixtures/` and assertions in `tests/test_pipeline.sh`.
4. For a new risk, add a finding object in `analyze_risks.sh` and a check in
   `tests/test_analysis.sh`. EOL data goes in `matrices/support_matrix.csv`.
