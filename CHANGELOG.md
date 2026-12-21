# Changelog

All notable changes to pgrust are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Release identifiers follow a SemVer-like scheme with pre-release suffixes
(`-beta`, `-rc.N`); git tags are `v<version>` while artifact filenames use
`<version>` without the leading `v`. This changelog was introduced after
`v0.4-beta` was announced; dates are recorded only when known and are marked
**TBD** where this checkout does not contain a release date. Entries below
distinguish verified behavior from known gaps and planned release-engineering
work; they are not a production-readiness claim.

## [Unreleased]

### Added

- **Release engineering and supply-chain baseline (W12).**
  - `.github/workflows/release.yml` release workflow scaffold:
    tag/`workflow_dispatch` preflight (clean tree, tag/commit validation,
    metadata), `cargo-deny` supply-chain job, Linux x86_64/aarch64 and
    macOS arm64 build matrix for `postgres`, `initdb`, and `psql` with the
    staged `share/` tree, tarball packaging, checksum/smoke verification, and
    a draft GitHub Release with aggregate `SHA256SUMS` and `MANIFEST.txt`.
  - `scripts/release/build_release.sh`: deterministic-ish release tarball
    builder with dirty-tree refusal (`--allow-dirty` override), normalized
    tar/gzip output, `BUILD_INFO.json`, in-tarball `SHA256SUMS`, per-tarball
    `.sha256` sidecar, and aggregate `SHA256SUMS`.
  - `docs/release/process.md` (release runbook, versioning, artifact matrix,
    gates, signing/notarization plan, Docker digest publishing, rollback/yank
    policy), `docs/release/supply-chain.md` (toolchain pinning, lockfile
    audit, cargo-deny/cargo-audit/vet, SBOM, provenance, reproducibility,
    keys/custody, vulnerability response, AGPL/license notes),
    `RELEASE_CHECKLIST.md`, and this `CHANGELOG.md`.
  - Still TODO/blocking for GA and clearly marked in the workflow/docs:
    macOS Developer ID signing/notarization (binaries remain ad-hoc signed
    for beta), SBOM generation/attachment, SLSA-style provenance/Sigstore
    attestations, pinned `cargo-audit` gate, Docker multi-arch
    publish/digest automation, and restoration of the PGO/tuned builder
    scripts referenced by `benchmarks/pgo/README.md`.
- **Security baseline (W4, on `main`; merge prerequisite for the release
  workflow's `cargo-deny` job).** `SECURITY.md` vulnerability-disclosure
  policy, `deny.toml` cargo-deny configuration (cargo-deny 0.22.3),
  `docs/security/threat-model.md`, and `docs/security/hardening.md`.
- **Other production-readiness workstreams** (W1 nightly verification
  lanes/gap inventory, W2 systemd/supervisor packaging, W3 backup/restore/PITR
  drills, W5 observability, W8 connection/memory soak harness, W10
  extension/compatibility ADR) add their own scripts/docs under their scopes;
  see the repository docs and `docs/production/GOALS.md`.

## [0.4-beta] - TBD (pre-release)

`v0.4-beta` is the current beta line. `README.md` announces it as out, but no
release date is recorded in this checkout, so the date is left **TBD**. This
entry is reconstructed from the verified repository docs (`README.md`
"What's new in v0.4-beta", `docs/production/GOALS.md` baseline, and
`docs/production/verification-gaps.md`); it is not a complete commit-by-commit
history.

### Added

- **Gravity query engine.** A vectorized, push-based engine that runs every
  query and statement kind with PostgreSQL semantics (DML with `ON CONFLICT`
  and `RETURNING`, triggers, row locks, cursors, PL/pgSQL and SPI, `COPY`)
  over both columnar tables and the ordinary row store. Its JIT compiles
  plans to AArch64 or x86-64 machine code (WebAssembly in the browser build)
  and interprets when compiling would not pay off. Gravity replaces the
  previous query engine.
- **`pgrcolumnar` expansion.** Columnar tables store compressed immutable
  parts with zone maps, delete vectors, and background compaction; reads see
  PostgreSQL MVCC snapshots and writes are transactional. Small inserts land
  in a row-store front folded into parts in the background; `UPDATE`/`DELETE`
  mark delete vectors. Columnar tables support non-unique B-tree, hash,
  GiST, SP-GiST, and GIN indexes, are WAL-logged (crash recovery and
  replication), support row locks and a `sorted_by` table option. `ON
  CONFLICT` and `MERGE` are not supported on columnar tables yet.
- **Unified memory budget.** One budget sized from the machine covers the
  buffer pool, columnar caches, and running queries; near the limit pgrust
  cancels the statement holding the most memory instead of letting the OS
  OOM-killer take down the server.
- **`jsonb` statistics.** `ANALYZE` collects statistics on keys and values
  inside `jsonb` columns and the planner uses them for `->`, `->>`, `#>`,
  `#>>`, `?`, `?|`, and `?&` estimates (on by default via
  `pgrust.jsonb_path_stats`).
- **Condition cache for columnar filters.** Reuses filter results across
  statements over immutable data; `full` (default, also `on`) stores match
  counts, with `rows`, `granule`, and `off` modes and separate controls
  (`pgrust.dict_filter_cache`, `pgrust.zone_store`) for per-dictionary-code
  filter tables and the zone-map result store.
- **pgrust's own `initdb`** and **`pg_cron` 1.6** included in the shipped
  extension set. In-tree extensions also include pgvector,
  pg_stat_statements, pg_trgm, hstore, pgcrypto, postgres_fdw, and most
  contrib modules (see `README.md`).
- **Release artifacts (as documented in `README.md`).** Self-contained
  tarballs carrying `bin/postgres`, `bin/initdb`, `bin/psql`, and the share
  tree (`bin/share/`), with `.sha256` sidecars and a `MANIFEST.txt`; a
  multi-arch Docker image (`malisper/pgrust:v0.4-beta`, plus `-amd64` and
  `-arm64` tags) retaining PostgreSQL 18 client tools. The repository's
  release workflow/packaging automation for these artifacts is added under
  `[Unreleased]` (W12).

### Changed

- Version identity and build stamping: `postgres --version` prints the
  pgrust version and PostgreSQL compatibility line, and `select version()`
  reports the build id from `PGRUST_BUILD_ID` (or the checkout's short commit
  when unset). The compiled `PGRUST_VERSION` constant is `0.4-beta`.
- Development moved in the open in this repository starting with
  `v0.4-beta`; features/fixes are pushed here rather than held for monthly
  private releases (per `README.md`).
- **Upgrade note:** columnar tables written in the v0.3.x format are refused
  by v0.4-beta. Dump them with the v0.3 binary and restore into v0.4-beta;
  in-place upgrade is not supported. Server encoding support is UTF8 only
  (SQL_ASCII and other non-UTF8 encodings are refused per the
  `docs/design/carve-ratifications.md` §11 addendum; UTF8 is the only accepted
  server encoding), and `io_method` supports `sync` and `worker` only.

### Removed

- The previous query engine was replaced by Gravity.

### Fixed

- No separately verified fix list is recorded in this checkout for
  `v0.4-beta`; consult repository history and `README.md`. Do not infer fixes
  from the absence of an entry here.

### Security

- No specific security fixes are claimed in this entry. The security policy,
  threat model, hardening baseline, and `deny.toml` dependency-audit
  configuration are tracked in W4 (see `[Unreleased]`); vulnerability
  reporting and coordinated-disclosure expectations are defined in
  `SECURITY.md`.

### Known gaps / not production-ready

- **Status:** `v0.4-beta` is a beta; `README.md` explicitly does not
  recommend production use. Keep native PostgreSQL 18 as the source of truth
  for data you cannot afford to lose.
- **Compatibility/architecture limits (from `docs/production/GOALS.md`
  baseline):** no C extension ABI (extensions are in-tree); PL/Python,
  PL/Perl, and PL/Tcl are not supported; server encodings UTF8 only
  (SQL_ASCII and other non-UTF8 encodings refused); `io_method` sync/worker only; no native `pg_dump`,
  `pg_restore`, `pg_basebackup`, `pg_verifybackup`, `pg_upgrade`, `pg_ctl`,
  `pg_rewind`, or `pg_checksums` (release tarballs ship only `postgres`,
  `initdb`, and `psql`; use official PostgreSQL 18 client tools or the Docker
  image where the runbooks require them); columnar `ON CONFLICT`/`MERGE`
  unsupported; single-process threaded model means a fatal signal or UB can
  terminate the whole server generation.
- **Scale/soak gaps:** ~3 MB per connection vs the ≤1 MB target;
  5k-connection Linux validation pending; unresolved soak RSS growth marker
  (see `docs/production/GOALS.md` and W8 soak work).
- **Verification gaps (see `docs/production/verification-gaps.md`):**
  `proofs/check-ledger-completeness.py` fails at baseline (211 duplicate
  ledger oids, 44 unexplained extras); `regress/isolation-overlay/` has no
  executable runner (lane exits 78); full `proofs/run-suite.sh` release-gate
  tiers are not wired (serial 6 GiB protocol; documented known times are
  hours/days); live-server crash-simulator/fuzzgen modes need a DUT/cell;
  full workspace tests and sanitizers are not wired in CI/nightly.
- **Release/supply-chain gaps (see `docs/release/process.md` and
  `docs/release/supply-chain.md`):** macOS binaries are signed ad hoc and
  not notarized (Gatekeeper note in `README.md`); no SBOM, signed
  provenance/attestations, or pinned `cargo-audit` gate yet; no automated
  Docker publish/digest recording; tuned/PGO artifact builder scripts
  referenced by `benchmarks/pgo/README.md` are absent in this checkout;
  README's Linux glibc 2.34+ floor conflicts with the `build.rs` note that
  Ubuntu 24.04 builds need `GLIBC_2.38` and must be resolved before GA.
