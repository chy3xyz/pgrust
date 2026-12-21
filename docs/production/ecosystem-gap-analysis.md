# Ecosystem Gap Analysis vs Production PostgreSQL Expectations

- Status: planning snapshot for `v0.4-beta`, 2026-12-22 (W10)
- Companion docs: `docs/architecture/extension-and-compatibility-adr.md`,
  `docs/compatibility-matrix.md`, `docs/production/GOALS.md`,
  `docs/production/verification-gaps.md`, `docs/design/carve-ratifications.md`,
  `docs/runbooks/operations.md`, `README.md`.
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
| Backup / restore / upgrade tooling gaps | Medium–High (source rebuild mitigates data-loss risk; restore/PITR drills still needed) | High (critical) | W3 backup/restore/PITR drills with official PG18 clients first; W7 upgrade policy; native tools later |
| Client / tooling compatibility gaps | Low–Medium | Medium | Wire/client compatibility matrix + drill against official PG18 tools; package clients |
| Packaging / service-manager gaps | Low–Medium | Medium–High | Keep tarball/Docker/systemd/supervisor path current; distro/release engineering after W2/W12 |
| Support / LTS / security / AGPL/commercial licensing gaps | Medium (AGPL compliance review needed) | High | W4 security + AGPL note; W12 release engineering; publish support/LTS policy before primary wedge |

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
  `README.md` Docker section). `docs/runbooks/operations.md` §12 directs users
  to PostgreSQL 18 client tools where the backup runbook specifies, but that
  runbook (`docs/runbooks/backup-restore-pitr.md`) and `scripts/ops/` are
  absent in this checkout (W3 pending).
- Upgrade: stock PostgreSQL 18 data directories are compatible with pgrust for
  supported/UTF8 formats (`README.md`; carve §1/§11), v0.3 columnar tables
  require dump/restore into v0.4 (`README.md`), and on-disk/WAL/columnar format
  versioning + upgrade/rollback policy is GOALS G1/G4, W7 pending. Carve pins
  and e2e scripts cited in `docs/design/carve-ratifications.md` are absent
  from this checkout (`docs/production/verification-gaps.md` §a).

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

1. **P0 now (W3, depends on W1/W2):** create `docs/runbooks/backup-restore-pitr.md`
   and `scripts/ops/*`; run automated backup/restore/PITR drills using the
   official PG18 client tools and validate exactly which client operations
   work against pgrust; restore to a disposable native PostgreSQL 18 instance
   checksum-validated as G1 requires.
2. **Wedge 1:** test columnar backup/PITR/replication consistency and
   compaction recovery as part of W9; document rebuild-from-source procedure
   and RTO/RPO.
3. **Wedge 2:** publish versioned on-disk/WAL/columnar format policy and
   upgrade/rollback drills (W7); implement native tooling where GOALS G4
   requires (dump/restore, base backup/verify, control/checksums, upgrade or
   documented official-client support) and gate releases on upgrade drills.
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
  internals. `docs/runbooks/operations.md` notes there is no built-in HTTP
  health endpoint and health checks use SQL/process checks; observability
  automation is W5 pending (`deploy/monitoring/` absent).
- Verification-gaps inventory records CI only runs an 8-crate lib test subset
  and no regression/isolation/fuzz/sanitizer/benchmark jobs in baseline
  (`docs/production/verification-gaps.md` §c.5; `docs/production/GOALS.md`
  Baseline). Client compatibility claims are not backed by a published,
  reproducible client test matrix in this checkout.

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
   `psql`, official PG18 `pg_dump`/`pg_restore` where W3 validates them,
   common drivers/ORMs) with pinned commands; fix/record incompatibilities.
2. **Wedge 1/2:** keep official PG18 client tools packaged for operator and
   backup workflows; add compatibility tests for high-value tools once W1's CI
   lanes exist.
3. **Wedge 2:** fold monitoring/alerting (W5) and release/hardening docs (W2,
   W4) into the supported operations baseline.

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
  `docs/runbooks/operations.md` exist (W2 outputs). No distro package
  manifests/repositories exist in the top-level tree, and there is no native
  `pg_ctl` (`docs/runbooks/operations.md` §1).
- Required runtime settings are non-standard and must be packaged/documented:
  `RUST_MIN_STACK=33554432`, stack limit 65520 KiB, `max_stack_depth=60000`,
  `io_method=sync`, dedicated non-root `postgres` user, writable PGDATA/
  socket/log paths (`docs/runbooks/operations.md` §1–§2).
- GOALS G4/W12 release engineering (reproducible builds, SBOM,
  signing/notarization, dependency audit) is pending; baseline has no
  signed/notarized release automation or dependency-audit config
  (`docs/production/GOALS.md` Baseline; `deny.toml` absent in this checkout).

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
2. **Wedge 2:** W12 release engineering (reproducible builds, SBOM,
   signing/notarization, dependency audit/changelog); then distro packages/
   repositories (deb/rpm/Homebrew) if users require them.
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
- Missing at baseline: `SECURITY.md`, SBOM, signed/notarized release
  automation, dependency-audit config (`docs/production/GOALS.md` Baseline;
  confirmed absent: `SECURITY.md`, `deny.toml`, release/sign workflows in
  `.github/workflows/`). GOALS G2/W4 and G4/W12 target these.
- No support/LTS policy or commercial-support terms are published in the repo
  (`SUPPORT.md` absent; no LTS doc in `docs/`); `README.md` contact channels
  are Discord/email/X. AGPL compliance note is a G2 deliverable, not yet
  present (`docs/production/GOALS.md` G2).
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

1. **P0 (W4):** publish `SECURITY.md` and vulnerability-response process,
   threat model, hardening templates, dependency audit config, and AGPL
   compliance note (G2).
2. **Wedge 1:** publish release checksums/MANIFEST/SBOM plan and support
   boundaries (`README.md` Status language is already conservative—keep it);
   confirm AGPL obligations with counsel.
3. **Wedge 2:** W12 reproducible/signed/notarized releases, SBOM distribution,
   version support/LTS policy (e.g., which pgrust versions get security fixes
   and upgrade paths), changelog, and if applicable commercial support terms.
4. **Wedge 3:** external security audit closed and support/compliance
   materials published per GOALS G4 exit gate.

## Suggested overall sequencing (ecosystem work relative to GOALS)

1. **Immediately (documentation, no code):** ratify ADR Option B, publish this
   gap analysis and the compatibility matrix, and fix doc drift called out in
   `docs/compatibility-matrix.md` §12 (UTF8-only vs SQL_ASCII, missing scripts/
   notes/runbook handoffs, stale proof/wasm ledger references).
2. **Before any Wedge 1 production claim:** W3 backup/restore/PITR drills with
   official PG18 clients where supported; bundled-extension catalog +
   per-extension verification status; analytical-wedge compatibility tests
   (columnar DML/Parquet/replication per W9/G3); release artifact
   `pg_available_extensions` check; client/tooling compatibility drill.
3. **Before any Wedge 2 primary claim:** format/version upgrade policy and
   drills (W7), W4 security/AGPL baseline, W12 release engineering/supply
   chain, W5 observability, W6 replication/failover drill, W8 connection/soak
   targets, and a published support/LTS policy.
4. **Defer:** new plugin ABI (Rust/WASM) and native equivalents of every
   PostgreSQL client/backup tool until concrete demand and prerequisite gates
   justify the engineering/support cost; do not let feature breadth outrank
   data safety or the analytical-replica wedge (`docs/production/GOALS.md`).
