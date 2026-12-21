# Ecosystem Gap Analysis vs Production PostgreSQL Expectations

- Status: planning snapshot for `v0.4-beta`, 2026-12-22 (W10); reconciled
  with W1–W12 repository artifacts (W14, 2026-12-22). Harness/docs presence is
  not live verification; runtime paths without a built binary/recorded run
  remain **NEEDS-VERIFICATION / to-verify**.
- Companion docs: `docs/production/README.md`,
  `docs/architecture/extension-and-compatibility-adr.md`,
  `docs/compatibility-matrix.md`, `docs/production/GOALS.md`,
  `docs/production/verification-gaps.md`, `docs/design/carve-ratifications.md`,
  `docs/runbooks/operations.md`, `docs/runbooks/backup-restore-pitr.md`,
  `docs/runbooks/upgrade.md`, `docs/runbooks/observability.md`,
  `docs/runbooks/replication-failover.md`, `docs/security/hardening.md`,
  `docs/security/threat-model.md`, `docs/release/process.md`,
  `docs/release/supply-chain.md`, `README.md`.
- Wedge definitions from `docs/production/GOALS.md`: **Wedge 1** = read-only
  analytical replica / columnar query engine fed from native PostgreSQL 18
  source of truth (now → 3–6 months); **Wedge 2** = single-node primary for
  bounded, non-critical workloads (6–12 months); **Wedge 3** = general-purpose
  primary/HA (12+ months, out of scope for immediate sequencing).

Impact scale below is an assessment (**assumption/planning judgment**, not a
measured fact): **Low** = wedge can proceed without closing it; **Medium** =
blocks some target workloads or needs a documented workaround/drill; **High** =
hard blocker for the wedge's stated production use until closed.

## Summary

pgrust's core engine and in-tree extension porting effort give it a credible
analytical-replica starting point, but "production PostgreSQL" expectations
extend well beyond SQL execution: a third-party C extension ecosystem, embedded
procedural languages, native backup/upgrade tooling, packaging/release
engineering, security response, and support/LTS/commercial licensing. Under
the GOALS priority order (Data safety > Compatibility > Performance > Feature
breadth), the analytical replica wedge can tolerate most ecosystem gaps via
native PostgreSQL 18 as source of truth and documented migration paths; the
primary-DB wedge cannot claim production readiness until backup/restore/PITR,
upgrade policy, security/compliance, and support expectations are closed.

| Gap area | Wedge 1 impact (analytical replica) | Wedge 2 impact (bounded primary) | Recommended sequence |
|---|---|---|---|
| C extension ecosystem / no plugin ABI | Medium (High if schema depends on PostGIS/TimescaleDB/Citus/pg_partman) | High | Publish in-tree boundary now; prioritize in-tree coverage by wedge; defer plugin ABI |
| Missing PL/Python, PL/Perl, PL/Tcl | Low–Medium | Medium–High | Publish rewrite/migration guidance now; port only on concrete demand |
| Backup / restore / upgrade tooling gaps | Medium–High (source rebuild mitigates data-loss risk; restore/PITR drills still needed) | High (critical) | W3 backup/restore/PITR scripts/runbook (present; execute and record drills); W7 upgrade policy/tooling; native tools later |
| Client / tooling compatibility gaps | Low–Medium | Medium | Wire/client compatibility matrix + drill against official PG18 tools; package clients |
| Packaging / service-manager gaps | Low–Medium | Medium–High | Keep tarball/Docker/systemd/supervisor path current; W12 release scaffold present; distro/GA release engineering still open |
| Support / LTS / security / AGPL/commercial licensing gaps | Medium (AGPL compliance review needed) | High | W4 security baseline present; W12 release docs/scaffold; publish support/LTS policy, close release/audit TODOs before primary wedge |

## 1. C extension ecosystem

**Expectation.** Production PostgreSQL users expect `CREATE EXTENSION` to
install community and vendor extensions (PostGIS, TimescaleDB, Citus,
pg_partman, custom `.so` modules) and to preserve the related types, operators,
index access methods, hooks, and upgrade paths.

**pgrust state (documented facts).**

- There is no C extension ABI or dlopen path; `probin` is an in-tree registry
  key (`docs/design/carve-ratifications.md` §2;
  `crates/backend/utils/fmgr/dfmgr/src/lib.rs`). This is a ratified
  architecture boundary tied to the single-process threaded model (§4), not an
  unfinished port.
- `README.md` says extensions do not work out of the box / no stable extension
  ABI yet, while listing bundled in-tree extensions: pgvector, pg_cron,
  pg_stat_statements, pg_trgm, hstore, pgcrypto, postgres_fdw, and most
  contrib. Repository evidence: 50 `.control` files under
  `crates/contrib/*/extension/` and `crates/pl/plpgsql/extension/`; 46 features
  in the `seams_init` `contrib` list plus separate `pgcrypto` feature;
  `main_main/full` is the shipped feature set
  (`crates/_support/seams_init/Cargo.toml`,
  `crates/backend/main/main_main/Cargo.toml`).
- The named third-party ecosystems (PostGIS, TimescaleDB, Citus, pg_partman)
  have no in-tree crates/control files under `crates/contrib`/`crates/pl` in
  this checkout; only the vendored PostgreSQL reference tree contains C
  sources (`crates/postgres-18.6-reference/`).
- Fences return clean PostgreSQL-taxonomy errors (`0A000`/`58P01`); see
  `docs/design/carve-ratifications.md` §2 and `docs/compatibility-matrix.md`
  §8–§9.

**Impact.**

- **Wedge 1 (analytical replica):** Medium generally, High for workloads whose
  schema/utilization depends on PostGIS types, TimescaleDB hypertables, Citus
  distribution, or pg_partman maintenance. Because Wedge 1 keeps native
  PostgreSQL 18 as source of truth, many teams can project/flatten schemas or
  ETL into pgrust + `pgrcolumnar`; `COPY FROM parquet` ingest (read-only) and
  in-tree FDWs help. Custom C extensions used for data ingest or replication
  hooks still block direct reuse.
- **Wedge 2 (bounded primary):** High. A primary database that cannot load
  existing extensions forces application/schema rewrite or rejection of
  adopters with extension dependencies; bundled extension coverage also needs
  per-extension maturity/verification claims.
- **Wedge 3:** High / blocker for general-purpose PostgreSQL replacement.

**Recommended sequence.**

1. **Now (W10 docs, coordinator ratify):** publish Option B in-tree-only
   contract and migration guidance; avoid marketing that implies PostgreSQL C
   extension compatibility or "stable extension ABI coming soon".
2. **Wedge 1 (0–6 months):** build a versioned bundled-extension catalog with
   per-extension support level and test evidence; prioritize in-tree coverage
   needed by analytical wedge (data movement/ingest, FDW/dblink patterns,
   observability, common compatibility types/functions) and verify release
   artifact staging (`pg_available_extensions` check). Add clean errors and
   docs for unsupported extensions.
3. **Wedge 2 (6–12 months):** close extension gaps only on concrete demand;
   add extension upgrade/backup drills and compatibility tests; do not charter
   a native plugin ABI unless §2's re-open trigger is formally opened with a
   security/support/AGPL plan (ADR Phase 3).

## 2. Missing procedural languages (PL/Python, PL/Perl, PL/Tcl)

**Expectation.** PostgreSQL supports PL/pgSQL plus PL/Python, PL/Perl, PL/Tcl,
and user-installed PL handlers; applications use them for triggers, data
cleaning, and domain logic.

**pgrust state (documented facts).**

- SQL, PL/pgSQL, and registered in-tree SQL functions are supported;
  `CREATE FUNCTION ... LANGUAGE <pl>` beyond `sql`/`internal`/`c`/`plpgsql`
  returns `0A000: language "<pl>" is not supported yet`
  (`docs/design/carve-ratifications.md` §2;
  `crates/backend/commands/functioncmds/src/lib.rs`).
- `README.md` states PL/Python, PL/Perl, and PL/Tcl are not supported yet; no
  pgrust PL crates exist under `crates/pl` beyond `plpgsql`. Coming via dlopen
  is carved; further PLs are an open in-tree Rust port program
  (`docs/design/carve-ratifications.md` §2).

**Impact.**

- **Wedge 1:** Low–Medium. Read-only analytical queries generally do not need
  embedded Python/Perl/Tcl; transform logic can run on the PostgreSQL 18 source
  before replication/ETL. It becomes Medium if replicated schemas define
  PL/Python functions/triggers that pgrust must parse/execute for read
  workloads, or if data loading relies on procedural-language functions.
- **Wedge 2:** Medium–High. Applications with existing PL/Python/Perl/Tcl
  functions or triggers require rewrite to PL/pgSQL/SQL or the application
  layer before pgrust can become primary.

**Recommended sequence.**

1. **Now:** publish migration guidance (rewrite to PL/pgSQL/SQL, move logic to
   app/service, keep old database for unsupported PL workloads).
2. **Wedge 1/2:** collect concrete demand; port a PL in-tree only if it blocks
   target users, with provenance/license review and PL conformance tests.
3. **Never via dlopen:** keep the in-tree registry and `0A000` fence.

## 3. Backup, restore, and upgrade tooling gaps

**Expectation.** Production PostgreSQL tooling includes native
`pg_dump`/`pg_restore`, `pg_basebackup`/`pg_verifybackup`, PITR/WAL archive
recovery, `pg_upgrade`/`pg_rewind`/`pg_checksums`, and tested version-to-version
and cross-engine migration paths.

**pgrust state (documented facts).**

- Missing native tools: `pg_dump`, `pg_restore`, `pg_basebackup`,
  `pg_verifybackup`, `pg_upgrade`, `pg_ctl`, `pg_rewind`, `pg_checksums`
  (`docs/production/GOALS.md` Baseline; `docs/runbooks/operations.md` §12;
  `crates/bin/` contains only `fuzzgen`, `initdb`, `pagemask`,
  `pg_combinebackup`, `pg_walsummary`, `psql`, `waldesc`, `xtask`).
- Native `initdb` and `postgres --boot` are ported (carve §1 retired,
  2026-09-17). `crates/backend/backup/*` crates and
  `crates/backend/replication/*` exist, and native `pg_combinebackup`,
  `pg_walsummary`, `waldesc` are in-tree (`Cargo.toml`, `crates/bin/`), but
  end-to-end backup/PITR/replication drills are not wired/verified in this
  checkout.
- The Docker image retains official PostgreSQL 18 client tools for init
  scripts, operator access, and logical backup drills (`Dockerfile` header;
  `README.md` Docker section). W3 delivered `docs/runbooks/backup-restore-pitr.md`
  and `scripts/ops/backup_logical.sh`, `scripts/ops/restore_drill.sh`, and
  `scripts/ops/pitr_drill.sh`, which require official PG18 tools via
  `PG_BIN`/`--pg-bin`; no live pgrust drill result is checked in, and the
  `pitr_drill.sh` pgrust source path is gated behind `--experimental-pgrust`
  and restores into a native PG18 disposable target (not production pgrust PITR
  evidence).
- Upgrade: stock PostgreSQL 18 data directories are compatible with pgrust for
  supported/UTF8 formats (`README.md`; carve §1/§11), v0.3 columnar tables
  require dump/restore into v0.4 (`README.md`), and W7 delivered
  `docs/architecture/format-and-upgrade-policy.md`, `docs/runbooks/upgrade.md`,
  `scripts/ops/preflight_upgrade.sh`, and `scripts/ops/logical_upgrade.sh`.
  The policy is still proposed (open questions include an explicit format
  marker, constant drift, v0.3 dump tooling, extension lifecycle), and no
  upgrade drill from a prior pgrust release or native PG18 is recorded here;
  pgrust-side upgrade runtime remains **NEEDS-VERIFICATION**. Carve pin/e2e
  scripts cited in `docs/design/carve-ratifications.md` remain absent from this
  checkout (`docs/production/verification-gaps.md` §a).

**Impact.**

- **Wedge 1:** Medium–High. The analytical replica is derived data, so losing
  it is less catastrophic than losing a primary if it can be rebuilt from
  PostgreSQL 18; however production operation still needs backup/refresh,
  restore, PITR/rebuild drills, and confidence that columnar/Parquet data
  survives crashes and restores. Without runnable drill evidence, reliability
  claims are unproven.
- **Wedge 2:** High (critical). A primary database cannot be recommended
  without tested backup/restore/PITR, versioned on-disk formats, upgrade and
  rollback paths, and checksum/repair tooling (GOALS G1/G4/W3/W7).

**Recommended sequence.**

1. **P0 (W3 scaffolding landed; live evidence still needed):** use
   `docs/runbooks/backup-restore-pitr.md` and `scripts/ops/*` to run and archive
   automated backup/restore/PITR drills using the official PG18 client tools,
   validate exactly which client operations work against pgrust, and restore to
   a disposable native PostgreSQL 18 instance with checksum validation as G1
   requires. These are not yet evidence until drill results/RTO/RPO are
   recorded; pgrust-side PITR remains gated/NEEDS-VERIFICATION.
2. **Wedge 1:** test columnar backup/PITR/replication consistency and
   compaction recovery (W9 readiness/test plan present, runtime tests still to
   run); document rebuild-from-source procedure and RTO/RPO.
3. **Wedge 2:** adopt/ratify the W7 format policy and execute upgrade/rollback
   drills (`docs/runbooks/upgrade.md` / `scripts/ops/preflight_upgrade.sh` and
   `logical_upgrade.sh` present but unexecuted here); implement native tooling
   where GOALS G4 requires (dump/restore, base backup/verify, control/checksums,
   upgrade or documented official-client support) and gate releases on upgrade
   drills.
4. Keep official PG18 clients packaged in Docker/tarball-adjacent guidance
   until native equivalents are verified.

## 4. Client and tooling gaps

**Expectation.** Production users expect psql, drivers/ORMs, BI/SQL clients,
poolers, monitoring/admin tools, and ecosystem utilities to connect and behave
predictably; tools around backups, extensions, and observability usually
assume PostgreSQL server capabilities.

**pgrust state (documented facts).**

- pgrust claims wire and SQL dialect compatibility (`README.md` lines 31–36);
  it ships a Rust `psql` (`crates/bin/psql`) and a wasm `psql.wasm`;
  `crates/interfaces/pgclient` exists in the workspace (`Cargo.toml`).
- Docker image keeps official PostgreSQL 18 client tools (`psql`, `pg_dump`,
  `pg_restore`, `pg_isready`, `pg_basebackup`, ...) (`Dockerfile`;
  `README.md` Docker/Fork image sections).
- Missing native admin/backup utilities listed in §3; extension-dependent
  monitoring/inspection tools may fail where they rely on extensions or C
  internals. W5 delivered `deploy/monitoring/healthcheck.sh`,
  `deploy/monitoring/alerts.yml`, `deploy/monitoring/queries.sql`, and
  `docs/runbooks/observability.md`, which document SQL/process health checks
  and the optional opt-in `pgrust.instance_aux` JSON endpoint (off by default,
  mTLS-only, not a default HTTP health endpoint). There is still no built-in
  Prometheus exporter/`/metrics` endpoint or bundled dashboard, and alerts are
  contract metrics requiring an external exporter/textfile/log pipeline; W5
  was written from source/catalog inspection without a live server run.
- Verification-gaps inventory records PR CI still runs only the 8-crate core
  lib test subset plus xtask hygiene, while `.github/workflows/nightly.yml` and
  `scripts/ci/verify-all.sh` add offline nightly/manual lanes with explicit
  known-gap warnings (isolation overlay still has no runner; proofs ledger
  still fails; full proofs/live crash-sim/fuzz/sanitizers not wired). Client
  compatibility claims are still not backed by a published, reproducible client
  test matrix in this checkout; W6 `scripts/replication/logical_drill.sh`
  exercises `pg_dump`/`psql` through native PG18 harness paths only after a
  live drill is run.

**Impact.**

- **Wedge 1:** Low–Medium. Wire-compatible SQL clients/BI tools can query the
  replica; gaps appear with tools that assume PostgreSQL extensions, backup
  tooling, or server-side features not present. Verify critical clients/ORMs
  before onboarding.
- **Wedge 2:** Medium. Admin/monitoring/backup utilities and ORM introspection
  are part of primary operations; missing official clients or extension
  assumptions increase operational friction and migration cost.

**Recommended sequence.**

1. **Now/Wedge 1:** publish a tested client/tooling matrix (at minimum
   `psql`, official PG18 `pg_dump`/`pg_restore` where W3 drills validate them,
   common drivers/ORMs) with pinned commands; fix/record incompatibilities.
2. **Wedge 1/2:** keep official PG18 client tools packaged for operator and
   backup workflows; add compatibility tests for high-value tools using the W1
   nightly/verify-all scaffolding and W6 drill harnesses once executed.
3. **Wedge 2:** fold monitoring/alerting (W5), W2 deployment, and W4
   security/release docs into the supported operations baseline; live
   validation remains outstanding.

## 5. Packaging and service-manager gaps

**Expectation.** Operators expect distro packages (deb/rpm/Homebrew or
containers), package repositories/version channels, service integration
(systemd), upgrade procedures, and signed/notarized artifacts.

**pgrust state (documented facts).**

- Distribution today: release tarballs with `postgres`, `initdb`, `psql`, and
  share files; Linux x86_64/aarch64 (plus tuned builds), macOS arm64/x86_64/
  universal; SHA-256 files and MANIFEST; macOS binaries ad hoc signed, not
  Apple-notarized (`README.md` Quickstart/macOS note).
- Docker image `malisper/pgrust` is published as a PostgreSQL-image-shape
  drop-in; a source `Dockerfile` + `docker/entrypoint.sh` + `scripts/build-image.sh`
  build fork images (`README.md`; `Dockerfile`; `docker/entrypoint.sh`).
- Service management: `deploy/systemd/pgrust.service`,
  `deploy/systemd/pgrust.env.example`, and
  `deploy/supervisor/pgrust-supervisor.sh` plus
  `docs/runbooks/operations.md` exist (W2 outputs; live clean-host startup not
  recorded here). No distro package manifests/repositories exist in the
  top-level tree, and there is no native `pg_ctl`
  (`docs/runbooks/operations.md` §1).
- Required runtime settings are non-standard and must be packaged/documented:
  `RUST_MIN_STACK=33554432`, stack limit 65520 KiB, `max_stack_depth=60000`,
  `io_method=sync`, dedicated non-root `postgres` user, writable PGDATA/
  socket/log paths (`docs/runbooks/operations.md` §1–§2).
- W12 delivered release-engineering scaffolding:
  `.github/workflows/release.yml`, `scripts/release/build_release.sh`,
  `docs/release/process.md`, `docs/release/supply-chain.md`,
  `RELEASE_CHECKLIST.md`, and `CHANGELOG.md`; W4's `deny.toml` is present and
  the release workflow's `supply-chain` job runs cargo-deny. The release
  workflow has not been executed in this checkout and is draft/scaffold-only.
  Still TODO/blocking for GA: macOS Developer ID signing/notarization, SBOM,
  provenance attestations, pinned `cargo-audit`, automated Docker multi-arch
  publish/digest recording, tuned/PGO and macOS x86_64/universal artifacts,
  and verifying the README glibc 2.34+ floor (Ubuntu 24.04 build yields newer
  GLIBC symbols). See `docs/release/process.md` §1 and `docs/release/supply-chain.md`.

**Impact.**

- **Wedge 1:** Low–Medium. Container + systemd/supervisor deployment is enough
  for early adopter analytical replicas if runtime constraints and backup/
  rebuild procedures are clear; absence of packages increases ops setup cost.
- **Wedge 2:** Medium–High. Bounded primary deployments need predictable
  installs/upgrades, init/service integration, signed artifacts, and
  environment hardening; lack of package repos/SBOM/signing blocks regulated or
  conservative operators.

**Recommended sequence.**

1. **Now:** keep `docs/runbooks/operations.md`, `deploy/systemd/*`,
   `deploy/supervisor/*`, Docker/entrypoint contract, and tarball requirements
   synchronized and exercised (W2); verify systemd/supervisor startup on a
   clean host.
2. **Wedge 2:** close W12 release-engineering TODOs (reproducible builds,
   SBOM, signing/notarization, provenance, pinned dependency audit/changelog,
   Docker publish/digests); then distro packages/repositories
   (deb/rpm/Homebrew) if users require them.
3. Keep macOS Gatekeeper/notarization caveat visible until notarization is
   added (`README.md`).

## 6. Support, LTS, security response, and commercial licensing gaps

**Expectation.** Production adopters expect a vulnerability-response process
(`SECURITY.md`), SBOM/signed releases, dependency audit, version support/LTS
policy, changelog, and often commercial support/indemnification/AGPL
compliance guidance. PostgreSQL itself has a long-lived major-version support
culture.

**pgrust state (documented facts).**

- pgrust is `v0.4-beta`, licensed AGPL-3.0 with PostgreSQL-Licensed portions
  and third-party notices; README explicitly does not recommend production use
  and says to keep PostgreSQL as source of truth
  (`README.md` Status/License; `LICENSE`; `NOTICE`).
- W4 delivered the security baseline: `SECURITY.md` (disclosure process and
  beta best-effort support statement), `deny.toml` (cargo-deny advisories/
  licenses/bans/sources), `docs/security/threat-model.md`,
  `docs/security/hardening.md`, `deploy/security/postgresql.hardening.conf`,
  and `deploy/security/pg_hba.conf.template`. W12 delivered release docs and a
  draft workflow scaffold (`docs/release/process.md`,
  `docs/release/supply-chain.md`, `.github/workflows/release.yml`,
  `RELEASE_CHECKLIST.md`, `CHANGELOG.md`), which references `deny.toml` and
  runs cargo-deny on release tags.
- Still missing or unverified: no SBOM generated/attached, no macOS Developer
  ID signing/notarization automation, no provenance/Sigstore attestations, no
  pinned `cargo-audit` gate or online cargo-deny baseline run, no Docker
  publish/digest automation, and no external security audit. `SECURITY.md`
  still has repository/private-reporting/maintainer-contact placeholders; no
  support/LTS policy (`SUPPORT.md` is absent; no LTS doc in `docs/`); README
  contact channels are Discord/email/X. AGPL compliance notes exist in
  `docs/security/hardening.md` §4 and `docs/release/supply-chain.md` §10, but
  legal review and final distribution/license packaging remain TODO; W4
  `deny.toml` baseline notes 38 workspace members lacking publish/license
  metadata and 108 external crates lacking offline license data that need an
  online audit.
- Licensing implication of the extension decision: in-tree distribution keeps
  bundled code under repo AGPL/PostgreSQL/third-party notices, while an
  in-process third-party plugin ABI would raise combined-work and distribution
  compliance questions requiring legal review (see ADR evaluation criteria and
  follow-ups).

**Impact.**

- **Wedge 1:** Medium. Analytical-replica adopters still need AGPL compliance
  clarity (especially hosted/network use), a security contact/process, and
  confidence in release integrity; internal evaluation can proceed with beta
  caveats.
- **Wedge 2:** High. Bounded primary use in production implies security
  response commitments, supported version/upgrade windows, incident handling,
  signed/verifiable artifacts, and probably commercial support/indemnity for
  many organizations. Without these, Go-live is limited to tolerant internal
  adopters.
- **Wedge 3:** Blocker until support/LTS/compliance/commercial model is
  established (GOALS G4 exit gate).

**Recommended sequence.**

1. **Now (security baseline delivered, close placeholders and TODOs):** use
   `SECURITY.md`, `docs/security/threat-model.md`,
   `docs/security/hardening.md`, `deploy/security/*`, and `deny.toml`; fill
   SECURITY.md contact/repo placeholders, run the online cargo-deny/cargo-audit
   baseline, add the release build guard for test-only features, and record
   the AGPL/license review (`docs/release/supply-chain.md` §10).
2. **Wedge 1:** publish release checksums/MANIFEST/SBOM plan and support
   boundaries (`README.md` Status language is already conservative—keep it);
   execute and attach real SBOM/provenance/signing work before GA; confirm AGPL
   obligations with counsel.
3. **Wedge 2:** finish W12 reproducible/signed/notarized releases, SBOM
   distribution, version support/LTS policy (e.g., which pgrust versions get
   security fixes and upgrade paths), changelog, and if applicable commercial
   support terms.
4. **Wedge 3:** external security audit closed and support/compliance
   materials published per GOALS G4 exit gate.

## Suggested overall sequencing (ecosystem work relative to GOALS)

1. **Immediately (documentation, no code):** ratify ADR Option B and keep this
   gap analysis/matrix synchronized. W14 reconciliation completed the UTF8-only
   versus SQL_ASCII wording alignment in docs/runbooks and docs/security; root
   `SECURITY.md`/`CHANGELOG.md` wording remains a follow-up outside W14's
   `docs/**` + `README.md` scope) and replaced stale "W3–W9 absent/pending"
   notes with the now-present `scripts/ops/`, `docs/runbooks/backup-restore-pitr.md`,
   `docs/runbooks/upgrade.md`, `docs/runbooks/observability.md`,
   `docs/runbooks/replication-failover.md`, `docs/security/`,
   `deploy/security/`, `deploy/monitoring/`, `scripts/replication/`,
   `scripts/soak/`, `scripts/bench/`, `scripts/release/`,
   `docs/architecture/format-and-upgrade-policy.md`,
   `.github/workflows/nightly.yml`, and `.github/workflows/release.yml`.
   Remaining drift is tracked in `docs/compatibility-matrix.md` §12 (proof
   ledger, missing carve pin scripts, wasm ledger, live verification gaps).
2. **Before any Wedge 1 production claim:** execute and record W3
   backup/restore/PITR drills with official PG18 clients (scripts/runbook
   present; pgrust PITR gated/experimental); build the bundled-extension
   catalog + per-extension verification status; run analytical-wedge
   compatibility tests (columnar DML/Parquet/replication per W9/G3 — W9
   readiness/test plan/source now present but not built/run here); check
   release artifact `pg_available_extensions`; execute client/tooling
   compatibility drills.
3. **Before any Wedge 2 primary claim:** adopt and execute W7 format/upgrade
   policy and drills, W4 security/AGPL baseline closeout (assets present,
   audit/placeholders open), W12 release engineering/supply chain (scaffold
   present, GA TODOs open), W5 observability live validation, W6
   replication/failover drill evidence, W8 connection/soak targets, and a
   published support/LTS policy.
4. **Defer:** new plugin ABI (Rust/WASM) and native equivalents of every
   PostgreSQL client/backup tool until concrete demand and prerequisite gates
   justify the engineering/support cost; do not let feature breadth outrank
   data safety or the analytical-replica wedge (`docs/production/GOALS.md`).
