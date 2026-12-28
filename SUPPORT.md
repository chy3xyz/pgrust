# Support policy

pgrust is currently **`v0.4-beta` and is not production-supported**. There is
no LTS release, no guaranteed response SLA, and no backport window for older
pre-release builds. The full policy (version lifecycle, platform support,
security reporting, deprecation, and the gates required before a GA/LTS
claim) is in [`docs/release/support-policy.md`](docs/release/support-policy.md).

## Quick summary

| Version | Support status |
| --- | --- |
| `v0.4-beta` (current) | Best-effort fixes on `main` / current beta only |
| Older pre-`v0.4-beta` builds or forks | Unsupported — re-test on current beta |
| Production / LTS | **None** — do not use as a production primary database |

- **Bug reports / questions:** open an issue in the repository
  (`https://github.com/chy3xyz/pgrust/issues`) with version, platform, build
  info (`BUILD_INFO.json`), reproduction SQL/logs, and whether you are using
  a release tarball or a local build.
- **Security vulnerabilities:** do **not** open a public issue; follow
  [`SECURITY.md`](SECURITY.md) (GitHub private vulnerability reporting).
- **Production-readiness status:** [`README.md`](README.md) "Status" and
  [`docs/production/README.md`](docs/production/README.md); known gaps are
  tracked in [`docs/production/verification-gaps.md`](docs/production/verification-gaps.md).
- **Release/supply-chain verification:** [`docs/release/process.md`](docs/release/process.md),
  [`docs/release/supply-chain.md`](docs/release/supply-chain.md),
  [`docs/release/container-signing.md`](docs/release/container-signing.md).
