# Security Policy

## Reporting a vulnerability

Please report security issues **privately**. Do **not** open a public issue.

- Use GitHub's **"Report a vulnerability"** (Security advisories) on this repo, or
- email the maintainer listed in `CODEOWNERS`.

Include: affected version (`pcfcensus version`), reproduction steps, and impact.
You'll get an acknowledgement within a few business days.

## Security posture

pcfcensus is built to be safe to run against a production foundation:

- **Strictly read-only.** Every Ops Manager / BOSH / Cloud Foundry call goes
  through a per-plane wrapper that allowlists read-only verbs and forces `curl`
  verbs to HTTP GET. A build-time test fails CI if any mutating verb appears in
  the code or if a control-plane binary is invoked outside its wrapper.
- **No secret values.** Passwords, client secrets, and tokens are read from the
  environment, the OS keyring, or an interactive prompt — never written to a
  profile, and redacted from logs and stdout. CredHub / product secret **values**
  are never read; only certificate metadata (subject/issuer/expiry).
- **Pinned, checksum-verified tooling.** `setup.sh` verifies each vendored CLI
  against `checksums.txt` (trust-on-first-use, then strict). `pcfcensus upgrade`
  verifies release downloads against the release `checksums.txt` and uses a fixed,
  non-overridable upstream.
- **Least privilege.** Run with dedicated read-only identities per plane (see
  the README "Required roles / scopes" section).
- **Owner-only files.** Profiles, `.env`, and run output default to mode 600/`umask 077`.

## Supported versions

The latest released minor version receives security fixes. Pin a version and
upgrade with `pcfcensus upgrade`.
