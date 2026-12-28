# pgrust support and lifecycle policy

Status: current policy for `v0.4-beta` (2026-12-28). This document does not
make pgrust production-supported; `README.md` "Status" and the production
exit gates in `docs/production/README.md` remain authoritative.

## Support tiers

| Tier | Versions | Support |
| --- | --- | --- |
| **Beta (current)** | `v0.4-beta` / `main` | Best-effort community fixes; no SLA, no guaranteed response time, no backport window. |
| **Older pre-release builds / forks** | any pre-`v0.4-beta` build or fork | Unsupported. Re-test on the current beta or `main`. |
| **Production / LTS** | none | **No production-supported or LTS version exists yet.** |

There is no bug bounty, commercial support contract, or fixed security
response SLA. Security reports are handled on a best-effort basis through
GitHub private vulnerability reporting as described in `SECURITY.md`.

## Platform support (beta)

Release tarballs are built for:

- Linux x86_64 and aarch64 (glibc 2.34+; Debian 12 / Ubuntu 22.04 /
  RHEL 9 or newer), plus tuned `znver3` / `neoverse_v2` variants.
- macOS arm64 and x86_64 (macOS 11+; beta artifacts are ad-hoc signed unless
  Apple Developer ID signing/notarization secrets are configured in release).

Windows and other platforms are not supported release targets. Local/Linux
Docker validation evidence for beta builds is recorded under
`docs/production/`; hosted CI execution has been unavailable while GitHub
Actions is disabled on the fork.

## Lifecycle and GA/LTS prerequisites

A production/GA designate requires closing the production exit gates
(`docs/production/README.md` G0–G4), including clean 24h/72h soak on a
wake-safe host, production multi-host HA/fencing validation, external
security audit, release signing/notarization/provenance, supported upgrade
and backup/PITR cutover paths, and a documented support/SLA commitment. An
LTS designate additionally requires a declared maintenance window, backport
policy, and owner staffing; neither has been approved.

Deprecations or breaking changes will be documented in `CHANGELOG.md` and
release notes; pre-GA formats and on-disk data directories may change without
an in-place upgrade guarantee (`docs/architecture/format-and-upgrade-policy.md`).
No stable native C extension ABI exists
(`docs/production/ecosystem-gap-analysis.md`); unsupported extensions are
refused fail-closed by migration preflight.

## Reporting and contacts

- Security: see `SECURITY.md` (GitHub private vulnerability reporting).
- Bugs/feature requests: repository issue tracker with version, platform,
  `BUILD_INFO.json` commit/build info, and minimal reproduction.
- Release/supply-chain verification: `docs/release/process.md`,
  `docs/release/supply-chain.md`, `docs/release/container-signing.md`.
