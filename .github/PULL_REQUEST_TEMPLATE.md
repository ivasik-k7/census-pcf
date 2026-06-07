<!-- Thanks for contributing to pcfcensus! -->

## What & why

<!-- What does this change and why? Link any issue. -->

## Read-only safety checklist (required)

- [ ] No new code path can mutate Ops Manager, BOSH, or Cloud Foundry.
- [ ] All control-plane calls go through `om_ro` / `bosh_ro` / `cf_ro`.
- [ ] Any new `om`/`cf curl` use is GET-only (no `-X` non-GET, no request body).
- [ ] `bash ./tests/test_readonly.sh` passes.

## Quality checklist

- [ ] New/changed columns are reflected in `share/schema.json`.
- [ ] Added/updated fixtures + tests; `./tests/run_tests.sh` is green.
- [ ] `shellcheck` clean (`shellcheck -S error pcfcensus setup.sh lib/*.sh`).
- [ ] `CHANGELOG.md` (Unreleased) and docs updated where relevant.
