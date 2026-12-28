# External Security Audit Readiness Package

Status: W70 preparation deliverable (2026-12-22). This is an audit
package/index for maintainers and prospective auditors, **not** an audit
report, certification, or production-readiness claim. pgrust is `v0.4-beta`
and is not recommended for production use (`README.md`, "Status"). An
independent external security audit is a GA requirement
(`docs/production/GOALS.md` G4 exit gate) and has **not** been commissioned or
completed at this commit. This document records what an auditor can review
today, what evidence exists, what is explicitly missing, and the checklist to
start and close an engagement.

Read together with:

- [`SECURITY.md`](../../SECURITY.md) — vulnerability disclosure policy,
  supported versions, intake channel status, and response targets.
- [`docs/security/threat-model.md`](threat-model.md) — assets, trust
  boundaries, attacker personas, per-domain threats, and the 2026-12-22
  status update.
- [`docs/security/hardening.md`](hardening.md) — operator hardening checklist
  and known deployment risks.
- [`docs/security/ratchet.md`](ratchet.md) — static `unsafe`/panic ratchet,
  baseline counts, and its limits.
- [`docs/release/supply-chain-baseline.md`](../release/supply-chain-baseline.md)
  — online cargo-deny/cargo-audit baseline, W52 green re-run, W54 CI wiring,
  and the SBOM/signing/provenance implementation plan.
- [`docs/release/supply-chain.md`](../release/supply-chain.md) — ongoing
  supply-chain policy and target controls.
- [`docs/release/sbom-validation.md`](../release/sbom-validation.md) — W76
  local Docker validation of pinned cargo-cyclonedx 0.5.10 / syft 1.58.0
  SBOM generation, `scripts/release/generate_sbom.sh`, counts, and gaps.
- [`docs/release/release-artifact-validation.md`](../release/release-artifact-validation.md)
  — local Linux aarch64 tarball, release/dist profile, glibc-floor, and Docker
  image validation (W57/W60).
- [`docs/production/README.md`](../production/README.md) and
  [`docs/production/GOALS.md`](../production/GOALS.md) — production-readiness
  index, live verification records, and remaining exit-gate gaps.

## 1. Repository, disclosure, and licensing metadata

| Item | Value |
| --- | --- |
| Canonical upstream repository | <https://github.com/chy3xyz/pgrust> (confirmed public via GitHub API on 2026-12-22; default branch `main`) |
| Release line | `v0.4-beta` (`PostgreSQL 18.6` compatibility; `postgres --version` reports `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`) |
| Disclosure policy | [`SECURITY.md`](../../SECURITY.md) |
| Preferred vulnerability intake | GitHub private vulnerability reporting, <https://github.com/chy3xyz/pgrust/security/advisories/new> (available when enabled in repository settings; maintainers must verify it stays enabled and monitored) |
| Fallback intake | No dedicated security mailbox is published yet. If private reporting is unavailable, do not post exploit details publicly; open a minimal issue without details or use the project channels in [`README.md`](../../README.md) to request a private channel. GA will publish a monitored security contact. |
| License / notices | AGPL-3.0 (`LICENSE`), third-party notices (`NOTICE`, `ACKNOWLEDGEMENTS.md`) |

Private-reporting enablement and the GA monitored contact are maintainer/repo
administration tasks, not code changes in this package. The audit engagement
should confirm a working private channel before auditors send findings.

## 2. Scope and threat boundaries

### 2.1 Architecture boundary summary

pgrust is a Rust rewrite of PostgreSQL 18.6 with a **single-process,
multi-threaded server generation** behind a crash-supervisor parent
([`docs/design/carve-ratifications.md`](../design/carve-ratifications.md) §4;
[`docs/security/threat-model.md`](threat-model.md) §1.1/§3.1):

- Backends and auxiliary workers are threads in one address space sharing OS
  credentials. There is no per-backend process isolation; a fatal signal,
  stack overflow, or memory-safety bug in one backend can terminate the whole
  generation and every concurrent session.
- The default crash supervisor forks a parent that holds listening sockets,
  watches a status pipe, forwards signals, captures crash records, and
  restarts the server child. It is a watchdog, not a security sandbox.
- The SQL boundary is an authorization boundary, not memory isolation.
  Superusers intentionally sit on the OS file/program boundary (`COPY ...
  PROGRAM`, server file functions).
- Inputs crossing trust boundaries include the network/TLS/startup/auth path,
  SQL and protocol payloads, storage/WAL/columnar/Parquet/backup-manifest
  files, replication streams, and build/dependency inputs (including vendored
  C in `third_party/libmimalloc-sys`, `third_party/allocator-api2`, and
  `openssl-src` in `main_main/full`).
- Extensions are compiled into the server (no PostgreSQL C extension ABI and
  no general `dlopen` extension loading carve; [`docs/design/carve-ratifications.md`](../design/carve-ratifications.md) §2).
  Only UTF8 is accepted as the server encoding (2026-09-16 §11 Addendum).

The full trust-boundary diagram, attacker personas P1–P9, assets, abuse cases
AC-1–AC-12, and per-domain threats are in
[`docs/security/threat-model.md`](threat-model.md). The 2026-12-22 status
update there records what has been remediated since the W4 static baseline and
what remains open.

### 2.2 In-scope review areas

Mirroring [`SECURITY.md`](../../SECURITY.md) §Scope, appropriate for an
external audit of the shipped server and release inputs:

- Process model, thread/concurrency model, signal handling, crash supervisor,
  panic/abort paths, restart-loop containment, and memory allocator
  (`pagepool`, Gravity memory manager, vendored mimalloc).
- Network protocol, startup/query/COPY framing, HBA parsing/enforcement,
  SCRAM (including channel binding), TLS/OpenSSL integration, OAuth validation,
  and GSSAPI/PAM/LDAP/RADIUS paths.
- SQL parser, rewrite, planner/optimizer, executor/Gravity, PL/pgSQL, and
  privilege/RLS/`SECURITY DEFINER` enforcement.
- TPDE JIT (`native-code`) compiler/assembler/ELF-mapper, W^X executable
  memory transitions, craftable SQL/program inputs, and tier-0 fallback.
- Storage, buffers, checksums, WAL, crash recovery, pipelined `fsync` worker
  behavior, `pgrcolumnar` format/compaction, Parquet codecs, and backup
  manifests.
- Replication (logical/physical), basebackup/PITR paths, and administration
  tools (`initdb`, `psql`, `waldesc`, `pagemask`, `fuzzgen`, etc. under
  `crates/bin/`).
- `unsafe`/FFI boundaries (OpenSSL, GSSAPI, PAM, libxml2, ICU, RE2, mimalloc,
  `third_party/` patches) and in-tree extensions under `crates/contrib/`.
- Build, dependency, container, deployment-template, and release integrity:
  `Cargo.lock`, `deny.toml`, `Dockerfile`, `deploy/security/*`,
  `deploy/systemd/*`, `deploy/supervisor/*`, release scripts, and docs.

### 2.3 Out of scope / known carves

As in [`SECURITY.md`](../../SECURITY.md) "Out of scope":

- Upstream vulnerabilities without pgrust-specific impact; stock PostgreSQL
  client tools kept in the Docker image (`psql`, `pg_dump`, `pg_restore`,
  `pg_isready`, etc.) belong to the PostgreSQL project.
- Host/deployment misconfiguration contradicting documented hardening, unless
  the templates/defaults themselves cause insecurity.
- Documented beta limitations and feature gaps (no C extension ABI, no native
  `pg_dump`/`pg_restore`/`pg_basebackup`/`pg_verifybackup`/`pg_upgrade`/
  `pg_ctl`/`pg_rewind`/`pg_checksums`, UTF8-only server encoding, no built-in
  encryption at rest, columnar `ON CONFLICT DO UPDATE`/arbiter forms unsupported (W215 admits `MERGE` and `ON CONFLICT DO NOTHING` on plain columnar targets), etc.).
- Attacks requiring an already-compromised superuser/OS account, social
  engineering, physical access, and volumetric L3/L4 DDoS.
- Scanner output without reproducible impact. The read-only
  `crates/postgres-18.6-reference/` snapshot is reference material, not
  compiled product code; `proofs/` vendored C is proof/oracle material.

## 3. Exact version, commit, lockfile, and artifact inputs

Auditors need an immutable target. Record the full commit SHA and artifact
digests in the engagement record; do not substitute a moving branch or
`latest` tag.

| Input | Value / status at W70 (2026-12-22) |
| --- | --- |
| Base commit for this package | `4ab194fa2e353457c154cdb4ef1e9293805913fa` (`main`, on branch `swarm/w70-security-audit` before this docs commit); the audit target must be a later pinned commit or annotated tag, recorded in full |
| Version | `v0.4-beta` (artifact filenames use `0.4-beta`) |
| `Cargo.lock` | Committed; SHA-256 `cc76620c89f8002ca088bbabde6b7f4b6a9155c262a858411c6bf2b2c3e786bd`; 1,158 packages = 946 path/workspace packages (944 workspace members + 2 vendored `[patch.crates-io]` path crates) + 212 crates.io packages, 0 git dependencies (`docs/release/supply-chain-baseline.md` §1/§6) |
| Toolchain | `rust-toolchain.toml` pins `1.96.0` (`rustfmt`, `clippy`); release Linux builds use exact `rustc 1.96.0` in the digest-pinned Debian 12 image below |
| Shipped feature set | `main_main/full` (`cjk-encodings`, `pagepool-global`, `pgcrypto`, `parquet-codecs`, `snowball-languages`, `contrib`, `vendored-openssl`; `native-code` is on by default). `oauth-test-validator` is not in default/`full`; `PGRUST_TEST_MODULES=1` is test-only and must be unset for product artifacts. |
| Build profile | `dist` is the published-artifact/Dockerfile default (fat LTO, stripped); `release` (`thin` LTO) and `fast-profile` are validated in local Linux artifacts (`docs/release/release-artifact-validation.md`). |
| Release tarballs | README lists `linux-x86_64`, `linux-aarch64`, `linux-x86_64-znver3`, `linux-aarch64-neoverse-v2`, `macos-arm64`, `macos-x86_64`, `macos-universal`; `.github/workflows/release.yml` currently builds only `linux-x86_64`, `linux-aarch64`, and `macos-arm64`. The tag-triggered release workflow is **unexecuted** (no hosted release/login run evidence). |
| Local release validation | W57/W60 validated Linux aarch64 `fast-profile`, `release`, and `dist` builds, packaging, `GLIBC_<=2.34` symbol ceiling, unpacked tarball live smoke, and a local release-profile Docker image. Hashes in `docs/release/release-artifact-validation.md` are for test commits (`40a2cf0...`), not a final audit target. |
| Docker image | Published image `malisper/pgrust:v0.4-beta` (multi-arch amd64+arm64) per README; root `Dockerfile` builds fork images and uses digest-pinned `postgres@sha256:f1ea2a1a4fb7b68d4836be1fdcb8a6466a89b072158bf9d97663600538c294c5`, but `RUST_IMAGE=rust:1.96.0-bookworm` is still tag-pinned. No Docker publish/digest automation or recorded audit digest; local W57 image was not pushed. |
| Linux build container | `rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663` (Debian 12 bookworm; multi-arch manifest includes amd64/arm64), with exact Rust 1.96.0 installed via rustup in the release workflow (W60) |
| SBOM / provenance / signatures | **Not attached/signed.** W76 validated local Docker source-SBOM generation (cargo-cyclonedx 0.5.10 CycloneDX 1.5, 1,046 `main_main/full --target all` components all in `Cargo.lock`; syft 1.58.0 inventory and `scripts/release/generate_sbom.sh`; see [`docs/release/sbom-validation.md`](../release/sbom-validation.md)), but no SBOM is attached to a release/signed, no container SBOM, no signed provenance/SLSA attestations, no Sigstore/cosign artifact signatures; macOS binaries are ad-hoc signed only. See §6/§10. |

For the audit target, capture the `BUILD_INFO.json` inside each tarball
(version, commit, target, platform, profile, features, rustc/cargo versions,
`source_date_epoch`, `dirty`) and the release `SHA256SUMS`/`.sha256` files.
Record the immutable Docker image digest, not a tag.

## 4. Build, run, and artifact-validation instructions

### 4.1 Build from source

Host prerequisites per [`README.md`](../../README.md):

- Debian/Ubuntu: `sudo apt-get install -y build-essential pkg-config libre2-dev`
  (plus `libssl-dev` for default non-vendored OpenSSL dev builds).
- macOS: `brew install re2 pkg-config`.

Shipped-feature build (from a clean, pinned checkout):

```bash
cargo build --profile dist --locked \
  -p main_main -p initdb -p psql \
  --features main_main/full
```

For deterministic release inputs, build inside the digest-pinned Debian 12
container above with `CARGO_INCREMENTAL=0 TZ=UTC LC_ALL=C`, Rust `1.96.0`,
and `--locked`; the W60 release workflow and
[`scripts/release/build_release.sh`](../../scripts/release/build_release.sh)
record `BUILD_INFO.json`, sidecar SHA-256, and normalized tarballs. Note the
known reproducibility gap: the Docker-built `postgres` hash differs from the
worktree binary (`/src` vs `/repo` build path), so path remapping is still
unimplemented (`docs/release/release-artifact-validation.md` §4.3;
`docs/release/supply-chain.md` §7).

### 4.2 Run a disposable review instance

`bin/share` must stay beside the binaries (or set `PGRUST_PGSHAREDIR` /
`PGRUST_TZDIR`). The runtime baseline from the harden guide and release
smokes is:

```bash
ulimit -s 65520
RUST_MIN_STACK=33554432 bin/initdb -D /tmp/pgrust-audit --no-locale --encoding UTF8 -U postgres
RUST_MIN_STACK=33554432 bin/postgres -D /tmp/pgrust-audit \
  -k /tmp -p 5432 -c listen_addresses= \
  -c io_method=sync -c max_stack_depth=60000
```

For an exposed/TLS test instance, use
[`deploy/security/pg_hba.conf.template`](../../deploy/security/pg_hba.conf.template)
and
[`deploy/security/postgresql.hardening.conf`](../../deploy/security/postgresql.hardening.conf)
and initialize with `scram-sha-256` (`initdb -A scram-sha-256 --pwfile ...`).
Disposable local harnesses commonly use `-A trust` on a private Unix socket
only; never use `trust` on a network listener. See
[`docs/security/hardening.md`](hardening.md) and
[`docs/runbooks/operations.md`](../runbooks/operations.md).

Useful review entry points:

```bash
# Local/CI static and offline lanes (see scripts/ci/verify-all.sh --list)
python3 scripts/ci/check_doc_paths.py
python3 scripts/ci/security_ratchet.py --check
scripts/release/supply_chain_audit.sh --full          # Docker; online RustSec DB

# Live smoke / regression / isolation harnesses
scripts/ci/live-pgrust-drills.sh --help
scripts/regress/run-sql-regression.sh --help
scripts/regress/run-isolation-overlay.sh --help
scripts/ops/fault_injection_drill.sh --help
```

### 4.3 Release tarball validation

Validate a downloaded or built tarball independently of the distribution host:

```bash
sha256sum -c pgrust-0.4-beta-linux-x86_64.tar.gz.sha256
tar xzf pgrust-0.4-beta-linux-x86_64.tar.gz
cd pgrust-0.4-beta-linux-x86_64/
sha256sum -c SHA256SUMS
python3 -m json.tool BUILD_INFO.json
bin/postgres --version
bin/initdb --version
bin/psql --version
objdump -T bin/postgres | grep -o 'GLIBC_[0-9.]*' | sort -V | tail -1   # must be <= GLIBC_2.34
```

Then run the disposable `initdb`/server/`psql` smoke and inspect
`SHA256SUMS`, `LICENSE`, `NOTICE`, `ACKNOWLEDGEMENTS.md`, `CHANGELOG.md`, and
the expected `bin/share/` layout (48 extension controls in the shipped
`full` artifact; `docs/release/release-artifact-validation.md` §1/§2). The
hosted release workflow's per-platform smoke is described in
[`RELEASE_CHECKLIST.md`](../../RELEASE_CHECKLIST.md) §4, but the workflow
itself has not run from a tag.

### 4.4 Docker review

```bash
# Published beta image (verify digest when an immutable digest is published)
docker run --rm -e POSTGRES_PASSWORD=secret -p 5432:5432 malisper/pgrust:v0.4-beta

# Local fork image from a pinned checkout (dist default; release is faster)
scripts/build-image.sh
IMAGE_NAME=pgrust-fork:local PGRUST_CARGO_PROFILE=release scripts/build-image.sh
```

The image replaces stock PostgreSQL server binaries with pgrust's
`postgres`/`initdb` and keeps stock PostgreSQL 18 client tools (`psql`,
`pg_dump`, etc.) for compatibility and init scripts. It inherits
`PGDATA=/var/lib/postgresql/18/docker` and `VOLUME /var/lib/postgresql` from
the pinned base. The Dockerfile's `RUST_IMAGE` remains tag-pinned; no
multi-arch build/push workflow, container SBOM/provenance, or digest-recording
automation exists yet.

## 5. Evidence index

This index points at repository evidence; commands are reproducible starting
points, not a claim that every item was re-run for this package. Hosted-run
IDs below are as recorded in `docs/production/README.md` and
`docs/production/GOALS.md`; W70 did not execute CI.

| Area | Evidence / entry point | Recorded status and caveats |
| --- | --- | --- |
| Threat model, policy, hardening, ratchet | `SECURITY.md`, [`docs/security/threat-model.md`](threat-model.md), [`docs/security/hardening.md`](hardening.md), [`docs/security/ratchet.md`](ratchet.md), [`scripts/ci/security_ratchet.py`](../../scripts/ci/security_ratchet.py), [`scripts/ci/security-baseline.json`](../../scripts/ci/security-baseline.json) | Static baseline + 2026-12-22 status update; ratchet active in CI/nightly with baseline snapshot 4,440 files / 942 crates: 20,510 `unsafe`, 19,274 `unwrap_expect`, 1,485 `panic`, 0 `unimplemented_todo`. Static text counts, **not** a memory-safety proof. |
| Build / release artifacts | [`docs/release/release-artifact-validation.md`](../release/release-artifact-validation.md), [`docs/production/linux-build-live-results.md`](../production/linux-build-live-results.md), [`docs/production/full-feature-build-results.md`](../production/full-feature-build-results.md), [`scripts/release/build_release.sh`](../../scripts/release/build_release.sh), [`Dockerfile`](../../Dockerfile) | Local Linux aarch64 fast-profile/release/dist builds and tarball validation (W57/W60); glibc ceiling `GLIBC_2.34`; local release-profile Docker build/smoke; hosted tag-triggered release workflow unexecuted; x86_64 hosted build/live/SQL/isolation green via Linux regression run 51001522995 but release x86_64 smoke not separately hosted. |
| Live smoke / CI | [`scripts/ci/live-pgrust-drills.sh`](../../scripts/ci/live-pgrust-drills.sh), `.github/workflows/ci.yml`, `.github/workflows/live-smoke.yml`, `.github/workflows/nightly.yml`, `.github/workflows/macos.yml`, `.github/workflows/wasm.yml`, `.github/workflows/linux-regress.yml` | Recorded green hosted runs in `docs/production/README.md`/`GOALS.md`: CI 51001524686, Linux full regression 51001522995, live smoke 50993280544, Supply chain 50993268673, macOS static gates 50996223753, Wasm 50997429387, Nightly 51011190408. Release workflow has no run evidence. |
| SQL regression | [`docs/production/sql-regression-linux-full-results.md`](../production/sql-regression-linux-full-results.md), [`docs/production/regression-divergence-policy.md`](../production/regression-divergence-policy.md), [`docs/production/sql-regression-triage.md`](../production/sql-regression-triage.md), [`scripts/regress/run-sql-regression.sh`](../../scripts/regress/run-sql-regression.sh) | 112-test upstream subset on Linux arm64 `main_main/full`: **99 PASS / 13 FAIL** (no new Linux-only failures); same 13 divergences on hosted x86_64 run; subset is not the full 233-file `parallel_schedule`. Remaining failures are policy/architecture classes, not value-changing crashes. |
| Isolation / concurrency | [`docs/production/isolation-linux-results.md`](../production/isolation-linux-results.md), [`scripts/regress/run-isolation-overlay.sh`](../../scripts/regress/run-isolation-overlay.sh), `regress/isolation-overlay/` | Full 510-test schedule **510/510 PASS** on Linux arm64 `main_main/full` + `PGRUST_TEST_MODULES=1`, plus 16/16 explicit `pgrc-*` selection (2 variant-only specs honestly skipped); reproduced on hosted x86_64 run 51001522995. No sanitizer/TSan/loom campaign wired here. |
| Fault injection and recovery | [`docs/production/fault-injection-lab.md`](../production/fault-injection-lab.md), [`docs/production/fault-injection-pgrust-results.md`](../production/fault-injection-pgrust-results.md), [`docs/production/fault-injection-matrix.md`](../production/fault-injection-matrix.md), [`scripts/ops/fault_injection_drill.sh`](../../scripts/ops/fault_injection_drill.sh) | W28 pgrust `kill9`, `page_corruption`, `wal_truncate`, `wal_corruption` PASS (experimental macOS debug). W44 real privileged Linux `enospc` PASS and `eio` PASS for native PG18 and experimental pgrust; pgrust `checkpoint_interrupt` explicit SKIP (in-process checkpointer thread); `fsync`/true power loss explicit SKIP pending VM/hardware lab. |
| Backup / restore / PITR / upgrade | [`docs/production/pitr-pgrust-live-results.md`](../production/pitr-pgrust-live-results.md), [`docs/production/upgrade-live-results.md`](../production/upgrade-live-results.md), [`docs/runbooks/backup-restore-pitr.md`](../runbooks/backup-restore-pitr.md), [`docs/runbooks/upgrade.md`](../runbooks/upgrade.md), [`scripts/ops/backup_logical.sh`](../../scripts/ops/backup_logical.sh), [`scripts/ops/restore_drill.sh`](../../scripts/ops/restore_drill.sh), [`scripts/ops/pitr_drill.sh`](../../scripts/ops/pitr_drill.sh) | Native PG18 logical backup/restore and PITR reference drills pass in nightly native drills. W43 experimental pgrust-source PITR/basebackup cross-check PASS (restore target native PG18.7; still experimental, not production PITR). Native PG18 remains source of truth; pgrust promotion/PITR production claims remain NEEDS-VERIFICATION. |
| Replication | [`docs/production/replication-live-results.md`](../production/replication-live-results.md), [`docs/runbooks/replication-failover.md`](../runbooks/replication-failover.md), [`scripts/replication/logical_drill.sh`](../../scripts/replication/logical_drill.sh), [`scripts/replication/physical_failover_drill.sh`](../../scripts/replication/physical_failover_drill.sh) | W25 live: native PG18→pgrust logical subscription PASS, snapshot fallback PASS, native PG18 primary→pgrust physical streaming replica read-only/catch-up PASS with `--no-promote`; pgrust promotion gated. Drills used localhost trust auth, not TLS/SCRAM; pgrust as publisher/promoted primary unverified. |
| Supervisor / systemd / core dumps | [`docs/production/supervisor-live-results.md`](../production/supervisor-live-results.md), [`docs/production/systemd-live-results.md`](../production/systemd-live-results.md), [`docs/runbooks/operations.md`](../runbooks/operations.md), [`deploy/supervisor/pgrust-supervisor.sh`](../../deploy/supervisor/pgrust-supervisor.sh), [`deploy/systemd/pgrust.service`](../../deploy/systemd/pgrust.service), [`deploy/systemd/pgrust.env.example`](../../deploy/systemd/pgrust.env.example) | W43 supervisor graceful stop, `kill -9` restart/backoff/budget, crash JSON/JSONL, `systemd-analyze verify` PASS. W63 real systemd 255 container boot: unit start/reload/restart/stop, journald, hardening/limits, `systemd-analyze security` 4.1, SIGKILL restart/start-limit recovery, file core capture after fixing `WorkingDirectory=/var/lib/pgrust`; live PASS. `systemd-coredump`/`coredumpctl`, OOM-cgroup drill, real-host non-privileged systemd remain open. |
| Supply chain / dependency audit | [`docs/release/supply-chain-baseline.md`](../release/supply-chain-baseline.md), [`docs/release/supply-chain.md`](../release/supply-chain.md), [`docs/release/sbom-validation.md`](../release/sbom-validation.md), [`deny.toml`](../../deny.toml), [`scripts/release/supply_chain_audit.sh`](../../scripts/release/supply_chain_audit.sh), [`scripts/release/generate_sbom.sh`](../../scripts/release/generate_sbom.sh), `.github/workflows/supply-chain.yml`, `.github/workflows/release.yml` | W47 online baseline found 53 advisories, 4 yanked, 11 unsound warnings; W52 lockfile refresh fixed all 37 affected packages and full online audit is green (cargo-deny 0.22.3 advisories/bans/licenses/sources ok, 0 yanked; cargo-audit 0.23.0 0 vulnerabilities/warnings/yanked; no ignores added). W54 wired pinned fail-closed release + weekly/manual workflows; hosted Supply chain audit run 50993268673 recorded successful. W76 validated pinned cargo-cyclonedx 0.5.10 / syft 1.58.0 SBOM generation locally in Docker and added `generate_sbom.sh`; optional `vars.ENABLE_SBOM` workflow step fixed but still artifact-only/unexecuted. No cargo-vet store, attached/signed SBOM, signing/provenance, or action SHA pinning. |
| Cryptographic / formal proofs and generated tests | `proofs/README.md`, `proofs/USER_FACING_FUNCTIONS.tsv`, `proofs/SUITE.tsv`, `crash-simulator/`, `crates/bin/fuzzgen/`, `scripts/ci/verify-all.sh` | Proof ledger/SUITE lint and one Kani smoke (`islegal_len1`) wired nightly; proof coverage is partial and full `proofs/run-suite.sh` tiers are not wired (see `docs/production/verification-gaps.md`). `crash-simulator` and `fuzzgen` run offline tests/dry-run only; live crash/fuzz differential modes are not wired. |
| Recent security-relevant fixes | [`docs/production/leader-tls-investigation.md`](../production/leader-tls-investigation.md) (W38), [`docs/production/join-d1018-investigation.md`](../production/join-d1018-investigation.md) (W39), [`docs/production/json-sysviews-fixes.md`](../production/json-sysviews-fixes.md) (W40), [`docs/production/fault-injection-lab.md`](../production/fault-injection-lab.md) (W44), [`docs/production/systemd-live-results.md`](../production/systemd-live-results.md) (W63) | W32 `atanh(NaN)`/EXPLAIN output fix; W38 debug `leader_tls` false-positive guard fix (release build unaffected); W39 D1018 join-lowerer refusal fix for a served-road shape; W40 JSON recursive stack-depth guard error class fix; W44 real ENOSPC/EIO drills; W63 core-dump writable cwd fix. Each fix has regression/live evidence cited in its report. |

## 6. Known unresolved risks, gaps, and blockers

These are the honest pre-audit/open items at this commit. They are referenced
from [`SECURITY.md`](../../SECURITY.md), [`docs/security/threat-model.md`](threat-model.md),
and the linked reports; auditors should receive this list with the scope.

| Item | Status / impact | Owner / next action |
| --- | --- | --- |
| **No external security audit** | GA requirement (G4); this package is preparation only. No third-party review/fuzzing/sanitization campaign performed. | Maintainers: commission independent audit against a pinned immutable target; close findings before GA. |
| **Security intake/contact** | `SECURITY.md` now names the public repo and GitHub private reporting URL, but repository setting enablement is not verifiable from the tree; no dedicated security mailbox or monitored GA contact published yet. | Maintainers: confirm private vulnerability reporting enabled/monitored, publish monitored GA contact before GA, test intake. |
| **macOS signing/notarization** | Binaries ad-hoc signed only; README documents Gatekeeper caveat. Developer ID signing + notarization automation/secrets absent. | Release engineering/maintainers: implement and test on draft release; GA blocking. |
| **SBOM, provenance, signing** | No attached/signed source SBOM or container SBOM; no signed provenance/SLSA attestations. W76 validated local source-SBOM generation (`scripts/release/generate_sbom.sh`, cargo-cyclonedx 0.5.10 / syft 1.58.0; see [`docs/release/sbom-validation.md`](../release/sbom-validation.md)); the optional `vars.ENABLE_SBOM` step in `.github/workflows/release.yml` was fixed to use it but remains non-blocking, workflow-artifact-only, and unexecuted on Actions. No Sigstore/cosign signatures or Docker publish/digest automation. `cargo-vet` not adopted. | Release engineering: follow `docs/release/supply-chain.md` §5 and `docs/release/sbom-validation.md` §8; attach/sign/attest SBOM, generate container SBOM from immutable image digest, attest tarballs/images, pin Actions by SHA; GA blocking. |
| **Hosted release workflow** | `.github/workflows/release.yml` has never run from a tag; draft release/artifact upload/manifest path untested on GitHub Actions. Local Linux aarch64 validation only for release artifacts; x86_64 release smoke and Docker default `dist` build unrecorded. | Release engineering: run draft/tag flow, record run URL and digests; GA/beta release process gap. |
| **`fsync` / power-loss / checkpoint interruption** | `fsync` and true power-loss SKIP; pgrust `checkpoint_interrupt` SKIP (thread model); EIO drill is static `dm-error` whole-device outage, not timed flaky/torn writes; real ext4 ENOSPC not covered. pgrust ENOSPC/EIO are one experimental fast-profile Linux arm64 build. | Data-safety owner: execute dedicated Linux VM/block-fault lab (`docs/production/fault-injection-lab.md` §6); address pgrust observations (initdb ENOSPC panic, EIO supervision) where required. |
| **Sanitizers, Miri, live fuzzing** | No ASan/UBSan/TSan/Miri or live fuzz gate in this tree. Offline `crash-simulator`/`fuzzgen` tests exist; live differential/crash modes not wired. Parallel workstream W69 is adding concurrency/fuzzing/sanitizer/Miri gates but is **not merged/assumed complete** here. | CI/security owners: merge W69 gates only with live green evidence; add JIT/parser/storage/FFI targets; ratchet on findings. |
| **Owner rulings / compatibility carves** | 13 SQL regression divergences: tie-order rows await maintainer countersign; plan/EXPLAIN shape acceptance proposed pending ratification; `aggregates` parallel/Gather and `sysviews` `Caller tuples` need maintainer ruling/carve. Extension/compatibility ADR Option B is still Proposed. | Maintainers: ratify/reject in `docs/design/carve-ratifications.md` or divergence register; record owner/date/scope/re-open trigger. |
| **Replication/PITR/backup security** | pgrust-source PITR only experimental cross-check into native PG18; pgrust promotion gated; replication drills were localhost trust (no TLS/SCRAM/channel-binding test); no built-in backup encryption/signing/manifest HMAC; manifest checksum type `NONE` acceptance not verified. | Replication/backup owners: add TLS/SCRAM channel-binding and auth tests, verify manifest policy, run defensive drills; document external encryption as required boundary. |
| **Availability/resource/memory hardening** | Single-process model multiplies crash impact; no auth lockout/rate-limiting GUC; TLS off by default and `initdb` trust default unless flags/templates used; per-connection memory ~1.128–1.238 MB/conn only with opt-in tuning, ≤1 MB target not met, 24–72 h soak open; full workspace test suite not wired. | Maintainers/ops: keep hardening templates; continue memory/soak and broader test shards; document residual risk. |
| **Supply-chain/reproducibility residuals** | `RUST_IMAGE` tag-pinned (release Linux jobs digest-pinned), Docker apt/RE2 package set unpinned, Actions pinned by major tags not SHAs, no Dependabot/Renovate, no reproducible path remap (`/src` vs `/repo` binary hash difference), no full bit-for-bit reproducibility claim. | Release engineering: pin digests/SHAs, add Dependabot, path remap + two-build comparison; see `docs/release/supply-chain.md` §2/§7. |
| **Feature/security gaps by design or open** | No TDE/encryption at rest, no native `pg_dump`/`pg_basebackup`/`pg_upgrade` tools, no C extension ABI (in-tree extensions only), UTF8-only, no built-in metrics endpoint (optional off-by-default mTLS `pgrust.instance_aux`), logs lack tamper evidence, no dedicated auth-failure metric. `oauth-test-validator` remains a compile-time footgun with no verified release guard. | Maintainers/operators: document and mitigate externally; add release guard and auth-failure observability where needed; do not claim absent controls. |
| **AGPL/licensing distribution review** | Tarballs include license/notice files; Docker image legal/notice review and third-party inventory remain open per `docs/release/supply-chain.md` §10. Not a memory-safety issue, but a GA compliance blocker. | Maintainers/legal: review AGPL/notice obligations for tarballs and Docker image. |

## 7. Audit focus areas and questions for the engagement

Suggested review questions (grouped by threat-model domain; links in §2):

1. **Thread model, crash containment, concurrency, and memory safety.**
   Is shared state across backend/aux threads correctly synchronized and
   lifetime-managed? Are `thread_local!`/leader-state invariants, signal
   delivery, panic-to-exit mapping, and crash-supervisor restart/backoff sound
   against whole-generation DoS and state corruption? Can one malicious
   session influence another session's memory or data? How are stack-depth
   guards, `max_stack_depth`, and deep-recursion paths (SQL/PLpgSQL/JSON/
   parser/planner) enforced under default settings?
2. **`unsafe`, FFI, allocator, and vendored C.**
   Review high-risk `unsafe` blocks/builders, FFI boundaries (OpenSSL,
   GSSAPI, PAM, libxml2, ICU, RE2), pointer/lifetime/ownership contracts,
   unwind safety, and error-path hygiene. Review the vendored mimalloc patch
   set (including CVE-2026-74674) and `allocator-api2`, the pagepool/Gravity
   memory manager, and `openssl-src` vendoring. Are there soundness gaps with
   pre-auth or SQL reachability?
3. **JIT (TPDE) and executable memory.**
   Review TPDE compiler/assembler/ELF emitter/relocations/unwind metadata for
   crafted SQL/expression inputs, W^X mapping transitions, code-cache
   lifetime, tier-0 fallback safety, and platform hardening implications
   (`MAP_JIT`/hardened runtime on macOS, `mprotect`/seccomp on Linux).
4. **Pre-auth network, protocol, authentication, and TLS.**
   Review startup/auth/extended-query/COPY framing parsers for memory-safety
   and panic paths, HBA parsing/enforcement (`hostssl`, cert/peer constraints),
   SCRAM and channel binding, TLS version/certificate/key handling, OAuth
   `jwt_validator` defaults and test-validator exclusion, GSSAPI/PAM/LDAP/
   RADIUS, connection/resource exhaustion, and credential leakage in logs.
5. **SQL authorization, extensions, and host boundary.**
   Review privilege/RLS enforcement, `SECURITY DEFINER`/`search_path`,
   `COPY PROGRAM` and server file functions, extension default grants and
   dangerous capabilities (`file_fdw`, `dblink`, `postgres_fdw`, `pg_cron`,
   `pgcrypto`, `lo_import`), PL/pgSQL dynamic SQL, and whether the in-tree-only
   extension policy is correctly enforced (no dlopen/C ABI path).
6. **Storage, WAL, checksums, recovery, and formats.**
   Review page/WAL parsing and recovery under corrupt/truncated/torn inputs,
   checksum enforcement and `ignore_checksum_failure`, pipelined `fsync`
   worker locking/acknowledgment semantics, crash recovery/restart loops,
   columnar CRC/delete-vector/compaction paths, Parquet codec/unsupported-
   feature handling, and backup manifest parsing/checksum policy.
7. **Replication, backup/PITR, and administration tools.**
   Review WAL sender/receiver and subscription auth/TLS/channel-binding,
   basebackup/protocol handling, restore/PITR/upgrade paths, archive-command
   exposure, and in-tree CLI tools (`initdb`, `psql`, `waldesc`, `pagemask`,
   `fuzzgen`) for file/path/protocol issues.
8. **Supply chain, container, deployment defaults, and documentation.**
   Review `Cargo.lock`/`deny.toml` scope, `third_party/` patch provenance,
   Dockerfile/base image/client-tool boundary, systemd/supervisor hardening
   and core-dump handling, security templates, and whether
   `SECURITY.md`/threat-model/hardening claims match the target artifact.

## 8. Audit deliverables and exit criteria

**Expected engagement deliverables (from the auditor):**

- Scoping/plan confirming target commit/tag, artifacts, included/excluded
  components, methodology, and test environment.
- Threat-model review comments and source-review findings with severity/CVSS,
  CWE/class, affected paths/functions, concrete reproducer or proof-of-concept,
  preconditions, impact (pre-auth vs authenticated, session vs whole-server),
  and remediation guidance.
- Dynamic evidence where applicable (fuzzing/sanitizer/Miri results, crash or
  protocol test cases), plus a reproducible-build/artifact comparison if in
  scope.
- Draft findings report for factual accuracy, final report, and post-fix
  retest/closure report; optional public summary coordinated with maintainers
  and reporters under `SECURITY.md`.

**Exit criteria for closing the external-audit GA gate:**

1. Audit performed against a recorded immutable commit/tag and release
   artifact set, with report delivered and reviewed by maintainers.
2. Every finding has an owner, severity triage, disposition, and target date;
   **no unresolved Critical/High finding** remains unmitigated (or an explicit,
   maintainer-approved accepted-risk record with rationale, compensating
   controls, and expiry exists).
3. Critical/High fixes (and agreed Medium/Low fixes) have regression tests,
   updated threat-model/hardening/ratchet entries, live validation where
   applicable, and auditor retest confirmation.
4. Documentation claims match verified behavior (no overclaiming of memory
   safety, reproducibility, encryption, or isolated execution), and the GA
   contact/intake channel is published and monitored.
5. Release-blocking GA controls around the audit are closed or explicitly
   recorded as release waivers: artifact signing/notarization, validated
   SBOM + provenance, hosted release workflow evidence, and
   license/compliance review.
6. Closure recorded in `RELEASE_CHECKLIST.md` and
   `docs/production/GOALS.md` G4, with report/retest links and residual-risk
   summary.

An external audit does not make `v0.4-beta` production-supported by itself; it
closes one required GA gate while the other tracked gaps remain disclosed.

## 9. Maintainer pre-audit checklist

- [ ] Choose and pin the audit target: annotated tag or full commit SHA; record
      it with `Cargo.lock` SHA-256, `rust-toolchain.toml` version, feature set
      (`main_main/full`), profile (`dist`), and artifact digests. Freeze or
      track any commits made after kickoff.
- [ ] Confirm GitHub private vulnerability reporting is enabled and monitored
      on `https://github.com/chy3xyz/pgrust`; test intake with a non-sensitive
      message. Publish a monitored GA security contact before GA and update
      `SECURITY.md` (no dedicated mailbox published yet).
- [ ] Assemble the artifact package for the pinned target: source archive,
      `Cargo.lock`, `third_party/` patches, release tarballs + `.sha256`/
      `SHA256SUMS`/`BUILD_INFO.json` for the in-scope Linux aarch64/x86_64
      (and macOS if in scope) artifacts, Docker image digest or reproducible
      build recipe, and SBOM once generated.
- [ ] Run pre-engagement self-checks and record results in the engagement
      record: `python3 scripts/ci/check_doc_paths.py`,
      `python3 scripts/ci/security_ratchet.py --check`,
      `scripts/release/supply_chain_audit.sh --full`, CI/nightly/supply-chain
      run URLs, and the relevant live smoke/SQL/isolation/systemd/fault-lab
      reports referenced in §5.
- [ ] Resolve or explicitly disclose pre-audit blockers in §6: confirm
      private reporting, decide whether SBOM/signing/provenance must be ready
      before or after the audit, and schedule W69 sanitizer/Miri/fuzz gates
      and the fsync/power-loss lab rather than assuming they are done.
- [ ] Deliver to auditors: this package, `SECURITY.md`, threat model + status
      update, hardening guide, ratchet baseline, release/supply-chain docs,
      evidence index §5, known-gaps §6, and a briefing on the single-process
      thread model and explicit carves/out-of-scope items.
- [ ] Agree engagement terms: scope/questions §7, point of contact, private
      communication channel, confidentiality/NDA if needed, test-environment
      access, disclosure timeline (default 90 days per `SECURITY.md`), and
      finding-tracker format.
- [ ] During engagement: triage findings promptly, assign owners, fix with
      tests and regression/ratchet updates, and have the auditor retest.
- [ ] At closure: update threat model/hardening/CHANGELOG/advisories,
      `RELEASE_CHECKLIST.md`, and G4 status; publish the agreed report/summary;
      verify no GA gate was marked closed without evidence; retire stale
      placeholder text.

## 10. SBOM tooling feasibility status (W70; validated in W76)

- **Validated status (W76, 2026-12-22):** local Docker validation generated
  and validated real SBOMs without host installs. Pinned `cargo-cyclonedx
  0.5.10` produced a CycloneDX 1.5 source SBOM for `main_main/full` with
  1,046 components (`--target all`; 994 for host target), all present in
  `Cargo.lock` (1,158 packages), 148 licensed components (all 130 crates.io
  components licensed). Pinned `syft 1.58.0` produced a 17,215-component
  CycloneDX 1.7 / SPDX 2.3 repo inventory covering all 1,158 root
  `Cargo.lock` packages, but 0 components from the stripped release tarball
  or extracted tree, and only 2 licensed components. Two fixed-path
  cargo-cyclonedx runs with `SOURCE_DATE_EPOCH` were byte-identical; output
  embeds the workspace path, and syft output has scan timestamp/UUID
  differences. The old optional workflow command had a `.cdx.json.json`
  filename/output-location bug; it now calls
  [`scripts/release/generate_sbom.sh`](../../scripts/release/generate_sbom.sh)
  (`--local --mode cargo-cyclonedx`), which validates JSON/metadata/components
  against `Cargo.lock`. Full details/counts/commands are in
  [`docs/release/sbom-validation.md`](../release/sbom-validation.md).
- **Remaining:** no SBOM artifact is attached to a release, listed in
  `MANIFEST.txt`, or signed/attested; no container SBOM (needs published
  immutable image digest); optional `vars.ENABLE_SBOM` step remains
  non-blocking, workflow-artifact-only, and unexecuted on GitHub Actions;
  AGPL/legal license inventory review and full CycloneDX schema validation
  remain TODO.
- **Current command shape** (validated helper; Docker default, cache outside
  the repo, repo mounted read-only):

  ```bash
  scripts/release/generate_sbom.sh --mode cargo-cyclonedx \
    --version 0.4-beta --output target/sbom/pgrust-0.4-beta-source.cdx.json
  scripts/release/generate_sbom.sh --mode syft \
    --version 0.4-beta --output target/sbom/pgrust-0.4-beta-inventory.cdx.json
  ```

  For the container SBOM, pin `syft 1.58.0` and scan the immutable image
  digest (`syft malisper/pgrust@sha256:<digest> -o cyclonedx-json=...`). Do
  not attach a placeholder SBOM; attachment, signing/attestation, provenance,
  and container SBOM remain GA-blocking until implemented and validated.
