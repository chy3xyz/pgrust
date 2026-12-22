# Security Hardening Guide (v0.4-beta)

This is the operator checklist for deploying pgrust (a Rust rewrite of
PostgreSQL 18.6, currently `v0.4-beta`) with a conservative security posture.
It accompanies:

- [`SECURITY.md`](../../SECURITY.md) — disclosure policy and response expectations.
- [`docs/security/threat-model.md`](threat-model.md) — assets, trust boundaries,
  and threats specific to pgrust's architecture (see its 2026-12-22 status
  update for remediated and still-open items).
- [`docs/security/audit-readiness.md`](audit-readiness.md) — external
  security-audit scope/inputs, evidence index, known gaps, and maintainer
  checklist.
- [`docs/security/ratchet.md`](ratchet.md) — active static `unsafe`/panic lint
  ratchet and baseline snapshot.
- [`deploy/security/postgresql.hardening.conf`](../../deploy/security/postgresql.hardening.conf)
  — conservative `postgresql.conf` template.
- [`deploy/security/pg_hba.conf.template`](../../deploy/security/pg_hba.conf.template)
  — hardened host-based authentication template.
- [`deny.toml`](../../deny.toml) — cargo-deny configuration.
- [`docs/runbooks/operations.md`](../runbooks/operations.md) — systemd/supervisor
  deployment, crash handling, and OS-level isolation.
- [`docs/runbooks/backup-restore-pitr.md`](../runbooks/backup-restore-pitr.md)
  — backup, restore, and PITR drills.

> **Version reality check.** The project does not recommend production use yet
> (`README.md`, "Status"). There is no supported/LTS version, no external
> security audit, no signed/notarized release automation, no validated SBOM/
> provenance artifact, and no native `pg_dump`/`pg_basebackup`/`pg_upgrade`
> tooling in the release tarball. Treat everything below as a hardening
> baseline for evaluation and the read-only analytical replica wedge, not as a
> certification. Related production-readiness scaffolding (W1–W12) is indexed
> in [`docs/production/README.md`](../production/README.md); the external-audit
> package and residual gaps are in
> [`docs/security/audit-readiness.md`](audit-readiness.md), and live validation
> of the remaining paths is still outstanding.

## 1. Deployment checklist

### Network exposure and TLS

- [ ] Keep `listen_addresses = 'localhost'` unless the database must be reached
  from another host; if it must, bind only to a private interface/VPN address
  and firewall the port to known application hosts.
- [ ] Never expose the database port directly to the public internet.
- [ ] Enable TLS: `ssl = on`, `ssl_cert_file`, `ssl_key_file`, `ssl_ca_file` (for
  client cert verification). Set `ssl_min_protocol_version = 'TLSv1.2'`.
- [ ] Make the private key readable only by the database OS user
  (`chmod 600`, owned by `postgres`); do not commit keys/certificates.
- [ ] Prefer `hostssl` rules so TCP clients must use TLS; verify with
  `PGSSLMODE=verify-full` (or `require` only when `verify-full` is not possible,
  and document why).
- [ ] Add certificate/key rotation to the runbook. Verify whether certificate
  reload works through `SIGHUP`/`pg_reload_conf()` in your build (see
  §3); if not, schedule a graceful restart with `KillSignal=SIGINT`/supervisor
  stop and verify connected clients reconnect.
- [ ] For replication, add explicit `hostssl replication ...` rules and restrict
  source addresses; never reuse a superuser role for replication.
- [ ] Review `authentication_timeout` and connection limits to reduce brute-force
  and resource-exhaustion exposure.

### Authentication and least privilege

- [ ] Start from `deploy/security/pg_hba.conf.template`; do not introduce
  `trust` on any TCP rule. Use `peer` for local Unix-socket administration and
  `scram-sha-256` for TCP.
- [ ] Set `password_encryption = 'scram-sha-256'`. Do not use `password`
  (cleartext) or `md5` for TCP.
- [ ] Disable superuser network login; perform administration over the local
  socket or a restricted administrative network/TLS tunnel.
- [ ] Create one role per application with only the needed `CONNECT`, schema,
  table, and sequence privileges; use `ALTER DEFAULT PRIVILEGES` where useful.
  Do not run applications as `postgres` or a superuser.
- [ ] Set per-role connection limits (`ALTER ROLE ... CONNECTION LIMIT`) and
  configure `max_connections`, `max_active_queries`, and
  `connection_queue_size` (verify exact GUC names in this build) so a single
  application cannot exhaust server capacity.
- [ ] Rotate role passwords on a schedule and after any suspected exposure.
- [ ] Do **not** enable the `oauth-test-validator` build feature in any
  reachable build; it exists only for tests and accepts arbitrary bearer
  tokens. If using OAuth, configure a production validator library.
- [ ] If using GSSAPI/ICU/OpenSSL, confirm the exact feature set and shared
  libraries of the deployed binary, and track updates.
- [ ] Review authentication failures in logs and alert on bursts (see
  `docs/runbooks/observability.md` and `deploy/monitoring/` for log patterns
  and alerting; otherwise monitor the server log for `authentication`/`FATAL`
  lines).

### OS-level isolation

- [ ] Run as a dedicated unprivileged `postgres` user/group; never as `root`.
- [ ] Data directory mode `0700`, owned by `postgres`; configuration files
  readable only by the server account (and root for administration).
- [ ] Use the hardened systemd unit/supervisor from `deploy/systemd/` and
  `deploy/supervisor/` (see `docs/runbooks/operations.md`):
  `NoNewPrivileges=true`, filesystem hardening (allow only data/WAL/log/socket
  paths), `ProtectSystem=strict`, `PrivateTmp=true` if compatible, and no
  shell/tooling installed in the service's environment.
- [ ] Do not place the data directory on NFS or weakly consistent shared
  storage. Use local filesystems with reliable `fsync`.
- [ ] Apply the required stack/runtime settings (`RUST_MIN_STACK=33554432`,
  `LimitSTACK=65520K`, `io_method=sync`, `max_stack_depth=60000`) via the unit
  or supervisor; document any deviations.
- [ ] Restrict OS access to logs and crash artifacts; they may contain query
  text or sensitive data.
- [ ] Keep the host OS, OpenSSL, GSSAPI/ICU libraries, and the pgrust binary
  patched; pin the build by commit and checksum.

### Logging, audit, and monitoring

- [ ] Enable connection/disconnection logging (`log_connections = 'all'`,
  `log_disconnections = on`), DDL logging (`log_statement = 'ddl'`), and slow
  query logging (`log_min_duration_statement = 1000` as a starting point).
- [ ] Do not log full statement text for sessions handling secrets unless
  required; if you do, restrict log access and retention.
- [ ] Ship logs to a central, access-controlled destination with rotation and
  retention; alert on crash restarts, authentication failures, disk pressure,
  checksum errors, panic/abort, and OOM/query cancellation bursts.
- [ ] Retain crash artifacts emitted by the supervisor (`crashes.jsonl`, logs,
  core dumps if enabled) and restrict their permissions.
- [ ] Monitor TLS certificate expiry and backup/restore drill status.
- [ ] Capture evidence (logs, `EXPLAIN`, `pg_stat_*`, crash artifacts) before
  destructive troubleshooting.

### Storage, WAL, and recovery

- [ ] Keep `fsync = on`, `full_page_writes = on`, and `restart_after_crash = on`;
  do not disable them for benchmarks on data you care about.
- [ ] Leave data-page checksums enabled (default on `initdb`); plan periodic
  verification/scrub once native tooling exists (not shipped yet; see
  `docs/runbooks/backup-restore-pitr.md`).
- [ ] Keep WAL archiving/PITR configuration documented; if enabling
  `archive_mode`, configure `archive_command`/restore procedure and test it.
- [ ] Back up with the documented logical/basebackup drills (official
  PostgreSQL 18 client tools are required today); store encrypted, off-host,
  with retention and restore verification.
- [ ] Encrypt backups at rest and in transit (age/GPG/KMS or encrypted object
  storage). Never store unencrypted dumps on shared hosts.
- [ ] Restrict access to the data directory and backups to the database/admin
  accounts; test restore into a disposable instance regularly.

### Build, dependencies, and supply chain

- [ ] Build from a pinned commit with the pinned toolchain (`rust-toolchain.toml`)
  and committed `Cargo.lock`; use `--locked`.
- [ ] Review the intentional `[patch.crates-io]` overrides in `third_party/`
  (vendored patched mimalloc, allocator-api2) and re-audit them on every bump.
- [ ] Run dependency audit/checks in CI before release:

  ```bash
  # RustSec advisories (requires network/cache)
  cargo audit
  # Advisories, bans, licenses, sources using deny.toml
  cargo deny check advisories bans licenses sources
  # Optional supply-chain provenance workflow if adopted (not configured yet)
  cargo vet --locked
  ```

  Notes: these commands need network/cache access for the RustSec advisory
  database and crates.io metadata. W47 executed the online baseline on
  2026-12-22 with cargo-deny `0.22.3` and cargo-audit `0.23.0` in the
  `rust:1.96-bookworm` container:
  [`docs/release/supply-chain-baseline.md`](../release/supply-chain-baseline.md).
  The 38 unpublished workspace manifests that previously lacked
  `publish`/license metadata were fixed by adding `publish.workspace = true`
  (licenses/bans/sources checks are green; no guessed license
  clarifications). The baseline initially had 53 vulnerable entries (`serde_json
  1.0.151` and `zstd`/`zstd-safe`/`zstd-sys` in shipped `main_main/full`;
  `wasmtime 48.0.2` in the optional oracle graph), 4 yanked crates, and 11
  `cargo-audit` `unsound` warnings. W52 resolved them by refreshing
  `Cargo.lock` (2026-12-22) to `serde_json 1.0.157`, `zstd 0.13.6` /
  `zstd-safe 7.4.2` / `zstd-sys 2.2.0`, `wasmtime 48.0.12`, `rustix 1.1.6`,
  `serde` family `1.0.230`, and `pin-project-lite 0.2.19`, with no advisory
  ignores added; the full online audit is green (0 vulnerabilities, 0
  warnings, 0 yanked). Do not add ignores to silence future advisories. W54
  wired pinned fail-closed online audit gates into the release and
  weekly/manual workflows; a hosted `Supply chain audit` run is recorded green
  in [`docs/production/README.md`](../production/README.md), while the tagged
  release workflow itself remains unexecuted. SBOM attachment, provenance,
  signing, and notarization remain TODO/GA blockers. Re-run with
  `scripts/release/supply_chain_audit.sh` (Docker default) or
  `scripts/release/supply_chain_audit.sh --local` with local tools. See
  `deny.toml` header and the baseline report for exact IDs, remediation
  commands, and the SBOM/signing/provenance plan.
- [ ] Do not use `cargo install`/unreviewed binaries in production images; build
  from a reviewed Dockerfile/tarball and record image digests and checksums.
- [ ] Generate an SBOM per release (e.g. `cargo cyclonedx` or `syft`) and retain
  it with the release artifacts; this is not yet automated or validated (the
  `vars.ENABLE_SBOM` release-workflow step is experimental, non-blocking, and
  workflow-artifact-only). See `docs/security/audit-readiness.md` §10 for the
  current feasibility status and next command shape.
- [ ] Sign releases and verify checksums before deployment; macOS binaries need
  Developer ID signing + notarization (currently ad-hoc only).
- [ ] Track pgrust security advisories via `SECURITY.md`; report privately via
  GitHub private vulnerability reporting on `https://github.com/chy3xyz/pgrust`
  (no dedicated security mailbox is published yet). There is no LTS backport
  commitment yet.

### Known pgrust-specific risks

- [ ] **Single-process thread model:** a fatal signal, stack overflow, or
  memory-safety violation in a backend can terminate the entire server. Use
  the external supervisor/systemd unit with automatic restart and crash
  artifact capture; treat `kill -9`/panic/SIGSEGV drills as mandatory before
  production use. Do not rely on the in-process postmaster alone for
  availability.
- [ ] **Large `unsafe`/FFI surface:** treat memory-safety bugs as high-severity;
  report crashes with sanitizer/core data privately. Limit untrusted input
  exposure until fuzzing/sanitizer gates are in place. The static
  `unsafe`/panic ratchet (`docs/security/ratchet.md`) is active, but live
  sanitizer/Miri/fuzzing gates are still pending/in progress and not assumed
  complete in this tree.
- [ ] **No C extension ABI:** only built-in/in-tree extensions are supported;
  do not attempt to load `.so` PostgreSQL extensions. Evaluate extension needs
  before migrating (see `docs/architecture/extension-and-compatibility-adr.md`
  and `docs/compatibility-matrix.md`).
- [ ] **Limited encodings/platforms:** only UTF-8 server encoding is accepted in
  v0.4; SQL_ASCII and other non-UTF8 server encodings are refused at create/
  connect time (`docs/design/carve-ratifications.md` §11 Addendum, 2026-09-16).
  Linux/macOS only. Validate client encoding expectations.
- [ ] **Backup/upgrade tooling:** no native `pg_dump`/`pg_restore`/
  `pg_basebackup`/`pg_verifybackup`/`pg_upgrade`/`pg_ctl` in the release
  tarball; use tested official PostgreSQL 18 clients and the backup/upgrade
  runbooks. Columnar tables may require dump/restore across format changes
  (e.g. v0.3→v0.4).
- [ ] **Memory budget behavior:** when the server approaches its memory budget,
  it may cancel the query holding the most memory. Monitor cancellations and
  size workloads/limits deliberately; document retry semantics for clients.

## 2. Minimum pre-exposure review

Before exposing any pgrust instance to untrusted clients or real data:

1. Confirm listener addresses/firewall and TLS with `verify-full`.
2. Confirm `pg_hba.conf` has no `trust` network rules and roles are least
   privilege.
3. Confirm systemd/supervisor hardening and crash restart behavior.
4. Confirm an encrypted off-host backup was restored into a disposable
   instance successfully.
5. Confirm monitoring/alerts cover down/crash/disk/auth failures.
6. Confirm no test/validator-only features are compiled in for reachable
   builds.
7. Record the exact binary version/commit and dependency audit output.

## 3. Things to verify in your build

Because the project is moving quickly, verify these against the exact commit
you deploy rather than assuming:

- Exact GUC names/defaults used in `deploy/security/postgresql.hardening.conf`
  (`idle_passivate_timeout`, `max_active_queries`, `connection_queue_size`,
  `io_method`, `max_stack_depth`, etc.) load without errors.
- Whether TLS certificate/key reload via `SIGHUP` works in this build.
- Whether `pg_stat_ssl`, `pg_stat_activity`, and related monitoring views expose
  the fields your dashboard expects.
- Whether your build includes GSSAPI/ICU/OAuth features and which dynamic
  libraries it loads.
- Current audit tool output (`cargo audit`, `cargo deny check`) against the
  latest advisory database.

## 4. Licensing note

pgrust is distributed under AGPL-3.0 (see `LICENSE`/`NOTICE`). AGPL compliance
for hosted or embedded use is a legal question, not a security issue. Review
obligations with counsel before offering it as a service or distributing
modified builds; no commercial license/support terms are documented in this
repository yet.
