# pgrcolumnar test plan (W9 snapshot)

Status: companion to `docs/production/columnar-readiness.md` (branch
`swarm/w9-columnar`, 2026-12-22). This plan names exact commands for the new
regression module and the closest existing columnar suites, expected runtime
and isolation constraints, and what cannot be exercised in this snapshot.

## New regression coverage

New file:
`crates/backend/access/pgrcolumnar/pgrc_qa/tests/dml_compaction.rs`

It is registered as the shared module `t_dml_compaction` in
`crates/backend/access/pgrcolumnar/pgrc_qa/tests/pgrc_qa_suite.rs`
(`autotests = false`; `tests/registered.rs` is the suite guard). The three
tests are storage-layer composition tests over `pgrc_write` / `pgrc_format` /
`pgrc_read` using the existing QA rig (`pgrc_qa::corpus`, `pgrc_qa::simvfs`,
`pgrc_write::testkit`):

1. `delete_vector_visibility_replace_and_compaction_after_delete`
   - base part publish + decode;
   - `publish_compile` DV in-progress invisible on both writer
     (`effective_manifest`) and reader (`resolve_effective`) walks;
   - duplicate DV marks are idempotent; committed DV sidecar envelope/CRC and
     decoded payload checked;
   - aborted DV compile invisible; `cleanup_dir` repoints `CURRENT` and
     reclaims the dead manifest and DV sidecar;
   - next compile is replace-not-stack (seeded existing DV + new mark =>
     complete `{2,3,7}` set);
   - compaction after delete (`publish_compact` retiring `(part_no, dv_gen)`)
     with in-progress invisibility, output flags/rows/DV triplet, survivor
     decode, and cleanup of retired input part + DV sidecar.
2. `null_duplicate_and_empty_batch_roundtrip`
   - multi-column (int8/text/f64) fixture with duplicate values, NULL rows,
     empty string, and an all-NULL column, cut into multiple parts by
     `PartCutPolicy`;
   - full `verify_manifest` round-trip over all parts;
   - zero-row writer: `finish` seals nothing, `publish` refuses typed with
     `WriteError::Contract { detail: "publish with zero sealed parts" }` and
     leaves no files.
3. `ddl_add_drop_column_manifest_evolution`
   - metadata-only ADD COLUMN via `publish_ext` + `PlanBuilder::describe`:
     header schema fingerprint, `MANIFESTF_SCHEMAS`, `EXT_SCHEMAS` run and
     opaque semantics;
   - new-schema part published alongside old-schema part; both decode under
     their own schemas;
   - reader `resolve_effective` validates header `schema_fingerprint` and
     refuses a stale expected schema with `OpenMismatch`;
   - DROP COLUMN back to the one-column schema: header fingerprint, part
     fingerprints and `EXT_SCHEMAS` run update correctly.

DML admission behavior (UPDATE / DELETE / MERGE and ON CONFLICT DO NOTHING
admitted; ON CONFLICT DO UPDATE refused typed) is unit-tested in
`pgrc_front::dml`, `pgrc_front::route`, `tableam::tests`, and is exercised by
the tableam/Gravity admission gate; it was not duplicated here because
`pgrc_qa` does not depend on `pgrc_front`/`pgrc_am` (adding that dependency is
outside this workstream's file scope).

## Exact commands

Run from the worktree root
`/Users/nx3/ws_outrepo/pgrust-wt/w9-columnar` with the pinned toolchain
(`rust-toolchain.toml`: Rust 1.96.0). `cargo metadata --no-deps` confirms the
package name is `pgrc_qa`.

### Fast syntax/format check (works without Cargo dependency download)

```bash
rustfmt --edition 2021 --check \
  crates/backend/access/pgrcolumnar/pgrc_qa/tests/dml_compaction.rs \
  crates/backend/access/pgrcolumnar/pgrc_qa/tests/pgrc_qa_suite.rs
```

### Compile the QA suite target

```bash
cargo check -p pgrc_qa --test pgrc_qa_suite --locked
```

### Run the new module

```bash
# Whole new module
cargo test -p pgrc_qa --test pgrc_qa_suite t_dml_compaction:: --locked

# Individual tests
cargo test -p pgrc_qa --test pgrc_qa_suite \
  t_dml_compaction::delete_vector_visibility_replace_and_compaction_after_delete \
  --locked
cargo test -p pgrc_qa --test pgrc_qa_suite \
  t_dml_compaction::null_duplicate_and_empty_batch_roundtrip --locked
cargo test -p pgrc_qa --test pgrc_qa_suite \
  t_dml_compaction::ddl_add_drop_column_manifest_evolution --locked
```

### Registration guard and existing QA batteries

```bash
# Registration guard for pgrc_qa_suite (must stay green after adding the module)
cargo test -p pgrc_qa --test pgrc_qa_suite t_registered:: --locked

# Known-issues / #462 regressions
cargo test -p pgrc_qa --test pgrc_qa_suite t_known_issues:: --locked

# Whole QA suite in one process (smoke tier default; see runtime below)
cargo test -p pgrc_qa --test pgrc_qa_suite --locked

# Full remote tier (very slow; not a PR gate)
PGRC_QA_SCALE=full cargo test -p pgrc_qa --test pgrc_qa_suite --locked

# Workspace hygiene gate used by CI
cargo xtask check test-registry
```

### Closest existing unit/integration tests for related surfaces

```bash
# DML admission (UPDATE/DELETE/MERGE and ON CONFLICT DO NOTHING admitted; DO UPDATE refused), Stage B tombstones, compile
cargo test -p pgrc_front --lib dml::tests --locked
cargo test -p pgrc_front --lib route::tests --locked
cargo test -p pgrc_front --lib stageb::tests --locked
cargo test -p pgrc_front --lib compile::tests --locked

# Refusal identity, visibility law, FASTADD, WALGEN
cargo test -p pgrc_am --lib refusal_identity_is_pinned --locked
cargo test -p pgrc_am --lib visibility_law_is_the_old_am_truth_table --locked
cargo test -p pgrc_am --lib fastadd::tests --locked
cargo test -p pgrc_am --lib walgen::tests --locked

# Writer DML/compaction/DDL/crash matrices
cargo test -p pgrc_write --lib fastadd --locked
cargo test -p pgrc_write --lib crash_matrix --locked
cargo test -p pgrc_write --lib compactp --locked
cargo test -p pgrc_write --lib no_storage --locked

# Compaction policy/rowmap pure tests
cargo test -p pgrc_compact --test pgrc_compact_suite --locked

# Format/refusal, WAL redo/truncate
cargo test -p pgrc_format --lib --locked
cargo test -p pgrc_wal --lib --locked

# COPY/parquet option-surface and type-mapping unit tests
cargo test -p copy_cmd --lib parquet --locked

# Index AM admission/refusal test
cargo test -p indexcmds --lib pgrc_index_check --locked
```

## Expected runtime

- **New module tests:** negligible execution time (in-memory `SimVfs`/`MemVfs`,
  10–12 rows, 3–4 parts; well under 1 second of test body time once built).
  Compile/link time for `pgrc_qa_suite` dominates and was **not measured in
  this snapshot** (no local build completed; see blockers).
- **Full `pgrc_qa_suite` smoke tier:** default `PGRC_QA_SCALE` is the laptop
  smoke tier (`simvfs_seeds = 2`, `fuzz_per_part = 250`,
  `ladder_kills = 6` in `pgrc_qa/tests/common/mod.rs`). It includes SimVfs
  crash sweeps, WAL checkpoint sweeps, the fuzzer, and the real-process
  `qa_crash_harness` kill ladder; expect **minutes** on a warm build, not
  seconds. Exact time was not measured here.
- **`PGRC_QA_SCALE=full`:** remote tier (`24` seeds, `20_000` mutations/part,
  `300` kills); expect a long nightly/remote run (tens of minutes or more,
  machine-dependent; unmeasured).
- **Targeted `pgrc_front`/`pgrc_am`/`pgrc_write`/`pgrc_wal` tests:** build cost
  is dominated by backend dependency crates; after a warm target directory,
  filtered lib tests are typically seconds to a couple of minutes. Unmeasured
  here.

## Isolation / process requirements

- `dml_compaction.rs` is intentionally a shared module of `pgrc_qa_suite`, not
  a standalone `[[test]]` target. It uses only local state:
  - per-test `SimVfs`/`MemVfs` under `/qa/...` or `/tbl/...`; no real
    filesystem paths, no cwd changes, no environment mutation;
  - per-test scripted `Probe` (clog verdicts); no process-wide seam set;
  - no `#[global_allocator]`, no `current_exe(`, no `pub static` mutable state,
    no `env::set_var`/`remove_var`, no `/proc`.
  This keeps it safe beside the other modules in the shared suite process and
  satisfies `tests/registered.rs`.
- Do **not** move the file to a standalone target without a documented reason;
  `tests/registered.rs` enforces the exactly-one-place rule and `cargo xtask
  check test-registry` checks it.
- The QA batteries read `PGRC_QA_SCALE` from the environment. Set it only on
  the command line; do not mutate it inside tests.
- `kill9_ladder.rs` spawns the `qa_crash_harness` binary and kills it; it must
  run with a writable temp directory and cannot be parallelized with another
  process using the same base path. `fuzz_read.rs` is its own `[[test]]` target
  in `pgrc_qa/Cargo.toml` (do not merge it into the suite).
- Tests that touch real pgrust server processes (isolation overlay, e2e SQL,
  backup/PITR, replication) require unique data directories, `initdb`/server
  startup, and process cleanup; they are not part of the unit/QA suite.

## Local snapshot blockers / what was attempted

### Later live run (2026-12-22): compiled and passed

After `cargo fetch --locked` populated the dependency cache and a macOS arm64
dev build was available, the full QA suite was compiled and executed in the
dev worktree:

```bash
cargo test --locked --offline -p pgrc_qa --test pgrc_qa_suite
```

Result: **43 passed; 0 failed; 0 ignored** (1.03 s), including all three new
`t_dml_compaction` tests:
`delete_vector_visibility_replace_and_compaction_after_delete`,
`null_duplicate_and_empty_batch_roundtrip`, and
`ddl_add_drop_column_manifest_evolution`. The earlier blocked attempt below is
kept for historical accuracy.

- Attempted earlier (2026-12-22, before `cargo fetch`):

  ```bash
  time cargo check -p pgrc_qa --test pgrc_qa_suite --locked --offline
  ```

  Result: failed in dependency resolution before compiling:
  `error: failed to download cc v1.4.0` (not present in the local Cargo cache;
  `--offline` + no network installs). Elapsed ~0.9 s. No Rust compile/test
  result was obtained.
- `rustfmt --edition 2021 --check` on the new test file and suite root was run
  and passed (exit 0 after formatting the new file).
- `cargo metadata --no-deps --format-version 1` was run and confirmed the
  package names (`pgrc_qa`, `pgrc_format`, `pgrc_write`, `pgrc_read`,
  `pgrc_front`, `pgrc_am`, etc.).

## What still cannot be tested in this snapshot

- **Server-level SQL behavior**: INSERT/UPDATE/DELETE/TRUNCATE, ON CONFLICT,
  MERGE, triggers, RLS, partitions/inheritance, prepared transactions,
  SSI/REPEATABLE READ, EPQ, concurrent compaction/rotation. The isolation
  specs exist under `regress/isolation-overlay/specs/pgrc-*.spec` with expected
  outputs under `expected/`, but the runner/driver is absent
  (`scripts/pgrc-isolation.sh` missing; `regress/isolation-overlay/README.md`
  describes an overlay only). Several referenced e2e scripts
  (`scripts/pgrc-ddl-e2e.sh`, `scripts/pgrc-crash-durability-e2e.sh`,
  `scripts/pgrc-trickle-gate-e2e.sh`, `scripts/pgrc-parquet-parallel-e2e.sh`,
  etc.) are also absent.
- **Parquet end-to-end loads**: need a running server and fixture Parquet files
  (the unit tests cover option parsing and conversion planning; the parallel
  drivers' e2e scripts/fixtures are not wired here).
- **Backup / restore / PITR / physical and logical replication / failover**:
  require multiple server processes, archive/restore setup, and external
  tooling (`pg_basebackup`/`pg_verifybackup`/`pg_rewind`/`pg_checksums` are
  listed as absent in `docs/production/GOALS.md`). Only WAL/redo/cleanup and
  spool unit tests exist in this snapshot.
- **Crash recovery on a real filesystem**: SimVfs/MemVfs models and the
  kill -9 ladder cover crash points in-process/real process, but no
  power-loss/ENOSPC/EIO/torn-page drill is wired.
- **Checksum reporting through `pg_stat_database.checksum_failures`** and
  operator-facing corruption handling: storage-level CRC refusal is tested;
  server-stat integration needs a live server.
- **Long-running soak, memory/RSS bounds, latency, 72h stability, 5k
  connections**: not tested in this snapshot.
- **CI wiring**: `.github/workflows/ci.yml` currently runs only a small
  eight-crate lib test subset plus xtask hygiene; `pgrc_qa` tests and the
  pgrcolumnar crate unit tests are not in that gate. Adding them to CI is
  outside this workstream's allowed file scope; recommend a nightly/smoke lane
  (W1) as the next step.
