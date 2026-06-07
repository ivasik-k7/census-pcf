# Contributing to PCF Census

Thanks for helping improve `pcfcensus`! A few ground rules keep this tool safe
and consistent.

## The one rule that cannot break: read-only

pcfcensus is **strictly read-only**. Contributions must never add a code path
that can mutate Ops Manager, BOSH, or Cloud Foundry.

- All control-plane access goes through `om_ro` / `bosh_ro` / `cf_ro` (in
  `lib/{om,bosh,cf}_ro.sh`). Add new read verbs to the relevant allowlist; never
  bypass the wrapper or invoke `om`/`bosh`/`cf` directly elsewhere.
- `om`/`cf curl` must stay GET-only. Don't add `-X` (non-GET) or request bodies.
- `tests/test_readonly.sh` enforces this and **will fail CI** if violated.

## Dev setup

```bash
./setup.sh                  # vendors om/bosh/cf/jq into ./bin
./tests/run_tests.sh        # full offline suite (fixtures; no live foundation)
```

Everything is developed against `tests/fixtures/`. Run any path offline with
`--fixtures tests/fixtures` (this is what `pcfcensus demo` does).

## Conventions

- **Schema is single-sourced.** Output columns live in `share/schema.json`.
  Add/extend a table there first; collectors build CSV keys from it via
  `schema_keys`, and `tests/test_pipeline.sh` asserts every CSV header matches.
- **One concern per `lib/*.sh` module**; small functions; comment the *why*.
- **No secrets in logs.** Use `redact_register` for any secret; human output to
  stderr, machine data to stdout.
- Pass `jq` helper preludes by **concatenating** into the program string
  (`"${JQ_HELPERS}"'...'`), never as a separate argument.
- Lint locally: `bash -n` and `shellcheck` clean.

## Pull requests

1. Branch from `main`.
2. Add/extend fixtures + tests for any new collector, rule, or column.
3. `./tests/run_tests.sh` green; `shellcheck lib/*.sh pcfcensus setup.sh` clean.
4. Update `CHANGELOG.md` (Unreleased) and docs/README as needed.
5. Keep commits focused; explain the reasoning in the PR description.

By contributing you agree your contributions are licensed under Apache-2.0.
