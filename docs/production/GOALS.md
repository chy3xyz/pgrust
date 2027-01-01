# pgrust Production-Readiness Goals

Status: active planning document (2026-12-22). This translates the production-readiness
assessment into verifiable goals and a parallel workstream (swarm) backlog.

## Objective

Make pgrust trustworthy enough to carry real workloads in a deliberately narrow wedge:

1. **Wedge 1 (now → 3–6 months):** production-grade **read-only analytical replica / columnar
   query engine** fed from a native PostgreSQL 18 source of truth.
2. **Wedge 2 (6–12 months):** **single-node primary database** for bounded, non-critical
   workloads once data-safety gates are continuously green.
3. **Wedge 3 (12+ months):** general-purpose primary / HA database, only after ecosystem,
   upgrade, security-audit, and support gates are closed.

Non-negotiable priority order:

> **Data safety > Compatibility > Performance > Feature breadth**

And two operating rules:

- A verification asset that is not wired into an automated gate does not count as evidence.
- Every public claim (compatibility, performance, reliability) must be reproducible from the
  repository with a documented command and pinned environment.

## Baseline (at planning time)

- Version: `v0.4-beta`; README explicitly does not recommend production use.
- Scale: 943 workspace members, ~3.5M lines of Rust under `crates/` (excluding the C
  reference snapshot), ~18k `#[test]` annotations.
- Proofs: `proofs/USER_FACING_FUNCTIONS.tsv` — 1397 proved, 466 tested, 1352 excluded of 3400
  user-facing scalar functions; `proofs/EXCLUDED_COVERAGE.tsv` records zero coverage-guided
  fuzzing rows for excluded functions.
- CI (`.github/workflows/ci.yml`): 5 Ubuntu jobs (xtask checks, check-fast, lint-fast,
  check-dev, and a 7-crate lib test subset). No regression, isolation, crash-simulator,
  fuzz, proof, sanitizer, benchmark, or macOS job.
- Existing but unwired assets: `crash-simulator/`, `crates/bin/fuzzgen/`, `proofs/`,
  `regress/isolation-overlay/` (expected outputs only; no runner in this snapshot).
- Known blockers: no C extension ABI; server encodings limited to UTF8/SQL_ASCII;
  `io_method` sync/worker only; no native `pg_dump`/`pg_restore`/`pg_basebackup`/
  `pg_verifybackup`/`pg_upgrade`/`pg_ctl`/`pg_rewind`/`pg_checksums`; single-process
  thread model means a fatal signal/UB kills the whole server; ~3 MB per connection vs
  ≤1 MB target; 5k-connection Linux validation pending; unresolved soak RSS growth marker;
  no `SECURITY.md`, SBOM, signed/notarized release automation, or dependency-audit config.
- Documentation drift: references to missing `scripts/check.sh`, `docs/verification/`,
  `notes/`, `crates/context/`; `crates/README.md` and `proofs/README.md` stats are stale.

## Goals and exit gates

### G0 — Reproducible verification foundation (P0)

**Goal:** turn existing verification assets into executable, discoverable gates.

- Wire regression/isolation/differential suites, `crash-simulator`, `fuzzgen`, `proofs`,
  and sanitizer runs into layered CI (PR gate ≤30 min; nightly; weekly/release).
- Inventory and either restore or remove references to missing scripts/docs; make docs,
  scripts, and proof statistics internally consistent.
- One documented command reproduces every headline compatibility/performance claim.

**Exit gate:** clean checkout runs the documented verification lane; nightly publishes
pass/fail and coverage/proof deltas; no broken doc/script references in CI link check.

### G1 — Data safety and crash recovery (P0)

**Goal:** prove that committed data survives every supported failure mode.

- Automated backup / restore / PITR drills (import + export paths, checksum validation,
  restore to a disposable native PostgreSQL 18 instance).
- Crash/fault-injection matrix: `kill -9`, torn pages, power-loss simulation, WAL
  truncation/corruption, `ENOSPC`, `EIO`, fsync failure, checkpoint interruption.
- External supervisor/watchdog with crash artifacts and automatic restart; explicit
  panic/abort policy; lint ratchet on new `unwrap`/`expect`/`panic!` in user-input paths.
- Versioned on-disk/WAL/columnar formats with documented upgrade and rollback paths.

**Exit gate:** injected failures preserve "committed not lost, uncommitted not visible";
weekly restore drill passes with recorded RTO/RPO; a full process crash auto-recovers and
leaves diagnosable artifacts.

### G2 — Operations, security, and packaging baseline (P0)

**Goal:** a VPS operator can deploy, secure, observe, back up, and recover pgrust without
guesswork.

- systemd unit / container guidance with required stack and environment settings
  (`RUST_MIN_STACK`, `LimitSTACK`, `io_method`, `max_stack_depth`), non-root user, file
  permissions, log rotation, graceful shutdown.
- Security baseline: `SECURITY.md` and vulnerability-response process, threat model,
  TLS/SCRAM/hostssl templates, no-trust `pg_hba.conf` template, dependency audit config,
  release signing/notarization/SBOM plan, AGPL compliance note.
- Observability: health check, key metrics/log events, alert rules for crash restarts,
  disk, replication lag, backup failures, checksum errors, memory pressure/query cancel.

**Exit gate:** documented deployment passes a hardening checklist; restore drill and crash
restart are observable; security policy and audit config exist and are exercised in CI.

### G3 — Replication, connection scale, and columnar productionization (P1)

**Goal:** make the analytical-replica wedge robust and pave the way for a bounded primary.

- Physical/logical replication end-to-end: initial sync, streaming WAL, lag monitoring,
  slot management, resync/rebuild, controlled promotion/failover drills, data-loss
  boundary documented.
- Connection scale and memory: reach ≤1 MB per connection target (or document the revised
  target), validate 5k connections on Linux, resolve soak RSS creep, exercise admission
  gate + pooler interaction, 24–72h soak.
- `pgrcolumnar`: `ON CONFLICT`/`MERGE`, DML/DDL edge cases, compaction recovery/limits,
  backup/PITR/replication consistency, Parquet correctness.

**Exit gate:** 72h soak stable with documented memory/latency; replica failover drill
passes with bounded data loss; columnar DML/compaction differential tests green.

### G4 — Ecosystem, upgrades, and productization (P1/P2)

**Goal:** decide and execute the compatibility boundary and long-term lifecycle.

- Extension strategy ADR: thread-safe native Rust/WASM plugin ABI **or** explicitly
  in-tree-only with prioritized in-tree extensions and migration guidance.
- Native or officially supported tooling for backup/restore, base backup/verify, upgrade,
  control, checksums, and WAL inspection.
- Upgrade/format migration tooling and compatibility matrix (native PG 18 ↔ pgrust,
  pgrust version N → N+1).
- Reproducible performance harness and CI trend gate (ClickBench, pgbench, OLTP/analytical
  mix, high concurrency, connection scale).
- Release engineering: automated reproducible builds, SBOM, signed/notarized artifacts,
  dependency-audit/vet, changelog/SECURITY docs, support/LTS policy.

**Exit gate:** external security audit closed; at least one release upgrade drill from
prior version and one from native PG 18; performance claims reproducible on fixed hardware;
support/compliance materials published.

## Workstreams (swarm backlog)

Each workstream is a self-contained task with disjoint write scope; dependent tasks start
only after prerequisite gates are green.

| ID | Workstream | Priority | Depends on | Primary outputs |
|---|---|---|---|---|
| W1 | CI verification gates + asset/doc inventory | P0 | — | `.github/workflows/nightly.yml`, `scripts/ci/*`, gap report |
| W2 | Crash supervisor + systemd/ops packaging | P0 | — | `deploy/systemd/*`, `deploy/supervisor/*`, ops runbook |
| W3 | Backup/restore/PITR drills + runbooks | P0 | — | `scripts/ops/*`, `docs/runbooks/backup-restore-pitr.md` |
| W4 | Security baseline and threat model | P0 | — | `SECURITY.md`, `docs/security/*`, `deploy/security/*`, `deny.toml` |
| W5 | Observability and alert baseline | P1 | W2 | `deploy/monitoring/*`, health check, docs |
| W6 | Replication/failover validation harness | P1 | W3 | replication test drill + runbook |
| W7 | Upgrade/format policy and migration tooling | P1 | W3 | format/version policy, drill scripts |
| W8 | Connection/memory soak harness | P1 | W1 | soak scripts, RSS/latency report |
| W9 | Columnar correctness hardening | P1 | W1 | DML/compaction tests and fixes |
| W10 | Extension/compatibility strategy ADR | P1 | — | decision record + capability matrix |
| W11 | Reproducible benchmark gate | P1 | W1 | benchmark harness + CI trend gate |
| W12 | Release engineering/supply chain | P2 | W4 | build/sign/SBOM workflow + docs |

## Swarm operating rules

- Workers run in isolated git worktrees off `main`; each task owns a disjoint file set.
- Each worker must run lightweight validation available on the machine (e.g. `bash -n`,
  `python -m py_compile`, YAML/TOML parse, doc link checks) and report exactly what was
  run; do not attempt full Rust workspace builds unless the task explicitly requires it.
- Every worker ends with a `worker_done` report: outcome, files changed, checks run,
  blockers, and suggested next task.
- Coordinator reviews each completed branch, fixes gaps, and merges in dependency order.

## Current status (after W1–W12)

Status as of 2026-12-22 after the W1–W12 branches merged on `main`. This is a
repository-artifact reconciliation, **not** a runtime verification pass: no Rust
build/test, live server, backup/restore/PITR/upgrade/replication/soak/benchmark/
columnar run, or release workflow execution was performed while updating this
section. "Delivered" means the named files exist in this checkout and were
reviewed; it is not evidence that a workflow lane, drill, or runtime path
passed. In particular, **pgrust-side replication, PITR, upgrade, soak,
columnar, and benchmark runtime paths remain NEEDS-VERIFICATION without built
binaries and recorded run evidence.**

Verified workstreams in this checkout are W1–W12 only. No W13+ follow-up
deliverables are merged/present here (list follow-ups only when verified).

### Goal status

**Live verification update (2026-12-22):** a macOS arm64 dev-profile build
(after W24 portability fixes) passed the live smoke harness (11 PASS / 0 FAIL /
2 SKIP), live pgrust logical replication/physical standby (`--no-promote`)
drills, live backup/restore and same-release logical upgrade drill, short
connection soak, and the full `pgrc_qa` suite (43 passed). Experimental pgrust
fault injection passed `kill9`, `page_corruption`, `wal_truncate`,
`wal_corruption` and skipped `checkpoint_interrupt`/ENOSPC/EIO/fsync (W129
later added experimental pgrust `checkpoint_interrupt` PASS via the test-only
`PGRUST_TEST_CHECKPOINT_HOLD` hook; ENOSPC/EIO later passed W44; `fsync`
remains SKIP). Linux and
release/full-feature builds, GitHub Actions execution, promotion/failover,
PITR, 5k Linux soak, cross-version upgrades, and privileged fault injection
remain open; see `docs/production/README.md` for the detailed live table.

**Further live verification (W30–W37):** restored upstream SQL regression
(`pg_regress`, 112 tests: 97 PASS / 15 FAIL after fixes and host-sleep
retraction) and isolation overlay runners; fixed `atanh(NaN)` and EXPLAIN
ANALYZE `(never executed)`; implemented pgrust psql `-a` and core `\pset`
(boolean regression passes with bundled psql). Real bugs remaining include
debug-build `leader_tls` FREE-touch ERROR (fixed W38), D1018 join lowerer
refusal (fixed W39), JSON stack-depth error mismatch (fixed W40), aggregate
parallel-combine semantics, and `sysviews` `Caller tuples` architectural
divergence. Apparent GIN/isolation "hangs" were traced to macOS host
maintenance sleep, not pgrust. Current SQL regression baseline after these
fixes: 98 PASS / 14 FAIL out of 112 tests.

**Backup/PITR live validation (W111):** extended `scripts/ops/pitr_drill.sh`
with an explicit gated pgrust restore target (`--target-flavor pgrust
--target-pg-bin DIR`, native default preserved) and added offline
`scripts/ops/test_pitr_drill.sh` (12 cases). One live Linux arm64 Docker
`postgres:18` drill on the W101 artifact validated experimental pgrust-source
-> pgrust-target self-restore to `--target-time now` and `--target-lsn`
(small heap table; fresh and reused base backup), the native default
regression, and corrupted-WAL/early-target failure behavior. Still
experimental, not production evidence: scale, concurrent writes, columnar/
PITR, archive-failure coverage, offsite/encryption, and CI wiring remain open;
see `docs/production/pitr-pgrust-live-results.md`.

**Backup/PITR repeatable harness mode (W116):** added the gated `self-pitr`
mode to `scripts/ci/live-pgrust-drills.sh` (default: gate exit 3 -> explicit
SKIP; `--experimental-pgrust-pitr` opt-in; SKIP with exact reason if official
PG18 `pg_basebackup`/`pg_verifybackup`/`psql` are absent) and extended
`scripts/ops/test_pitr_drill.sh` to 29 offline cases. One live Linux arm64
Docker `postgres:18` run on the W109 artifact (`7b966c5883`) passed the
experimental mode (fresh `--target-time now`, reused-basebackup
`--target-lsn`) and its expected-exit-1 negatives: missing WAL segment,
target-before-backup row-count mismatch, and failing `archive_command` wait
timeout. Gating/SKIP behavior verified live (gate and missing-tools runs
report `PASS_WITH_SKIPS`, never drill PASS). Mode is intentionally not wired
into `.github/workflows/live-smoke.yml` or PR gates; it remains experimental
tiny-table evidence, not production PITR: scale, concurrent writes, columnar/
PITR, fsync/power loss, archive retention/backlog/offsite/encryption,
x86_64/release, and scheduled CI drills remain open; see
`docs/production/pitr-pgrust-live-results.md`.

**Backup/PITR concurrent-writer and columnar scenarios (W119):** extended
`scripts/ops/pitr_drill.sh` with experimental `--concurrent-writer-sql`
(bounded background commit loop during fresh `pg_basebackup`) and
`--after-target-sql` options, and extended `live-pgrust-drills.sh --modes
self-pitr` with concurrent-writer-during-basebackup and small `pgrcolumnar`
DML/update/delete/flush/concat-compaction PITR scenarios plus 38 offline
`test_pitr_drill.sh` cases (was 29). One live Linux arm64 Docker `postgres:18`
run on the W109 artifact (`7b966c5883`) passed both new scenarios (writer
committed 35 rows during basebackup; recovered 39 pre-target rows with the
post-target row excluded; columnar table recovered 5 rows/sum 42.0 with
post-target row excluded and `pgrcolumnar` AM present), the existing
time-now/LSN/negatives, gate/dry-run checks, and 38/38 offline cases; no pgrust
Rust change was needed. Still experimental small-scale evidence, not production
PITR: larger scale, multiple DBs/schemas/tablespaces/extensions/large
objects/DDL/long transactions, columnar by-reference/`archive_parts`,
high-volume/concurrent columnar DML/compaction, fsync/power loss, archive
retention/backlog/offsite/encryption, x86_64/release, and scheduled CI drills
remain open; see `docs/production/pitr-pgrust-live-results.md`.

**Replication promotion/failover characterization (W125):** extended
`scripts/replication/physical_failover_drill.sh` to verify `data_checksums=on`
on primary/replica, record replica `pg_stat_wal_receiver` fields on success,
and verify the post-promotion timeline bump (`pg_walfile_name()` TLI `N` ->
`N+1`, report fields `timeline_bumped`/`primary_timeline`/`promoted_timeline`);
native behavior and the pgrust promotion gate (exit 3 by default) unchanged.
On a fresh Linux aarch64 `fast-profile` artifact (base `5ddf424028`, official
PG18.7 tools) the experimental pgrust promotion drill PASSed (`pg_promote`
true, `pg_is_in_recovery()=false`, timeline 1 -> 2, post-promote write/read,
matching row checksums, `data_checksums=on`), native reference PASSed, gated
default exited 3, and `--no-promote` PASSed; no Rust change was needed.
Bounded sustained/reconnect/stress passed (multi-segment payload + checkpoints,
replica clean restart, primary stop/restart reconnect, replica `SIGKILL`
standby crash recovery, fenced promotion, official `pg_checksums --check`
clean, promoted standalone restart preserving timeline 2). Manual TLS
verify-full + SCRAM streaming/promotion and an existing-primary passfile drill
(cleanup `0|0`, no secret leak) also PASSed. This remains experimental
disposable-cluster characterization, **not** production failover evidence:
HA fencing/split-brain, synchronous replication (W140 later live-validated
sync mode below), long-duration/high-load soak, x86_64/release, default-drill
TLS options, and CI wiring remain open; see
`docs/production/replication-live-results.md`.

| Goal | Delivered artifacts/evidence | Remaining exit-gate gaps (not green) |
|---|---|---|
| **G0 — Reproducible verification foundation** | `.github/workflows/nightly.yml`; `scripts/ci/verify-all.sh`; `scripts/check.sh`; `docs/production/verification-gaps.md`; `proofs/LEDGER-REPAIR-NOTES.md`; `scripts/ci/security_ratchet.py`; `scripts/ci/check_doc_paths.py`; `scripts/ci/native-pg18-drills.sh`; `.github/workflows/experimental-live-drills.yml` (W134); `scripts/ci/experimental_report.py`; W204 `scripts/ci/workspace-tests-full.sh`, `scripts/ci/sanitizers.sh`, `scripts/ci/live-drill-matrix.sh`, `scripts/ci/live-crash-fuzz-modes.sh`, `scripts/ci/test_workflow_matrix.py`, `docs/ci-matrix.md`. | Exit gate not met. `regress/isolation-overlay/` still has no runner (lane exits 78); full `proofs/run-suite.sh` tiers and `proofs/check-suite-names.py` not wired; crash-simulator/fuzzgen live modes remain explicit fail-closed GAPs (exit 78; live DUT / absent `scripts/sitediff-cell.sh`); W204 adds sharded full 943-member workspace check/test tooling (8-shard nightly job, `fuzzgen` excluded), a sanitizer/Miri wrapper (ASan/TSan/pagepool TSan, pinned Miri nightly; UBSan explicit GAP), and a linux/amd64+linux/arm64 x mode drill matrix with explicit upgrade/backup/soak live GAPs; all W204 additions are locally dry-run/unit/actionlint-validated only because hosted Actions remain disabled (HTTP 422), with no local full-workspace compile/sanitizer/live-matrix execution and no hosted run pass/fail artifacts recorded in this checkout; native PG18 reference drills run in `postgres:18`, and W134 wires experimental gated self-PITR/replication/HA drills in a separate weekly workflow plus offline PITR/replication self-tests into `script-dry-runs` (local validation only; hosted dispatch pending; live server backup/restore, logical subscriber, upgrade, soak, bench still not wired); headline perf claims unverified. |
**Automated TLS/SCRAM and gated split-brain/fencing characterization (W127):** added `--tls-scram` to `scripts/replication/physical_failover_drill.sh` (disposable self-signed cert with SAN `IP:127.0.0.1`, `hostssl` + `scram-sha-256` passfile mode 0600, `sslmode=verify-full`, `hostnossl` rejected, TLS verified on client/replica/walsender/post-promote; no secret in argv/logs/report; native behavior and pgrust promotion gate exit 3 preserved) and added gated `scripts/replication/ha_splitbrain_drill.sh` (live requires `--experimental-split-brain`, exit 3 otherwise; disposable native PG18 old primary + pgrust standby; promotes pgrust while old primary stays running/writable; records no fencing/split-brain resolution, timeline 1 vs 2 divergence with history, bounded RPO/RTO under small load with simulated replication gap, naive rejoin failure/rebuild requirement, rebuild from promoted pgrust via official `pg_basebackup`, and two-level native cascading standby) plus 13 offline cases in `scripts/replication/test_replication_drills.sh`. On the W125 Linux aarch64 artifact (official PG18.7) live runs PASSed: pgrust `--tls-scram --experimental-pgrust-promote` (TLSv1.3 everywhere, timeline 1 -> 2), gated default exit 3, native reference PASS, and split-brain/fencing PASS (old primary accepted diverged write id=1001, no automatic fencing/resolution; promoted timeline 2; naive rejoin failed with `End of WAL reached on timeline 1` / `new timeline 2 forked off ... before current recovery point`; RPO 20 rows/3048 bytes under injected gap; RTO ~126 ms; rebuilt native standby + cascade caught up; note native standby rebuilt from promoted pgrust must match `max_worker_processes=16` vs native default 8). No pgrust Rust bug was found and no Rust change was needed. Still experimental disposable-cluster characterization, **not** production failover/fencing: no quorum/STONITH/automatic failover/split-brain prevention, async RPO > 0 in that drill (W140 later live-validated sync mode below), one promo timeline chain only, pgrust cascading standby untested, no high-load/real-partition/soak, no release/x86_64 or CI wiring, and TLS rotation/mTLS/credential stores remain open; evidence outside repo under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w127-ha/`.

**Synchronous replication live validation (W140):** added
`scripts/replication/sync_replication_drill.sh` (`--check` + live report) and
6 offline tests (19 total in `test_replication_drills.sh`), covering
`synchronous_standby_names` syntax/range validation, `FIRST 1` priority
takeover, `ANY 1`/`ANY 2` quorum, `remote_apply` vs `on` with
`pg_wal_replay_pause()`, `SyncRep` wait/cancel warning, dead sync standby
blocking with no silent RPO>0 success, promotion preserving acked commits
(timeline bump, empty `pg_stat_replication`, clearing copied sync config on
the promoted node), and native PG18 primary -> pgrust synchronous standby.
Rust edits were stale-comment fixes in `xact`/`twophase`/`checkpointer`/
`walsender` plus re-arming syncrep's takeover log across reused walsender
threads with a unit test; no wait-queue/release/config safety bug was found.
Acked-commit RPO=0 under an active sync configuration was demonstrated on a
fresh Linux aarch64 disposable artifact; production HA/automatic failover/
fencing/quorum manager, high-load/soak, x86_64/release, TLS rotation, and CI
wiring remain open/NEEDS-VERIFICATION; evidence outside repo under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w140-syncrep/`.

**Backup/PITR extra-database/DDL and columnar by-reference scenarios (W126):** added experimental `--source-guc NAME=VALUE` to `scripts/ops/pitr_drill.sh` (requires `--experimental-pgrust`, applied to source psql sessions only, dry-run/validation covered) and extended `live-pgrust-drills.sh --modes self-pitr` with (a) an extra database/schema/sequence plus concurrent DDL during fresh basebackup and post-backup DDL/data, and (b) `pgrcolumnar` by-reference `pgrc_archive_parts` PITR via `pgrust.pgrc_parts_in_wal=reference`/`pgrust.pgrc_archive_parts=on`/`pgrust.pgrc_ref_min_bytes=1` with 6 archived `.pgrc` parts and a missing-archive-part negative; `test_pitr_drill.sh` now has 44 offline cases. One live Linux arm64 Docker `postgres:18` run on the W109 artifact (`7b966c5883`) passed the full `self-pitr` suite (88 concurrent DDL/insert iterations during basebackup, 92 pre-target rows recovered with post-target excluded, both added columns and monotonic sequence state; by-reference columnar recovered 3 rows/sum 6.0 from archived parts; missing `.pgrc` failed loudly with exit 1), gate/dry-run checks, and 44/44 offline cases; no pgrust Rust change was needed. Still experimental small-scale evidence, not production PITR: extensions/tablespaces, large objects, long transactions, WALGEN/corrupted-part generation negatives, multiple promotions/timeline history, high-volume/concurrent columnar DML/compaction, fsync/power loss, archive retention/backlog/offsite/encryption, x86_64/release, and scheduled CI drills remain open; see `docs/production/pitr-pgrust-live-results.md`.

**Backup/PITR multi-promotion timeline history and archive-corruption negatives (W141):** extended experimental `--source-guc`-era `scripts/ops/pitr_drill.sh` with `--target-timeline latest|N`, `--expect-timeline N` (verifies promoted timeline and recovered history file(s)), experimental `--after-promote-sql SQL`, and experimental `--promote-archive DIR` (promoted disposable target runs `archive_mode=on`, archives its timeline history + new-timeline WAL, waits for history/segments, logs `captured promote target lsn`, and reports `promoted_lsn`/`timeline` in `PITR_DRILL_OK`). Extended `live-pgrust-drills.sh --modes self-pitr` with timeline-history 1 -> 2 -> 3 from the same timeline-1 base backup plus corrupted `.pgrc` archive-part bytes, truncated WAL segment, garbage WAL segment, and missing-timeline-history negatives; `test_pitr_drill.sh` now has 58 cases (was 44). One live Linux arm64 Docker `postgres:18` run on the W109 artifact (`7b966c5883`, `postgres` SHA-256 `5cf8d182...`) passed the full self-pitr suite (4 PASS / 0 FAIL / 0 SKIP, 43 s), gate (`PASS_WITH_SKIPS`, 3/0/1), dry-run (`DRY_RUN`), and 58/58 offline cases: timeline-1 backup recovered to timeline 2 with row 4 written post-promotion and `00000002.history` + timeline-2 WAL archived (`promoted_lsn=0/15012AF8`), then restored from the same base backup via merged archive to timeline 3 with 4 rows and both history files; all corruption negatives exited 1 with wrong-size/invalid-magic/does-not-hold/corrupted-part/missing-timeline errors. No pgrust Rust fix was needed. Still experimental small-scale evidence, not production PITR: extensions/tablespaces, large objects, long-running transactions, WALGEN-stamp missing-generation negative, high-volume/MVCC/columnar workloads, fsync/power loss, archive retention/offsite/encryption, x86_64/release, and scheduled CI drills remain open; see `docs/production/pitr-pgrust-live-results.md`.

| **G1 — Data safety and crash recovery** | W2 `deploy/systemd/*`, `deploy/supervisor/pgrust-supervisor.sh`, `docs/runbooks/operations.md`; W3 `scripts/ops/backup_logical.sh`, `scripts/ops/restore_drill.sh`, `scripts/ops/pitr_drill.sh`, `scripts/ops/test_pitr_drill.sh`, `scripts/ci/live-pgrust-drills.sh` (W116 `self-pitr`), `docs/runbooks/backup-restore-pitr.md`, `docs/production/pitr-pgrust-live-results.md`; W7 `docs/architecture/format-and-upgrade-policy.md`, `scripts/ops/preflight_upgrade.sh`, `scripts/ops/logical_upgrade.sh`, `docs/runbooks/upgrade.md`. | Exit gate not met. No injected failure matrix results (`kill -9`, torn pages, power loss, WAL corruption, ENOSPC/EIO/fsync failure, checkpoint interruption); no scheduled/recorded restore/PITR drill RTO/RPO cadence in checkout; W179 adds optional streaming OpenSSL encrypted logical backups (`.dump.enc`, no plaintext written), verified `--offsite-dir` replication/manifest, local+offsite retention and encrypted restore validation (39 offline cases + one native PG18 live roundtrip/retention/8 negatives), while external/immutable offsite transport, scheduled RTO/RPO cadence, HSM/KMS key rotation, and WAL archive encryption/offsite remain open (W203 adds operator-command KMS-envelope encryption/rekey, local immutable 0444 offsite mode with manifest verification, and readonly-aware cadence; W210 adds passphrase-encrypted WAL archive push/fetch/verify with verified local immutable 0444 offsite delivery and working PITR restore_command, while external KMS/HSM/cloud WORM, AEAD, automatic WAL-archive key rotation, archive retention/transport scheduling and basebackup/globals encryption/offsite remain open; W214 adds encrypted basebackup + verified local immutable 0444 offsite + stream-decrypting safe-tar restore (`basebackup_crypt.sh`, 243 offline cases + native PG18 encrypted basebackup/WAL PITR live run), while passphrase-only AEAD/KMS/key-rotation, cloud WORM/remote transport, tablespace layouts, globals encryption, and cadence integration remain open; W219 live-validated encrypted WAL archive + encrypted basebackup + PITR on a pgrust 0.4 source including by-reference `.pgrc` archive parts, official PG18 basebackup/verifybackup, T1/T2 pgrust target recovery/timeline 2/pg_checksums, and 18 fail-closed negatives, while pgrust self-PITR gating/`production_supported=false`, scale/x86_64/hosted CI, AEAD/KMS/key rotation, and cloud WORM/remote transport remain open; W222 adds scheduled/recorded `pitr_encrypted_cadence.sh` + `deploy/backup/pgrust-pitr-encrypted-verify.service` and `deploy/backup/pgrust-pitr-encrypted-verify.timer` wrapping W210/W214 encrypted verify/restore/fetch with manifest age/RPO limits, separate immutable-style basebackup/WAL offsites, marker/row/checksum/SQL/timeline assertions, wall-clock RTO cleanup, mode-0600 JSON/Markdown reports and append-only JSONL history: 209 offline cases + native PG18.7 encrypted T1/T2 PITR live (RTO 2s each, 10 fail-closed negatives, secret sweep), while native-PG18-only scope, pgrust-source cadence gating, passphrase-only no-AEAD/KMS/rotation, local 0444 not cloud WORM, and timer firing remain open; W226 adds encrypt-then-MAC HMAC-SHA256 over ciphertext + authenticated metadata for logical `.meta` (including KMS-envelope/rekey), WAL/basebackup manifests and immutable manifests v2 with constant-time verification on restore/fetch/verify/cadence paths, legacy v1/unauthenticated refusal, 45/73/146/267/209/50 offline suites and native PG18.7 live PASS + 24 fail-closed negatives while no-AEAD/GCM, shared-passphrase/DEK MAC key without separate KMS/HSM MAC key/rotation, local 0444 not cloud WORM, and prior gaps remain open; W230 adds optional independent MAC key file / operator KMS/HSM MAC-key unwrap hook with domain-separated v3 construction, authenticated `mac_key_source`/`mac_key_id` metadata and v3 WAL/basebackup/immutable/logical manifests while preserving derived-v2 compatibility, 70/89/175/308/323/61 offline suites and native PG18.7 live PASS + 20 fail-closed negatives, while AES-256-CBC/PBKDF2 no-AEAD/GCM, operator-supplied key/hook (no built-in external KMS/HSM client), no automatic rotation, local 0444 not cloud WORM, and prior gaps remain open); W43 pgrust cross-check and W111 experimental pgrust-source -> pgrust-target self-restore (single Linux artifact/small table, time/LSN, gated) PASS, and W116 adds a repeatable gated `self-pitr` harness mode with 29 offline cases plus live PASS on a Linux artifact for missing-segment/archive-failure/early-target negatives, and W119 extends it with concurrent-writer-during-basebackup and small `pgrcolumnar` DML/flush/compaction PITR scenarios plus 38 offline cases (live PASS on the W109 artifact; no Rust fix needed), and W126 adds `--source-guc` plus extra-database/schema/sequence + concurrent/post-backup DDL and `pgrcolumnar` by-reference `pgrc_archive_parts` PITR with missing-archive-part negative (44 offline cases), and W141 adds multi-promotion timeline history 1->2->3 plus corrupted `.pgrc` part, truncated/garbage WAL-segment, and missing-timeline-history negatives (58 offline cases; live PASS on the W109 artifact; no Rust fix needed), and W143 adds SQL-only extension/large-object/long-transaction/tablespace scenarios (71 offline cases), and W146 adds library-backed extension PITR (`pgcrypto`/`hstore`/`uuid-ossp`, `--verify-extension`, `--require-library-extensions`) on a fresh `main_main/full` artifact (79 offline cases; WALGEN missing-generation check found unwired and later wired/live-validated by W149); W153 reran full-feature extension PITR with `--require-library-extensions` on a fresh current W149+ (WALGEN) `main_main/full` artifact (PASS 4/0/0 53 s; gate `PASS_WITH_SKIPS`; dry-run; smoke 11/0/0; 79/79 offline; no Rust fix) and wired the experimental workflow to build/use that full-feature artifact with fail-closed report validation, but these are not production PITR evidence and still need larger scale/other extensions (including `shared_preload_libraries`)/multiple tablespaces/multi-GB LOs/WALGEN hot-standby-or-scale/fsync/offsite validation; W134 adds the experimental weekly self-PITR workflow and wires the 79 offline cases into `script-dry-runs` (W153 full-feature/`--require-library-extensions` local validation PASS; hosted run blocked by Actions disabled, not production evidence); W173 live-validated real v0.3.1 -> v0.4 cross-version logical upgrade/columnar/swap/rollback and W174/W177 live-validated native PG18.7 <-> pgrust 0.4 logical migration on local Linux arm64 Docker (preflight native source online/offline read-only manifest, UTF8 multiple DBs/types/LOs/extensions/roles, non-UTF8 refusal, columnar fail-closed + explicit heap conversion, W177 `--globals --metadata` roles/DB/object metadata fidelity and tablespace/slot/subscription fail-closed guards); production cutover/globals/tablespaces/large-scale/x86_64/hosted CI remain unrun; pgrust-side upgrade production runtime **NEEDS-VERIFICATION**; no native `pg_dump`/`pg_restore`/`pg_basebackup`/`pg_verifybackup`/`pg_upgrade`/`pg_ctl`/`pg_rewind`/`pg_checksums` in release artifacts. |
| **G2 — Operations, security, and packaging baseline** | W2 deployment/systemd/supervisor/ops runbook; W4 `SECURITY.md`, `deny.toml`, `docs/security/threat-model.md`, `docs/security/hardening.md`, `deploy/security/pg_hba.conf.template`, `deploy/security/postgresql.hardening.conf`; W5 `deploy/monitoring/healthcheck.sh`, `deploy/monitoring/alerts.yml`, `deploy/monitoring/queries.sql`, `docs/runbooks/observability.md`; W12 `docs/release/process.md`, `docs/release/supply-chain.md`, `.github/workflows/release.yml`, `scripts/release/build_release.sh`, `RELEASE_CHECKLIST.md`. | Exit gate not met. W180 adds the first recorded clean-host systemd/supervisor/hardening live drill on Ubuntu 24.04 arm64 with real systemd 255 PID 1 on the current 0.4-beta arm64 artifact (commit f1f6ea6c2e, tarball SHA-256 97b6218d...825ae): root-owned read-only release/docs, postgres-owned 0700 PGDATA, root execution refusal, deploy/security hardening templates live with TLSv1.3+SCRAM-SHA-256 and plaintext/wrong-password rejection, healthcheck healthy, 37/37 supervisor live checks (SIGKILL crash JSON/JSONL backoff 1/2/2, budget exit 1, data recovery, stale/duplicate PID handling, timeout subtree SIGKILL, no secret leak), real systemd reload/kill-9 restart/StartLimit/reset-failed/clean stop, plus fixed duplicate-PID clobber and stop-timeout orphan/timer-leak bugs. Still single local arm64 container: real host/VM boot, OOM/cgroup memory pressure, power loss/fsync, core dump/systemd-coredump, multi-node HA/fencing, native extension isolation, x86_64 and hosted CI remain open. Originally healthcheck/observability source/catalog-inspected in W5, W58/W101/W178 added local Linux Docker live validation: W178 disposable drill passed default `pgrust.instance_aux=off` (closed port), mTLS native `GET /metrics`/`/v1/status` (26 gauges) with auth/plaintext/POST rejection, live workload/healthcheck 0/2/watcher, exporter+Prometheus 3.17.0 scrapes/queries (26 native + 10 SQL names, 6+6 scrapes over 10 s, 0 alerts), 39 rules loaded and promtool unit-tested (40 cases), and `up==0`/pending `PgrustInstanceDown`; healthcheck wrapper-PID selection fixed with test. Alerts still require operator-deployed external `postgres_exporter`/`node_exporter` textfile/log pipeline at runtime (no always-on built-in SQL exporter/`/metrics`, optional off-by-default mTLS `instance_aux` only; watcher textfile not scraped through real `node_exporter` in drill); `deny.toml` exists but online `cargo deny`/`cargo audit` baseline not run and release workflow not exercised here; `SECURITY.md` repo/contact placeholders remain; no external audit; signing/notarization/SBOM/provenance/Docker publish TODOs. |
| **G3 — Replication, connection scale, and columnar productionization** | W6 `scripts/replication/preflight.sh`, `scripts/replication/logical_drill.sh`, `scripts/replication/physical_failover_drill.sh`, `scripts/replication/ha_splitbrain_drill.sh`, `scripts/replication/sync_replication_drill.sh`, `scripts/replication/test_replication_drills.sh`, `docs/runbooks/replication-failover.md`; W25/W125/W127/W140 `docs/production/replication-live-results.md`; W8 `scripts/soak/connection_soak.sh`, `scripts/soak/soak_report.py`, `docs/production/soak-and-connection-testing.md`; W9 `docs/production/columnar-readiness.md`, `docs/production/columnar-test-plan.md`, `crates/backend/access/pgrcolumnar/pgrc_qa/tests/dml_compaction.rs`. | Exit gate not met. W25/W125 recorded live pgrust logical subscriber, physical streaming standby, and experimental disposable Linux promotion (`pg_promote`, timeline bump, post-promote writes, checksums, bounded reconnect/stress, manual TLS/SCRAM) results; W127 added automated `--tls-scram` drill options and gated split-brain/fencing characterization (unfenced old primary writable, timeline 1 vs 2 divergence, naive rejoin fails/rebuild from promoted pgrust + native cascade, bounded injected-gap RPO 20 rows/3048 B and RTO ~126 ms; evidence outside repo), W140 live-validated synchronous replication (`FIRST`/`ANY` priority/quorum, `on`/`remote_write`/`remote_apply` with replay pause, `SyncRep` wait/cancel, dead standby blocking, acked-commit RPO=0 across promotion and sync-config reset, native PG18 primary -> pgrust sync standby) via new `sync_replication_drill.sh` and 19 offline replication tests, W145 added bounded soak CI lane (`soak-ci.yml`, local Docker 5m 1k+64 PASS, hosted pending; not 24-72h replacement); W142 added sync `--tls-scram`/2PC SyncRep waits/dead-standby boundary/bounded high-load (100 commits) and wired `sync-rep` into the experimental workflow (23 offline tests; trust + TLS live PASS; hosted pending), W148 added bounded sustained soak (`--soak-seconds` 30 default, p50/p95/p99, pause/restart faults, statement_timeout C-semantics probe) and cross-flavor pgrust primary -> official PG18.7 synchronous standby (`--replica-flavor native`) live PASS (trust/TLS/native; 30 offline tests; no Rust change/bug found; hosted pending), and W134 wires the offline tests into `script-dry-runs` plus TLS/SCRAM promotion and split-brain drills into the experimental weekly `experimental-live-drills` workflow (local validation PASS; hosted run pending), but pgrust promotion/failover remains gated/experimental and **not** production-supported; W163 adds experimental single-host quorum+fencing coordinator characterization (`ha_quorum_drill.sh` + `quorum_witness.pl`, 75 offline tests, 13 Python report tests; host simulation only, not production HA/fencing/consensus); W167 adds gated real kernel netns/veth/`tc netem`/`iptables` DROP network-partition drill (`network_partition_drill.sh` + digest-pinned tools Dockerfile + `experimental_report.py netns-partition`, 86 offline tests, 10 Python report tests; live PASS single-host namespaces in privileged disposable container, latency/netem/blocked SyncRep/reconnect/checksums verified; single-host namespaces only, not multi-host/auto-failover); W170 adds gated experimental single-host automatic failover state machine characterization (`ha_auto_failover_drill.sh` + `experimental_report.py ha-auto-failover`, 17 Python report tests, 97 offline host/96 container; localhost witnesses + local process-stop fencing only, positive AUTO fence/promote and NO_MAJORITY/STALE_EPOCH/FENCE_UNCONFIRMED refusals, live PASS in postgres:18, not production HA/consensus/STONITH); W181 adds gated experimental multi-container single-Docker-host HA/quorum/container-stop fencing drill (`ha_multicontainer_drill.sh` + `ha_multicontainer_node.sh`, isolated bridge network, separate containers/PID/network namespaces for pgrust primary/standby, 3 Perl TCP witness containers with persistent volumes and coordinator; real container network-disconnect failure, bounded probe, local-only/unacked SyncRep timeout, epoch 2 majority, container_stop fence confirmed before pg_promote, timeline 1->2, client retry, rebuild/rejoin via official pg_basebackup+pg_verifybackup, NO_MAJORITY/STALE_EPOCH/FENCE_UNCONFIRMED refusals, `experimental_report.py ha-multicontainer` + 15 Python report tests + 107 offline tests; live PASS on W168 arm64 artifact; single Docker host/local daemon only, not multi-host/STONITH/production consensus/HA); W193 incorporates the W186 SyncRep timeout/cancel C-contract matrix as a repeatable multi-container HA drill stage (`syncrep_timeout_semantics`: standby partition, normal commit statement_timeout ignored, `COMMIT PREPARED` 500ms + `5x` 8000-savepoint 1ms warning+local prompt completion, cancel/terminate/disconnect, pre/post-resume rows/checksums/no silent ack, fail-closed strict `syncrep_timeout` report block; 17 Python report tests + 114 offline tests; live full drill PASS 32s on W186 arm64 artifact; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w193-syncrep-timeout-drill/`); W206 adds operator-supplied external fencing hook (`--fencing-command`/`--fencing-timeout`, safe env identifiers, fail-closed FENCE_UNCONFIRMED, bounded redacted evidence) and bounded failure-detector (`--probe-interval-ms`/`--failure-threshold`/`--promote-timeout-ms`) + report-only/enforce-fail RTO/RPO SLA fields to the experimental multi-container drill (`experimental_report.py` validator optional-schema backward compatible; 24 Python + 122 offline tests; live external positive + exit-1/timeout FENCE_UNCONFIRMED negatives + default container_stop regression + enforce-SLA fail-closed on W186 arm64 artifact; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w206-ha-fencing-sla/`; still single-Docker-host experimental, no built-in IPMI/cloud STONITH provider, no consensus implementation, no multi-host/SLA validation); W220 brings the same optional external fencing hook (safe `PGRUST_FENCE_*` env, fail-closed `FENCE_UNCONFIRMED`, bounded redacted evidence) and failure-detector/RTO/RPO/SLA reporting (`--sla-rto-ms`/`--sla-rpo-rows`/`--enforce-sla`) to the experimental `ha_auto_failover_drill.sh` and `ha_quorum_drill.sh` (quorum also adds explicit negative fence-unconfirmed refusal; validators keep legacy reports valid; 67 Python report tests total: quorum 20/auto 23/multicontainer 24; 136 offline tests; live 8/8 runs on W186 arm64 artifact: external exit-1/timeout negatives, default local process-stop/manual-SIGSTOP regressions with report-only SLA FAIL accepted, enforce-SLA exit 1/validator refuse; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w220-ha-fencing-parity/`; still single-host experimental, external hook integration seam only, no multi-host/STONITH/provider/consensus/production SLA); production HA fencing/quorum manager/automatic failover, production synchronous HA (bounded soak only; no long-duration soak/x86_64), multi-host network/high-load RPO/RTO, long-duration/24–72h soak and 5k Linux validation, release/x86_64 hosted CI evidence, advanced logical features/columnar replication remain open; W8 harness not CI-wired; ~3 MB/conn (macOS) / ~6 MB/conn (Linux D4) vs ≤1 MB target and RSS-creep marker unresolved; W9 new tests not built/run (cargo offline resolution failed; rustfmt only); columnar runtime/SQL/concurrency/Parquet/backup/PITR/replication/compaction paths **NEEDS-VERIFICATION**; W215 enabled single-plain-target columnar `MERGE` and `ON CONFLICT DO NOTHING` with Rust tests and a live arm64 Docker SQL differential against official PG18 heap, while `ON CONFLICT DO UPDATE`/arbiter forms and routed/partitioned/trigger/merged-index shapes remain refused/unclaimed. |
| **G4 — Ecosystem, upgrades, and productization** | W10 `docs/architecture/extension-and-compatibility-adr.md`, `docs/compatibility-matrix.md`, `docs/production/ecosystem-gap-analysis.md`; W7 format/upgrade policy + tools/runbook; W11 `scripts/bench/reproducible_bench.sh`, `benchmarks/queries/*`, `benchmarks/README.md`, `docs/production/performance-gates.md`; W189 `scripts/bench/bench_gate.sh` + `bench_runner.sh` + `bench_gate_report.py`, golden expected results/checksums, local Observed reference baseline `benchmarks/baselines/linux-arm64-smoke.json`, 76 offline tests, gated/manual `.github/workflows/performance-bench.yml`; W12 release docs/scripts/workflow/checklist/`CHANGELOG.md`. | Exit gate not met. W10 ADR Option B still Proposed pending ratification; Phase 1 bundled-extension catalog not built; W26 same-release pgrust 0.4 logical round-trip, W173 real v0.3.1→v0.4 logical upgrade/direct-start/columnar/swap/rollback drill (`docs/production/upgrade-live-results.md`), and W174/W177 native PG18.7 <-> pgrust 0.4 logical migration live drills recorded including `--globals --metadata` fidelity and tablespace/slot/subscription refusals (local macOS/Linux arm64 Docker); production cutover, TLS/role-password login, automated tablespace/slot/subscription migration, large scale and hosted CI still open); W189 adds a real bounded local Docker benchmark gate (digest-pinned `postgres:18`, `--user postgres`, `--network none`, no ports, 8 golden-checksummed synthetic queries on `pgrcolumnar` + heap + pgbench scale 1), deterministic report/Markdown/raw logs, fail-closed tamper/error/baseline checks, report-only-by-default noise-aware comparator, and two local live runs (W168 arm64 artifact `f1f6ea6c2e` tarball `97b6218d...`; Run 1 pass, Run 2 shared-host noisy with 35 noisy skips + 8 report-only regressions, enforce replay exit 1) recorded in `docs/production/benchmark-baseline-results.md`; README ClickBench/ClickHouse/PGO claims remain **unverified** and benchmark runtime path only locally smoke-verified on arm64 (production SLA, dedicated pinned runner, calibrated rolling baselines, x86_64 baseline, hosted workflow execution, full ClickBench/TPC/ClickHouse/PGO reproduction remain **NEEDS-VERIFICATION**); no SBOM, macOS Developer ID signing/notarization, provenance attestations, pinned `cargo-audit`, Docker publish automation, or verified glibc floor; no support/LTS policy; no external security audit. |

### Workstream status

| ID | Delivered artifacts/evidence | Remaining gaps / follow-ups |
|---|---|---|
| **W1** | `.github/workflows/nightly.yml`, `scripts/ci/verify-all.sh`, `docs/production/verification-gaps.md` | Static/offline lanes only; keep known gaps as non-green warnings until isolation runner, proof ledger, full proofs, live modes, broader tests/sanitizers land. |
| **W2** | `deploy/systemd/pgrust.service`, `deploy/systemd/pgrust.env.example`, `deploy/supervisor/pgrust-supervisor.sh`, `scripts/ops/supervisor_live_drill.sh`, `scripts/ops/test_supervisor_live_drill.sh`, `docs/runbooks/operations.md` | Scripts/docs present; W180 live drill recorded in `docs/runbooks/operations.md` §13: clean-host permissions/root refusal/hardening TLS+SCRAM live, 37/37 supervisor checks (SIGKILL crash artifacts/backoff 1-2-2/budget exit 1/data recovery, stale+duplicate PID, timeout subtree SIGKILL, secret scan), real systemd 255 verify/security 4.1 OK/reload/kill-9 restart/StartLimit reset/stop; 20 offline stub tests wired into `script-dry-runs`; duplicate PID clobber and stop-timeout descendant/timer-sleep bugs fixed. Remaining: real host/VM, OOM/cgroup pressure, power loss, core dump/systemd-coredump, multi-node HA/fencing, native extension isolation, x86_64/hosted CI. |
| **W3** | `scripts/ops/backup_logical.sh`, `scripts/ops/restore_drill.sh`, `scripts/ops/pitr_drill.sh`, `scripts/ops/test_pitr_drill.sh`, `scripts/ci/live-pgrust-drills.sh`, `docs/runbooks/backup-restore-pitr.md`, `docs/production/pitr-pgrust-live-results.md` | Requires official PG18 client tools; W43/W111 live restore/PITR results are recorded but single-experiment/offline only; W111 experimental pgrust-source -> pgrust-target self-restore PASS on one Linux arm64 artifact/small table; W116 `self-pitr` live harness mode PASS incl missing-segment/archive-failure/early-target negatives and 29 offline cases; W119 concurrent-writer-during-basebackup + small `pgrcolumnar` DML/flush/compaction PITR scenarios PASS on W109 artifact with 38 offline cases; W126 extra-database/DDL/sequence and `pgrcolumnar` by-reference `pgrc_archive_parts` PITR + missing-archive-part negative PASS on W109 artifact with 44 offline cases; W141 multi-promotion timeline history 1->2->3 plus corrupted archive-part, truncated/garbage WAL-segment, and missing-timeline-history negatives PASS on the W109 artifact with 58 offline cases; W143 SQL-only extension `intagg`/large-object/long-transaction/relocated-tablespace scenarios PASS on a fresh default-feature artifact (71 offline cases); W146 library-backed `pgcrypto`/`hstore`/`uuid-ossp` extension PITR plus `--verify-extension`/`--require-library-extensions` PASS on a fresh `main_main/full` artifact (79 offline cases; WALGEN missing-generation mechanism found unwired, then wired/live-validated by W149), and W149 WALGEN publish/loader wiring live PASS on a fresh fast-profile artifact (10 `TABLE_DIR_GEN` records, preserve/rebuild, 4 typed negatives, normal harness 5/0/0 85s), and W153 full-feature extension PITR (`--require-library-extensions`) PASS on a fresh current W149+ (WALGEN) `main_main/full` artifact (4/0/0 53 s, gate PASS_WITH_SKIPS, dry-run, smoke 11/0/0, 79/79 offline; WALGEN stamps present and columnar PITR recovered them) with the experimental workflow now building full features and requiring library extensions (not production evidence; hosted Actions execution blocked by Actions disabled, no scheduled cadence); pgrust PITR/basebackup remains gated/experimental and larger scale/other extensions/multiple tablespaces/multi-GB LOs/WALGEN hot-standby-scale/fsync/offsite **NEEDS-VERIFICATION**. |
| **W179** | `scripts/ops/backup_logical.sh` encryption/offsite/retention; `scripts/ops/restore_drill.sh` encrypted restore; `scripts/ops/test_backup_encryption.sh`; `docs/runbooks/backup-restore-pitr.md` | 39/39 offline cases wired into `script-dry-runs`; one native PG18 live roundtrip/offsite/retention/restore + 8 negatives PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w179-backup/`); scheduled RTO/RPO cadence, external/immutable offsite transport, HSM/KMS/key rotation/AEAD, WAL archive encryption/offsite remain **NEEDS-VERIFICATION** |
| **W203** | `scripts/ops/backup_logical.sh` KMS-envelope + immutable offsite (`--offsite-immutable`, `--offsite-verify-immutable`, `--offsite-chattr`); `scripts/ops/restore_drill.sh` KMS unwrap; `scripts/ops/rekey_backup_envelope.sh`; `scripts/ops/backup_cadence.sh` readonly/KMS metadata; `scripts/ops/test_backup_immutable_kms.sh`; `deploy/backup/pgrust-backup.env.example`; `docs/runbooks/backup-restore-pitr.md` | 68/68 new offline cases (+ existing 39 encryption and 49 cadence regressions PASS), bash -n/shellcheck clean; native PG18 `postgres:18 --network none` live backup KMS-envelope+immutable offsite (0444 + manifest), verify-immutable, cadence verify-only, restore from immutable offsite with separately provided unwrap command, rekey key1->key2 + restore, 12 fail-closed negatives + chattr warning PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w203-backup-immutable-kms/`); local 0444/chattr is not cloud object-lock/WORM, KMS is an operator-command hook (no built-in external KMS/HSM client/AEAD), rekey only local `.meta` (refuses immutable manifest), scheduled cadence unchanged, WAL/basebackup/globals encryption/offsite remain **NEEDS-VERIFICATION** |
| **W210** | `scripts/ops/wal_archive_crypt.sh` encrypted WAL archive (`push`/`fetch`/`verify`/`--verify-archive`, passphrase AES-256-CBC/PBKDF2, manifest `pgrust-wal-archive-manifest-v1`, optional `--offsite-dir`/`--offsite-immutable` 0444 + append-only `pgrust-wal-archive-immutable-manifest-v1`, `--offsite-chattr`, `--check`/`--dry-run`); `scripts/ops/test_wal_archive_crypt.sh`; `docs/runbooks/backup-restore-pitr.md` §5.1.1/§9 | 124/124 offline cases PASS, bash -n/shellcheck clean; native PG18.7 `postgres:18 --network none` non-root arm64 live run: archive_command + restore_command on source with 5 encrypted archive/offsite objects (offsite 0444 + append-only manifest), verify PASS, two target-time PITR restores (expected marker rows/absence, promoted timeline 2, checkpoint), wrong-passphrase/corrupt/missing restore + verify/fetch negatives and offsite-writable verify refusal PASS, no secret in logs (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w210-wal-archive-crypt/`); passphrase-only (no KMS/HSM hook/AEAD/automatic WAL-archive key rotation), local 0444/append-only is not cloud WORM/remote transport, retention/transport/scheduled timer firing open; no pgrust Rust change |
| **W214** | `scripts/ops/basebackup_crypt.sh` encrypted basebackup (`backup`/`restore`/`verify`/`--verify-backup`, passphrase AES-256-CBC/PBKDF2, `pgrust-basebackup-manifest-v1`, optional verified `--offsite-dir`/`--offsite-immutable` 0444 + append-only `pgrust-basebackup-immutable-manifest-v1`, `--offsite-chattr` honest fallback, `--check`/`--dry-run`, safe stream-decrypting restore with `pg_verifybackup` before atomic target publish, failed restore leaves target absent, offsite fallback, tablespace symlink/unsafe tar refusal); `scripts/ops/test_basebackup_crypt.sh`; `docs/runbooks/backup-restore-pitr.md` §5.1.2/§9 | 243/243 offline cases PASS, bash -n/shellcheck clean; native PG18.7 `postgres:18 --network none` non-root arm64 live run: encrypted 24.66 MB basebackup + 0444 immutable offsite + no plaintext temp/ciphertext readable markers, verify PASS, restore + explicit `pg_verifybackup` PASS, two encrypted-WAL PITR restores via W210 `restore_command` (local and immutable-offsite fallback; marker inclusion/exclusion, promoted timeline 2, checkpoint), wrong-passphrase/corrupt/missing/tampered/writable-immutable negatives with failed restore targets absent, secret sweep PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w214-encrypted-basebackup/`); passphrase-only (no AEAD/MAC manifest-plaintext authentication, no KMS/HSM hook or automatic key rotation), local 0444/append-only/chattr is not cloud WORM/remote transport, retention/scheduling/offsite transport operator-managed, tablespace symlink layouts rejected, globals not included, `pitr_drill.sh`/`pitr_cadence.sh`/`backup_cadence.sh`/verify-all not modified to wire encrypted basebackup; no pgrust Rust change |
| **W219** | `scripts/ops/wal_archive_crypt.sh` pgrust `.pgrc` by-reference archived-part filename support; `scripts/ops/test_wal_archive_crypt.sh`; `scripts/ops/test_basebackup_crypt.sh` pgrust-flavored fixture; `docs/runbooks/backup-restore-pitr.md` §5.1.2 pgrust-source notes; `docs/production/pitr-pgrust-live-results.md` W219 | 134/134 WAL + 254/254 basebackup offline cases PASS, bash -n/shellcheck 0.12.0 clean; `postgres:18 --network none` arm64 live run on W199 pgrust 0.4-beta source (by-reference `pgrc_archive_parts=on`) validated encrypted WAL archive (27 entries: 4 segments + 1 `.backup` + 22 `.pgrc`, offsite 0444 + immutable manifest, verify PASS), encrypted 24.85 MB basebackup + 0444 immutable offsite/no plaintext/verify PASS, local + immutable-offsite restore explicit `pg_verifybackup` PASS, PITR T1/T2 pgrust target (markers/4000-5000 columnar rows/MD5/pgrust AM, promoted timeline 2, post-promote CHECKPOINT, stopped `pg_checksums --check` PASS), 18 fail-closed negatives (wrong passphrase/corrupt/missing/tampered/writable-immutable basebackup+WAL, real pgrust wrong-WAL recovery no promotion; failed targets absent), secret sweep PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w219-pgrust-encrypted-pitr/`); small-scale arm64 experimental evidence only (native PG18 remains production path, pgrust self-PITR gate `production_supported=false` unchanged), passphrase-only AES-CBC/PBKDF2 no AEAD/KMS/rotation, local 0444/append-only not cloud WORM/remote transport, no x86_64/hosted CI/scale/RTO-RPO/cadence wiring; no pgrust Rust change |
| **W180** | `deploy/supervisor/pgrust-supervisor.sh` (PID guard + descendant/timeout kill fixes), `scripts/ops/supervisor_live_drill.sh`, `scripts/ops/test_supervisor_live_drill.sh`, `docs/runbooks/operations.md` §13, `docs/production/{supervisor-live-results,systemd-live-results}.md` | Clean-host validation + 37/37 supervisor live checks + real systemd 255 PID1 lifecycle on 0.4-beta arm64 artifact PASS; 20 offline tests wired into `script-dry-runs`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w180-supervisor/`; single local container, no real host/VM/OOM/power-loss/HA/fencing/extension-isolation/x86_64/hosted CI |
| **W184** | `deploy/systemd/pgrust.service` (`OOMPolicy=continue`), `scripts/ops/oom_coredump_drill.sh`, `scripts/ops/test_oom_coredump_drill.sh`, `docs/runbooks/operations.md` §3/§7/§14, `docs/production/{supervisor-live-results,systemd-live-results,GOALS,README,verification-gaps}.md` | Systemd cgroup-v2 OOM memory-pressure + core capture live drill PASS 48/0 on 0.4-beta arm64 artifact: private cgroupns writable memory controller; MemoryMax=384M/MemorySwapMax=0 (memory.high<max throttling probed/rejected); default 90% cancel guard rejected 512MB query in 0.67s with no OOM; forced child-generation OOM (oom/oom_kill 0->1, peak 402,644,992/402,653,184) recovered via postmaster reinit in 0.92s with rows/uncommitted check; unit `OOMPolicy=continue` fix avoided 90s systemd stop-timeout outage; forced memory.oom.group=1 whole-unit OOM restarted via systemd in 5.8s/NRestarts 0->1 bounded cgroup + WAL recovery; file core mode 0600 sparse 99.48GB/12.1MB ELF removed after metadata, secret absent, pg_checksums 0 bad, healthcheck healthy, baseline restored; kernel systemd-coredump pipe blocked in container namespaces (`core_pattern handlers not supported in namespaces`), sysctls restored/proved; 55 offline tests wired into `script-dry-runs`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w184-oom-coredump/`; single local container, no real host/VM/non-privileged systemd/AppArmor/SELinux, pipe systemd-coredump, x86_64/hosted CI, HA/fencing/extension-isolation/power-loss/long-soak |
| **W192** | `scripts/ops/powerloss_nbd_drill.sh`, `scripts/ops/nbd_powerloss_server.py`, `scripts/ops/test_powerloss_nbd_drill.sh`, `docs/production/{fault-injection-lab,fault-injection-pgrust-results,verification-gaps,GOALS,README}.md` | Userspace-NBD volatile-cache power-cut drill PASS (modelled cache, real ext4/NBD block faults) on W168 arm64 artifact in privileged OrbStack container: drop 524288 B / tear 3072 B torn / reorder with 214 acked commits survived; committed survive, uncommitted absent, WALGEN==CURRENT, offline pg_checksums 0 bad, e2fsck clean; 14+21 offline checks wired into `script-dry-runs`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w192-powerloss/`; no KVM/qemu/dm-flakey on host (VM/hardware power-loss open), crashed NBD pid not freed by 7.2.12-orbstack kernel (`--only` fresh containers), pg_checksums zero-future-segment discovery gap recorded |
| **W187** | `crates/bin/psql/src/{passfile.rs,prompt.rs,main.rs,conninfo.rs,secure.rs,proto.rs,describe.rs,auth.rs,commands.rs}`, `crates/bin/psql/tests/{client.rs,tls.rs,argv.rs,psql_suite.rs}`, `docs/production/psql-pset-compat.md`, `docs/production/{GOALS,README,verification-gaps}.md` | Bundled psql client completeness: `.pgpass`/`passfile`/`PGPASSFILE` (escapes/wildcards/perms/precedence/`\c`), `-W`/server-request/`-w` prompting with pty echo-off, encrypted-key sslpassword prompt/fail-closed, CRL revocation live negative, `sslkeylogfile` 0600 NSS output, `\conninfo` TLS detail rows, multi-host lists/`connect_timeout`/keepalives/`target_session_attrs`; 127 unit + 116 integration tests; live **61/61** + pty **4/4** + W183 **45/45** on each of W168 pgrust arm64 and official PG18.7 in `postgres:18 --network none`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w187-psql-client/`; gaps require_auth/requirepeer/GSSAPI/OAuth, load_balance_hosts=random, real standby live fixture, x86_64/release |
| **W186** | `crates/backend/storage/ipc/latch/src/{lib.rs,tests.rs}` (timeout drain at WaitLatch/WaitLatchOrSocket entry), `crates/backend/replication/syncrep/src/lib.rs` (SyncRepWaitForLSN error-path cancel cleanup), `docs/runbooks/replication-failover.md`, `docs/production/{replication-live-results,GOALS,README,verification-gaps}.md` | Fixed lost timeout wakeup in SyncRep wait: timeout posted before ResetLatch was swallowed and WaitLatch parked; old W168 artifact reproduced 1/8 hang (8000-savepoint COMMIT PREPARED, statement_timeout=1ms, rc=124, waiter queued, prepared txn left), fixed 8/8 warnings/local commit (~5-10ms); native PG18.7 matrix verified normal commit statement_timeout ignored, cancel/terminate/disconnect/2PC timeout warning+local commit, timeout=0 blocks, checksum `7:c7c1a24dd67927e4f4d201563fad0fb4` primary=standby; Rust latch regression test added; Linux arm64 build/tests/security-ratchet/doc-paths/script gates pass; remaining single-host arm64 only, no x86_64/hosted CI/production HA; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w186-syncrep-timeout/` |
| **W193** | `scripts/replication/ha_multicontainer_drill.sh` (`syncrep_timeout_semantics` stage + report block), `scripts/ci/experimental_report.py` (`ha-multicontainer` strict validation), `scripts/replication/test_ha_multicontainer_report.py` (17 tests), `scripts/replication/test_replication_drills.sh` (114 tests), `scripts/ci/verify-all.sh` comments, `docs/runbooks/replication-failover.md`, `docs/production/{replication-live-results,GOALS,README,verification-gaps}.md` | Incorporated W186 SyncRep timeout/cancel C semantics as a repeatable live multi-container HA drill stage: standby container network-disconnect, normal sync commit `statement_timeout=500ms` ignored/blocked then cancel local (observed 1366ms, cancel 53ms), `COMMIT PREPARED` 500ms warning+local (571ms), `5x` 8000-savepoint `COMMIT PREPARED` `statement_timeout=1ms` all warnings+local 51..58ms no hang, `waiters_final=0`/`prepared_final=0`; cancel/terminate/client-disconnect warnings/local commit/backend state; pre-resume primary=9 rows/standby=0, post-resume sync+row 930, rows checksum `10:fe4fcb72...` full checksum `18:79782577...` matched, no silent ack; strict fail-closed validator rejects hang/missing warning/leftovers/silent ack (old reports rejected); full live drill PASS 32s on W186 arm64 artifact (tar `b12554f3...e97662`), validator PASS, cleanup 0/0/0; no Rust bug/change, no workflow edit; remaining single Docker host/arm64 only, no x86_64/hosted CI/production HA; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w193-syncrep-timeout-drill/` |
| **W206** | `scripts/replication/ha_multicontainer_drill.sh` (external fencing hook + failure-detector/SLA/RTO/RPO fields), `scripts/ci/experimental_report.py` (optional-schema W206 validation), `scripts/replication/test_ha_multicontainer_report.py` (24 tests), `scripts/replication/test_replication_drills.sh` (122 tests), `docs/runbooks/replication-failover.md`, `docs/production/{replication-live-results,GOALS,README,verification-gaps}.md` | Experimental single-Docker-host drill seam improvements: `--fencing-command CMD`/`--fencing-timeout S` external provider hook with validated safe env (`PGRUST_FENCE_NODE/EPOCH/TARGET/TARGET_IP/ROLE/REASON`), exit-0-within-timeout confirmed fence, nonzero/timeout/missing => fail-closed `FENCE_UNCONFIRMED` no promotion, raw command never in report/logs, bounded (<=1024 B) redacted stdout/stderr excerpt; default container_stop unchanged; report `fencing_provider`/`fencing_command_configured`/fence result/timed_out/evidence fields. `--probe-interval-ms`/`--failure-threshold`/`--promote-timeout-ms` bounded detector/params; `rto_rpo.rto_ms` (failure detected -> first successful client write/read row 904), phase timestamps, RPO block (acked 2/lost 0/local-only 902 excluded/unacked 903 not committed); optional `--sla-rto-ms`/`--sla-rpo-rows` report-only checks or `--enforce-sla` fail-closed. Validator keeps legacy reports valid, fails closed on malformed external/SLA fields; live on W186-fixed arm64 artifact: external exit-1 negative PASS (`rto_ms=5711`, redaction verified, negative FENCE_UNCONFIRMED timeline unchanged), external timeout negative PASS (`fencing-timeout 2`, rc=124, FENCE_UNCONFIRMED), default container_stop regression PASS with report-only SLA FAIL accepted, `--enforce-sla` FAIL exit 1/status FAIL/validator refuse, cleanup 0/0/0; no Rust/workflow/CI edit; still single Docker host/arm64, no built-in IPMI/cloud STONITH provider or consensus, no multi-host validation/production SLA; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w206-ha-fencing-sla/` |
| **W220** | `scripts/replication/ha_auto_failover_drill.sh`, `scripts/replication/ha_quorum_drill.sh` (external fencing hook, negative fence refusal, failure-detector/RTO/RPO/SLA fields), `scripts/ci/experimental_report.py` (`ha-auto-failover`/`ha-quorum` W220 validation), `scripts/replication/test_ha_{auto_failover,quorum}_report.py` (23/20 tests), `scripts/replication/test_replication_drills.sh` (136 tests), `docs/runbooks/replication-failover.md`, `docs/production/{replication-live-results,GOALS,README,verification-gaps}.md` | W220: `--fencing-command CMD`/`--fencing-timeout S` (1..120 default 10) external provider hook parity on experimental auto-failover/quorum drills: safe `PGRUST_FENCE_NODE/EPOCH/TARGET/TARGET_IP/ROLE/REASON` env, exit 0 within timeout = confirmed (still post-fence write probe), nonzero/timeout/missing => fail-closed `FENCE_UNCONFIRMED` no promote, raw command never logged/in report, bounded (<=1024 B) redacted output; defaults preserve local process-stop (`fencing_provider=local_process_stop`) / manual SIGSTOP (`fencing_provider=manual_sigstop`, `automatic_failover=false`, `automatic_fencing=false`); quorum adds explicit negative fence-unconfirmed refusal step. `--sla-rto-ms N`/`--sla-rpo-rows N` + `--enforce-sla`: report records failure detected -> first successful client write/read row 904 `rto_ms` + phase timestamps + RPO (acked 2/lost 0/local-only 902 excluded/unacked 0), SLA PASS/FAIL/NOT_CONFIGURED report-only default or fail-closed enforce exit 1/FAIL; validators keep legacy reports valid and refuse malformed/tampered external/negative/RTO/RPO/SLA fields. Live on W186-fixed arm64 artifact (8/8 runs): external exit-1 + timeout negatives (`rc=124`) => FENCE_UNCONFIRMED; default regressions with report-only SLA FAIL accepted; enforce-SLA fail-closed exit 1/validator exit 1; redaction verified; cleanup clean. No Rust/workflow/CI edit; still single-host experimental, external hook integration seam only, not multi-host/STONITH/consensus/production HA/SLA; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w220-ha-fencing-parity/` |
| W222 | Automated encrypted PITR cadence verification: `scripts/ops/pitr_encrypted_cadence.sh` wraps `basebackup_crypt.sh verify/restore` and `wal_archive_crypt.sh verify/fetch`, checks manifest age/RPO (`--max-age-seconds`/`--max-rpo-seconds`), supports separate local immutable-style basebackup/WAL offsites (`--offsite-dir`/`--wal-offsite-dir`, `--offsite-immutable`), runs a disposable native PG18 encrypted PITR drill with marker/row/checksum/SQL/timeline assertions and wall-clock RTO, writes atomic mode-0600 JSON/Markdown reports (`pgrust-encrypted-pitr-cadence-report-v1`) and append-only JSONL history (`pgrust-encrypted-pitr-cadence-history-v1`), and supports `--check`/`--dry-run`/`--verify-only`; `--verify-only` accepts W219 `.pgrc` entries (`wal_archive.pgrc_part_count`). Offline `scripts/ops/test_pitr_encrypted_cadence.sh` **209/209**; `deploy/backup/pgrust-pitr-encrypted-verify.service` and `deploy/backup/pgrust-pitr-encrypted-verify.timer` + `PITR_ENCRYPTED_*` env knobs; native PG18.7 `postgres:18 --network none` arm64 live: encrypted 24.66 MB basebackup + 0444 immutable offsites, 5 encrypted WAL entries (4 segments + `.backup`), verify-only PASS (age 8s/RPO 3s), full T1/T2 PITR PASS (timeline 2, RTO 2s each, recovery 1s each), 6 history lines (3 PASS/3 FAIL), 10 fail-closed negatives, secret sweep PASS, `systemd-analyze verify` PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w222-encrypted-pitr-cadence/`); native PG18 encrypted path only (`production_supported=true` scoped, pgrust-source encrypted PITR cadence remains gated/experimental), passphrase-only AES-CBC/PBKDF2 no AEAD/KMS/rotation, local 0444/append-only not cloud WORM/remote transport, timer not installed/fired, existing `pitr_drill.sh`/`pitr_cadence.sh` unchanged |
| W228 | TLS/SCRAM migration/apply/backup validation + fixes: `scripts/ops/basebackup_crypt.sh` (restore/verify ignore inherited libpq env; explicit CLI tracking/help), `scripts/ops/apply_replication_plan.sh` (`-w` no-prompt target psql; TLS/SCRAM help), `scripts/ops/{logical_upgrade,native_pg_migrate,cutover_drill,pitr_encrypted_cadence}.sh` (target/restore postgres start with `PGPASSWORD`/`PGPASSFILE` unset; TLS/SCRAM env docs), tests (`test_basebackup_crypt.sh` 261, `test_native_pg_migrate.sh` 98, `test_pitr_encrypted_cadence.sh` 212, `test_apply_replication_plan.sh` 148, `test_cutover_drill.sh` 23), docs (`upgrade.md`, `upgrade-live-results.md`, `backup-restore-pitr.md`, `{GOALS,README,verification-gaps}.md`) | Single `postgres:18 --network none` arm64 loopback container: ephemeral CA/server cert SAN localhost/127.0.0.1, `ssl=on`, `hostssl ... scram-sha-256`, `hostnossl ... reject`, SCRAM roles, mode-0600 `PGPASSFILE`, `PGSSLMODE=verify-full` + `PGSSLROOTCERT`. Live PASS: native PG18.7 TLS/SCRAM -> pgrust 0.4 via `logical_upgrade.sh` (`--globals --metadata --test-role-login`, role_logins=2, source log SCRAM+TLSv1.3) and `cutover_drill.sh`; pgrust 0.4 TLS/SCRAM -> native PG18.7 via `native_pg_migrate.sh` (`--convert-columnar-to-heap`) and `cutover_drill.sh`; 7 migration/cutover fail-closed negatives (wrong CA/wrong password/`sslmode=disable`, no targets/dumps); `apply_replication_plan.sh` TLS/SCRAM target+publisher (2 slots + 1 subscription synced with wait/health waited_ms=292, walsender TLSv1.3, streamed row, idempotent rerun, 6 fail-closed negatives, no secret leak in script outputs/reports and password-redacted target server log evidence (PostgreSQL logs failed CREATE SUBSCRIPTION conninfo under default log_min_error_statement=error; production should restrict logs or use target-owned `passfile=` conninfo)); encrypted basebackup (`basebackup_crypt.sh backup --offsite-immutable`, local 0600/offsite 0444, SCRAM+TLS pg_basebackup) + 3 negatives + encrypted WAL + `pitr_encrypted_cadence.sh` full T1 PASS with inherited TLS env + immutable offsite restore/direct PITR T2 PASS; secret sweeps PASS; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w228-tls-scram-migration/`. Remaining: single-container loopback small fixture only; temporary migration/cutover/PITR restore targets remain private Unix-socket trust auth (no target TLS listener); pgrust-target TLS apply/outbound TLS subscription worker and pgrust-source TLS encrypted backup/PITR not separately run; no multi-host/DNS/service switch, production cutover certification, large scale, x86_64, hosted CI, external PKI/CRL/mTLS/cert rotation; passphrase-only AES-CBC/PBKDF2/local 0444 offsite (no AEAD/KMS/rotation/cloud WORM); timer not fired; no Rust changes |
| W233 | `scripts/ops/cleanup_replication_plan.sh`, `scripts/ops/test_cleanup_replication_plan.sh`, docs (`upgrade.md`, `upgrade-live-results.md`, `{GOALS,README,verification-gaps}.md`) | Safe post-cutover cleanup of W191/W202/W224 replication plan artifacts: strict plan parser, explicit `--drop-slots`/`--drop-subscriptions`/`--mode` + `--apply` + `--confirm-cutover`, target plan subscription cleanup (validate attributes, disable idle enabled then DROP, active worker/transaction refusal) and publisher slot cleanup (plan slots + subscription slotnames deduped, active wal-sender/temporary/mismatch refusal), preflight-all-before-mutation, bounded `--wait-timeout` polling (no termination), missing-object idempotent skips, DROP SUBSCRIPTION auto-dropped-slot recheck, post-mutation verification, `--check`/`--dry-run` no-connection/no-files, atomic mode-0600 `--report-json` without secrets/conninfo, source/target connection args + libpq env/`PGPASSFILE`/`PGSSLMODE=verify-full`/`PGSSLROOTCERT` with `psql -w` and no argv passwords, redacted errors; live arm64 `postgres:18 --network none` native PG18.7 TLS/SCRAM source+target fixture (apply -> active-sub/active-slot/bounded-timeout/wrong-CA/wrong-password/`sslmode=disable`/source-wrong-CA negatives all exit 1 FAIL no mutation -> simulated cutover disable -> cleanup all PASS subscription auto-dropped slot + 2 plan slots, rows retained -> idempotent rerun dropped=0 skipped=4 -> secret sweep; 134 offline tests incl container) | Single `postgres:18 --network none` arm64 loopback small fixture only; live cleanup source/target were native PG18.7 TLS/SCRAM (pgrust-target cleanup not separately live-run); explicit operator `--confirm-cutover` guard required (tool does not verify promotion/cutover); no automatic resync/new subscriptions, no publication/target-slot/WAL-retention/WAL-archive/old-data-dir cleanup, no backend termination, no multi-host/DNS/service switch/production cutover certification, large scale/x86_64/hosted CI; DROP SUBSCRIPTION relies on target stored conninfo to reach old publisher for auto slot drop (source slot phase then rechecks/skips); no Rust changes; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w233-replication-plan-cleanup/` |
| W240 | `scripts/ops/test_cleanup_replication_plan.sh` (+2 pgrust/PG18 catalog regression cases; cleanup script unchanged), docs (`upgrade.md`, `upgrade-live-results.md`, `{GOALS,README,verification-gaps}.md`) | Live-validated `cleanup_replication_plan.sh` against pgrust 0.4 TLS/SCRAM target with native PG18.7 TLS/SCRAM publisher in one disposable arm64 `postgres:18 --network none --user postgres` container (official PG18 `psql` TLS client; ephemeral CA/server cert SAN localhost/127.0.0.1, `ssl=on`, `hostssl scram-sha-256`, `hostnossl reject`, mode-0600 `PGPASSFILE`, `verify-full`): pgrust catalogs (`pg_subscription` 8 cols incl. `substream` char, `pg_stat_subscription`, `pg_stat_activity.xact_start`) and `ALTER SUBSCRIPTION DISABLE`/`DROP SUBSCRIPTION` auto-slot-drop all compatible (no script bug/behavior change); `apply_replication_plan.sh --wait-sync-timeout 90 --require-worker-healthy --max-lag-bytes 104857600` PASS synced waited_ms=264 rows=3 + streamed row 4 + idempotent rerun skipped=3; cleanup check/dry-run no mutation/secret; negatives no-confirm/active-sub/active-slot/wait-timeout 1s/wrong-CA/wrong-password/`sslmode=disable`/source-wrong-CA all exit 1 FAIL report no mutation/termination; simulated cutover (writes frozen + pgrust `ALTER SUBSCRIPTION DISABLE`, workers=0/slot inactive) -> cleanup `--mode all --apply --confirm-cutover --wait-timeout 30` PASS (subscription dropped auto-dropped publisher slot, 2 plan slots dropped, derived slot recheck skipped, target subs=0/publisher slots=0/target rows=4 retained, report PASS) -> idempotent rerun dropped=0 skipped=4 PASS -> secret sweep; offline **136 passed / 0 failed** host+container; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w240-pgrust-target-cleanup/` | Single-container loopback small fixture only; explicit `--confirm-cutover` guard required; no auto resync/new subscriptions, publication/target-side slot/WAL-retention/WAL-archive/old-data-dir cleanup, or backend termination; pgrust beta; no multi-host/DNS/production cutover/large scale/x86_64/hosted CI; W199 bundled pgrust `psql` lacks client TLS so official PG18 `psql` used over TLS; no Rust changes |

| W232 | Follow-up TLS/SCRAM validation (no script behavior changes; W228 fixes sufficient): pgrust 0.4 TLS/SCRAM apply target + outbound TLS subscription worker to native PG18.7 TLS/SCRAM publisher, and pgrust 0.4 TLS/SCRAM encrypted-backup/WAL + gated experimental encrypted PITR source; tests `test_apply_replication_plan.sh` 151, `test_basebackup_crypt.sh` 278, `test_pitr_encrypted_cadence.sh` 304, `test_wal_archive_crypt.sh` 146 unchanged; docs (`upgrade.md`, `backup-restore-pitr.md`, `upgrade-live-results.md`, `pitr-pgrust-live-results.md`, `{GOALS,README,verification-gaps}.md`) | Two disposable `postgres:18 --network none --user postgres` arm64 loopback runs (official PG18.7, W199 pgrust 0.4-beta artifact `f1f6ea6`, OpenSSL 3.5.10, ephemeral CA/server cert SAN localhost/127.0.0.1, `ssl=on`, `hostssl ... scram-sha-256`, `hostnossl ... reject`, SCRAM roles, mode-0600 `PGPASSFILE`, `verify-full`). PASS: `apply_replication_plan.sh` targeting pgrust 0.4 TLS/SCRAM target (TLS psql `app_owner\|true\|TLSv1.3`), outbound pgrust subscription walsender `appdb\|w232_sub\|true\|TLSv1.3\|app_owner`, 2 slots + 1 subscription synced wait/health/lag=0 waited_ms=297, streamed row 4, idempotent rerun skipped=3 synced, 6 fail-closed TLS negatives no mutation, publisher SCRAM=8/TLS=8 and pgrust target bad-CA/wrong-pw/no-SSL logs, secret sweep (public server log password-redacted caveat); pgrust 0.4 TLS/SCRAM source (SCRAM `migrator`/`repl`, `hostssl replication`/`hostssl all`) with encrypted basebackup 32,778,272 B local 0600/offsite 0444 W226 v2 HMAC manifests, 27 encrypted WAL entries (4 segments + 1 `.backup` + 22 `.pgrc`) v2 MAC local/offsite verify, wrong-passphrase MAC refusal, 3 basebackup wrong-CA/password/`sslmode=disable` negatives + source psql probes, gated `pitr_encrypted_cadence.sh --mode pgrust --experimental-pgrust-pitr` no-gate rc3 + verify-only PASS + T1/T2 PASS (events 4000/5000 checksum match, items=20, timeline 2, pgrust target + `pg_checksums --check`, RTO 3s) with inherited TLS env, reports/history 0600 `experimental=true`/`production_supported=false`/`source_flavor=pgrust`, immutable offsite restore fallback + `pg_verifybackup`, secret sweep. Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w232-pgrust-tls-followup/`. Remaining: single-container loopback small fixtures only; temporary migration/cutover/restore targets remain private Unix-socket trust auth; pgrust beta/experimental PITR `production_supported=false`; no multi-host/DNS/service switch/cutover certification/large scale/x86_64/hosted PKI/CRL/mTLS/rotation; passphrase-only AES-CBC/PBKDF2+W226 MAC no AEAD/KMS/cloud WORM; W199 bundled pgrust `psql` predates W183 client TLS (official PG18 `psql` used over TLS); target logs can contain failed CREATE SUBSCRIPTION conninfo under default `log_min_error_statement=error` |
| W236 | Local encrypted basebackup/WAL retention/prune tooling: `scripts/ops/prune_backup_stores.sh` + `scripts/ops/test_prune_backup_stores.sh` (121 offline cases PASS host+container, `bash -n`/shellcheck clean): validates all local mutable v2/v3 `basebackup_crypt.sh`/`wal_archive_crypt.sh` manifests and ciphertext SHA-256/byte sizes before mutation; `--keep-last N` (default/newest protected), `--max-age-seconds S`, repeatable `--protect-label`/`--protect-labels FILE`; WAL pruning requires `--basebackup-dir`, boundary = min(oldest retained basebackup `recorded_at_utc` - `--wal-safety-margin-seconds` default 3600, `--wal-protect-since-time`), keeps WAL `received_at >= boundary`, all `*.history`, newest `*.backup`, `*.pgrc` for kept segments, refuses pruning all WAL entries; default/`--check`/`--dry-run` report-only no mutation/DB, `--apply` requires `--confirm-retention`; quarantine rename under same store root + atomic manifest rewrite with kept records then cleanup (rollback pre-commit; leftover quarantine fail closed); refuses `immutable-manifest.tsv`, 0444/read-only, symlinks, malformed manifests, `--offsite-dir`/immutable offsites; `--report-json` atomic 0600 `pgrust-backup-store-prune-report-v1` no secrets; arm64 `postgres:18 --network none` live: 3 real encrypted basebackups + 10 encrypted WAL entries with local immutable offsite copies, dry-run/apply pruned b1 + 4 old WAL entries, retained verify/PITR restore from pruned archive PASS timeline 2 all markers, offsite immutable untouched, kept-WAL fetch hash PASS, tampered basebackup/WAL object/manifest + offsite/WAL-only negatives fail closed, secret sweep (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w236-backup-retention/`); limits: local mutable stores only, no cloud WORM/remote transport/object-store lifecycle/automatic schedule firing, no MAC recomputation without key (run verify tools separately), no logical dump prune, single-host arm64 live, prior gaps unchanged |

| W238 | Scheduled local encrypted backup/WAL prune systemd units: `deploy/backup/pgrust-backup-prune.service` + `.timer`, `scripts/ops/prune_backup_stores_systemd.sh` + `test_prune_backup_systemd_units.sh` (206 host / 205 container offline cases PASS), `deploy/backup/pgrust-backup.env.example` `PRUNE_*` knobs, docs (`backup-restore-pitr.md`, `README.md`, `docs/production/{README,GOALS,verification-gaps}.md`) | Scheduled local mutable encrypted basebackup/WAL pruning (W238): hardened oneshot `User/Group=postgres`, `EnvironmentFile=-/etc/pgrust/backup.env`, fixed wrapper `ExecStart=/opt/pgrust/scripts/ops/prune_backup_stores_systemd.sh` (validates non-secret `PRUNE_BASEBACKUP_DIR`/`PRUNE_WAL_ARCHIVE_DIR`/`PRUNE_KEEP_LAST`/`PRUNE_MAX_AGE_SECONDS`/`PRUNE_WAL_SAFETY_MARGIN_SECONDS`/`PRUNE_PROTECT_LABEL(S)`/`PRUNE_REPORT_JSON`, no eval/shell splitting/secrets, rejects `PRUNE_EXTRA_ARGS`/`PRUNE_NOW_EPOCH`/`PRUNE_*OFFSITE*` fail closed, execs `prune_backup_stores.sh --apply --confirm-retention`; required base/keep/report, WAL dir optional empty=basebackup-only), `ProtectSystem=strict`/`ProtectHome`/`PrivateTmp`/`PrivateDevices`/`NoNewPrivileges`/empty caps/`RestrictAddressFamilies=AF_UNIX`/`ReadWritePaths` only local stores+report dir, weekly timer `OnCalendar=Sun *-*-* 05:15:00`/`RandomizedDelaySec=15m`/`Persistent=true`; deliberate failure policy (wrapper config exit 2, prune validation/tamper/immutable exit 1, service `failed`, timer remains `active/waiting`, no mutation); live-fired under real systemd 257 PID1 in disposable privileged arm64 `postgres:18` container (0 failed units, repo units verbatim, env example with only fixture retention policy overrides, container-only rapid-fire timer drop-in): timer-triggered unset base dir (rc2), invalid keep-last (rc2), immutable offsite target (rc1, mode-0600 error report) all failed closed with timer active/waiting and unchanged stores; valid timer pass #1 pruned b1 + 4 old WAL entries (mode-0600 report applied, no quarantine leftovers), automatic rerun #2 idempotent `pruned=0`; retained basebackup/WAL verify, offsite immutable hashes unchanged, restore b2 + PITR via pruned archive timeline 2 all 4 markers, kept-WAL fetch hash, secret sweep PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w238-systemd-prune-timer/`); limits: disposable privileged container/systemd not real host/VM, rapid-fire drop-in only container, local mutable stores only (no cloud WORM/remote transport/immutable retention/automatic key rotation), single-host arm64 small fixture, no x86_64/hosted/multi-host CI |

| **W226** | `scripts/ops/hmac_sha256_file.pl`; `scripts/ops/backup_logical.sh`, `restore_drill.sh`, `rekey_backup_envelope.sh`, `backup_cadence.sh`, `wal_archive_crypt.sh`, `basebackup_crypt.sh`, `pitr_encrypted_cadence.sh`; offline suites `test_backup_encryption.sh` (45), `test_backup_immutable_kms.sh` (73), `test_wal_archive_crypt.sh` (146), `test_basebackup_crypt.sh` (274 merged with W228 TLS env cases), `test_pitr_encrypted_cadence.sh` (300 merged with W227/W228), `test_backup_cadence.sh` (50), `test_backup_cadence.sh` (50); `docs/runbooks/backup-restore-pitr.md`, `README.md`, `docs/production/{GOALS,verification-gaps,pitr-pgrust-live-results}.md` | Encrypt-then-MAC HMAC-SHA256 (`mac_alg=hmac-sha256`, `ciphertext_mac`) added to encrypted logical `.meta` (including KMS-envelope, rekey recomputes), `pgrust-immutable-offsite-manifest-v2`, WAL `pgrust-wal-archive-manifest-v2`/`pgrust-wal-archive-immutable-manifest-v2`, basebackup `pgrust-basebackup-manifest-v2`/`pgrust-basebackup-immutable-manifest-v2`; MAC covers canonical authenticated metadata + ciphertext with key `HMAC-SHA256(passphrase-or-DEK, "pgrust-encrypt-then-mac-v1")`; constant-time verify on every restore/fetch/verify/cadence path, legacy unauthenticated encrypted artifacts/v1 manifests refused, passphrase/key never in argv/logs/meta/report; offline suites 45/73/146/274/300/50 merged PASS; disposable `postgres:18 --network none` arm64 live (PG18.7, OpenSSL 3.5.10, Perl 5.40.1): encrypted logical backup/restore + immutable verify PASS, WAL push/fetch/verify + immutable offsite PASS, basebackup verify/restore PASS, encrypted PITR T1 (`before_backup,before_target`, timeline 2) PASS, `pitr_encrypted_cadence.sh --verify-only` PASS with MAC reported and tampered-MAC FAIL, 24 fail-closed tamper/wrong-passphrase negatives with targets absent, secret sweep PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w226-authenticated-encryption/`); limits: still AES-256-CBC/PBKDF2 (no AEAD/GCM), MAC key derived from same passphrase/DEK (no separate KMS/HSM MAC key or automatic rotation), local 0444 not cloud WORM, globals/tablespace gaps unchanged |

| W230 | Optional independent MAC key separation and operator KMS/HSM MAC-key unwrap hook for W226 encrypt-then-MAC paths: `scripts/ops/mac_key_lib.sh` + `scripts/ops/hmac_sha256_file.pl` (`--mac-key-file FILE` raw >=32 bytes owner-only non-symlink; `--mac-kms-unwrap-command CMD` + optional `--mac-kms-envelope-file`; `--mac-key-id ID` or `sha256:<16hex>` fingerprint; key material never in argv/logs/meta/report), threaded through `backup_logical.sh`/`restore_drill.sh`/`rekey_backup_envelope.sh` (preserve/recompute MAC + optional `--new-mac-key-file` independent-key rotation, derived->independent conversion refused)/`backup_cadence.sh`/`wal_archive_crypt.sh`/`basebackup_crypt.sh`/`pitr_encrypted_cadence.sh`; derived W226 v2 unchanged (`mac_key=HMAC-SHA256(passphrase-or-DEK,"pgrust-encrypt-then-mac-v1")`, prefix `pgrust-etm-v2`), independent v3 uses `mac_key=HMAC-SHA256(independent key,"pgrust-encrypt-then-mac-key-v2")` and prefix `pgrust-etm-v3`; logical `.meta` authenticated `mac_key_source`/`mac_key_id`; independent manifests use `pgrust-immutable-offsite-manifest-v3`/`pgrust-wal-archive-manifest-v3`+immutable-v3/`pgrust-basebackup-manifest-v3`+immutable-v3 with appended key source/id fields; wrong/missing key/source/id, tampered ciphertext/metadata/MAC and v2/v3 source mismatch fail closed; cadence reports/history `mac_key_source`/`mac_key_id`/`authenticated`/`mac_alg`; offline suites `test_backup_encryption.sh` 70, `test_backup_immutable_kms.sh` 89, `test_wal_archive_crypt.sh` 175, `test_basebackup_crypt.sh` 308 merged, `test_pitr_encrypted_cadence.sh` 323 merged, `test_backup_cadence.sh` 61 all PASS; disposable `postgres:18 --network none` arm64 live (PG18.7, OpenSSL 3.5.10, Perl 5.40.1) independent-MAC logical backup/restore/immutable verify + KMS MAC hook PASS, WAL push/fetch/verify + immutable v3 PASS, basebackup verify/restore PASS, PITR cadence verify-only report/history MAC fields PASS, 20 fail-closed negatives, secret sweep PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w230-separate-mac-key/`); limits: still AES-256-CBC/PBKDF2 (no AEAD/GCM), operator-supplied MAC key/KMS hook (no built-in external KMS/HSM client), no automatic key rotation (manual key swap/rekey rotation only), local 0444 not cloud WORM, prior gaps unchanged |
| W227 | Gated experimental pgrust-source encrypted PITR cadence in `scripts/ops/pitr_encrypted_cadence.sh`: `--mode native|pgrust` (native default unchanged, explicit native allowed), `--mode pgrust` gated by `--experimental-pgrust-pitr` (exit 3 without gate) + `--pgrust-bin DIR` (+ optional `--pgrust-sharedir`, `--expect-pgrc-archive-parts N`) with pgrust artifact/share/pg_checksums validation, W219 `.pgrc` structural count/bytes/name checks, encrypted basebackup/WAL restore into disposable pgrust target with pgrust identity/`pgrcolumnar`/markers/rows/checksum/SQL/timeline and stopped `pg_checksums --check`, reports/history `experimental=true`/`production_supported=false`/gate/`source_flavor=pgrust` (native fields preserved), deploy unit/env docs note gated experimental; offline `scripts/ops/test_pitr_encrypted_cadence.sh` **300/300** merged (297 W227 + W226/W228 MAC/TLS env cases); arm64 `postgres:18 --network none` live on W199 pgrust 0.4 source + W210/W214 helpers (also rerun with merged W226 authenticated scripts, see W227 note): 27 encrypted WAL entries (4 segments + `.backup` + 22 `.pgrc`), 24.85 MB encrypted basebackup + immutable 0444 offsites, verify-only PASS (age 12s/RPO 4s), T1/T2 pgrust target PASS (4000/5000 events checksum match, markers, timeline 2, pgrust pg_checksums, RTO 2s/2s), 10 history lines (3 PASS/7 FAIL), no-gate rc3 + 7 fail-closed negatives, secret sweep (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w227-pgrust-encrypted-cadence/`); small-scale arm64 experimental only `production_supported=false`, native PG18 remains production, passphrase-only AES-CBC/PBKDF2 with W226 encrypt-then-MAC HMAC-SHA256 over ciphertext+authenticated metadata (no AEAD/GCM, no separate KMS/HSM MAC key/rotation), local 0444 not cloud WORM, timer not fired, no x86_64/hosted/scale SLA; existing `pitr_drill.sh`/`pitr_cadence.sh`/`backup_cadence.sh` unchanged |
| W241 | Integration validation of W230 independent MAC key/KMS hook + W226 auth + W228/W232 TLS/SCRAM + W227 gated pgrust PITR: `scripts/ops/test_basebackup_crypt.sh` 317, `test_wal_archive_crypt.sh` 182, `test_pitr_encrypted_cadence.sh` 341 (offline regression tests only; no script bug exposed), docs (`backup-restore-pitr.md`, `pitr-pgrust-live-results.md`, `{GOALS,README,verification-gaps}.md`) | Disposable arm64 `postgres:18 --network none --user postgres` pgrust 0.4 TLS/SCRAM source (SSL, hostssl SCRAM, hostnossl reject, by-reference columnar) with 64-byte raw independent MAC key file + KMS MAC unwrap hook: encrypted basebackup 32,778,272 B (local 0600/offsite 0444, W230 v3 manifests `mac_key_source=independent`, `mac_key_id=w241-independent-mac-1`), 27 WAL entries at quiescence / 30 final (6 segments + 2 `.backup` + 22 `.pgrc` after KMS basebackup leg, v3 local/immutable), independent-MAC verify/restore/fetch via CLI and `BASEBACKUP_MAC_*`/`PITR_ENCRYPTED_MAC_*` env; KMS hook backup/verify/restore + cadence verify-only (`mac_kms_hook=true`, envelope stdin/`MAC_KEY_ID`); gated `pitr_encrypted_cadence.sh --mode pgrust --experimental-pgrust-pitr` no-gate rc3 + verify-only PASS + T1/T2 PASS (events 4000/5000 checksums match, markers 2/3, timeline 2, pgrust target + `pg_checksums --check`, RTO 3s/recovery 2s T1 + 4s/3s T2) with `encryption.mac_key_source=independent`/`authenticated=true`/`mac_alg=hmac-sha256`/`pgrc_archive_parts=22`, reports/history 0600; 58 fail-closed negatives (missing/wrong/short/0644/loose MAC key, tampered source/id/ciphertext/metadata/v3 header/immutable manifest, wrong CA/password/`sslmode=disable`, wrong passphrase restore/fetch/full drill, KMS hook failures, cadence tamper/wrong key) no target publish, secret sweep clean; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w241-independent-mac-tls-pgrust/`; limits: single-container arm64 experimental gated pgrust `production_supported=false` (native PG18 remains production PITR path), passphrase-only AES-256-CBC/PBKDF2 + W230 independent MAC/KMS hook (no AEAD/GCM/built-in external KMS/HSM/cloud WORM/automatic rotation), temporary restore target Unix-socket trust, independent-MAC verify-only does not decrypt (wrong passphrase fails at restore/fetch/full drill), no multi-host/DNS/x86_64/hosted CI/scale SLA |
| W244 | AWS S3 Object Lock WORM provider adapter: `scripts/ops/offsite_worm_s3_provider.sh`, `scripts/ops/fixtures/fake_aws_s3api.pl`, `scripts/ops/test_offsite_worm_s3_provider.sh`, `docs/production/offsite-worm-s3-provider.md` (272 offline cases host+container; live fake-AWS stub arm64 `postgres:18 --network none` with real OpenSSL-encrypted 131104 B artifact, put/idempotent/stat/get+decrypt/list+pagination/negatives/secret sweep; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w244-offsite-s3-provider/`) | Reference AWS S3 Object Lock provider contract `put`/`stat`/`get`/`list` (`put --key --file --sha256 --bytes --retention-days [--object-lock-mode]`, `--config` mode-0600 non-symlink JSON or key=value with bucket/prefix/region/endpoint_url/mode/retention/kms_key_id/aws_cli/storage_class; bash 3.2+Perl core JSON::PP/Time::Local/IO::Handle because official `postgres:18` lacks python3/aws; credentials inherited only by `aws`, never read/copied/logged/argv; write-once conditional `put-object --if-none-match '*'` + Object Lock mode/retain-until + checksum SHA256 + `pgrust-sha256`/`pgrust-bytes`/`pgrust-schema` metadata + optional SSE-KMS/storage class; first `head-object` identical/adequately-locked -> `status:"exists"` idempotent, differing/unlocked/under-retained/conflict -> fail closed no overwrite; post-put `head-object` proof requires mode/VersionId/future-retain/ContentLength/sha+bytes else fail; `stat` returns `status:"present"` with actual mode/none, retain/null, `worm_proven` true only with valid lock+future+version+metadata (missing nonzero); `get` head proof + `get-object --version-id` to private 0600 temp in output parent, verify expected sha/bytes+metadata, fsync/no-overwrite hardlink publish contract `status:"present"`, temp cleanup, symlink/differing refused; `list` paginated list-objects-v2 bounded 100 pages/repeated token fail, objects fields with null head-only; single-line JSON schema `pgrust-offsite-worm-provider-result-v1`, provider `aws-s3-object-lock`; exit 0/1/2, bounded errors no secrets). **Only fake `aws` CLI/store tested**; no real AWS S3/Object Lock bucket, IAM/KMS, network, or cloud WORM validation performed; operator real-bucket drill required (docs). Limits: W243 manager + S3 adapter fake-AWS integration live PASS (real encrypted artifacts, `--require-worm`, idempotent reship, missing-lock/expired-retention negatives, secret sweep; test wired into `script-dry-runs`), no credential provisioning/rotation/CRL, no lifecycle/deletion/retention monitoring, no multipart (>5 GiB single PUT), no retry/backoff/conditional fallback, no clock override (NTP; 60s retention tolerance), list not proof/head-only fields null, no SSE-C/DSSE-KMS/legal hold/ACL/tagging/replication checks. |

| W248 | etcd-backed HA supervisor: new workspace crate `crates/bin/ha_supervisor` + `pgrust-ha` binary (etcd v3 HTTP/JSON over std TcpStream+OpenSSL mTLS with CA/client cert/key and hostname/IP verification, strict owner-only 0600 config, bounded HTTP with failover, auth password file + token re-auth, linearizable range/CAS txn/term monotonicity, `pgrust-ha-lease-v1` atomic 0600 state writer with symlink/parent rejection, aux mTLS `/v1/status`/`/v1/role`/`/v1/fence`/`/v1/promote`, direct-argv fencing env/timeout fail-closed with `last_leader` restore, systemd watchdog READY/WATCHDOG/STOPPING, SIGTERM/SIGINT graceful revoke/fence/standby exit 0, structured JSON logs), `docs/production/etcd-ha-supervisor.md`, 27 offline integration tests (fake etcd/mTLS aux/fence scripts/watchdog), minimal safe stop-handler helper in `libpq_pqsignal` | `cargo test --locked --offline -p pgrust_ha_supervisor` 27 pass; clippy -D warnings/fmt/workspace-deps/security-ratchet pass with no increase; real disposable etcd v3.5.17 JSON gateway/auth shapes probed (not automated); **not production_supported**: no real hardware/cloud/SI fencing validation, no live multi-node pgrust+etcd failover/partition/soak/hosted CI, fencing provider correctness operator-owned, W247 lease-state consumer integration contract documented |
| W245 | Real 3-VPS multi-host HA/fencing/rejoin lab: fresh x86_64 artifact built locally from main `2e28f540c6` (`postgres` SHA-256 `826de9ed...`, `initdb` `c383ba03...`, `psql` `31845c64...`, `pg_checksums` `a1776c8a...`); TLSv1.3 self-signed CA + SCRAM roles, VPS1 primary + VPS2 sync standby + VPS3 coordinator/client + 3 cross-host Perl `quorum_witness.pl` voters; live PASS: `vps2|streaming|quorum|1` + rows 900/901 md5 `aadcda34...`; real iptables high-port partition -> SQL timeout/W1 unavailable/W2+W3 epoch2 2/3; local-only 902 committed, sync 903 timed out rc124 row absent; negative fence rc255 FENCE_UNCONFIRMED no promote; real remote SSH process fence of VPS1 `FENCE_CONFIRMED` then `pg_promote` VPS2 timeline 2 + acked rows preserved/RPO 0 + TLS/SCRAM client retry row 904 (57.23 s operator-in-loop observation); witness epoch2 3/3 + stale epoch1 0/3; NO_MAJORITY 1/3; VPS1 rebuilt via official PG18 `pg_basebackup` TLS/SCRAM as standby timeline 2, new sync `ANY 1 (vps1)` `streaming|quorum`, rows 905/906, both checksum `b1c06468...`; offline `pg_checksums --check` 954 files/2882 blocks/0 bad; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w245-vps-multihost/`; **still experimental**: simplified witness quorum (no Raft/Paxos/Byzantine), remote SSH process kill fence (not STONITH/hardware/cloud fence), management SSH unpartitioned, small fixture, no HA soak/high-load/multi-region/power-loss/hosted CI, `production_supported=false` |
| W249 | Real 3-node etcd v3.5.37 HA coordination lab (VPS1/VPS2/VPS3; VPS4 untouched): official GitHub release `etcd-v3.5.37-linux-amd64.tar.gz` SHA-256 `0efac60d0d5546b1745a52856fd7d3317b1485a2b5f4abbed0f45a2d39cd8974` verified against release `SHA256SUMS`, identical installed `etcd` SHA-256 `03446c3e0c651037de66628ad174b684d247f64c50e93d861bb084f87fa949ef` / `etcdctl` `d06209fcf50a3076b825e4b0821030707a377059c2aad63dacedc1ccefdd7b3a` under `/opt/pgrust-lab/etcd`, unprivileged `pgrustlab` via setsid/runuser (no apt/system service); TLS/mTLS CA + per-node server/peer certs (SANs localhost/127.0.0.1/all 3 public IPs), `client-cert-auth=true` + `peer-client-cert-auth=true`; auth/RBAC enabled (`root` admin, `pgrust` role `pgrust-ha` readwrite prefix `/pgrust/`, no-password `pgrust-controller` CN cert, random passwords only remote `/opt/pgrust-lab/etcd/secrets/{root,pgrust}.pw` mode 0600 never printed/evidence); peer-restricted firewall (VPS1/2 iptables `PGRUST_ETCD_GUARD`; VPS3 ufw 6 allow rules for peer IPs; non-peer probes dropped, DROP counters incremented, SSH 22 unaffected); JSON gateway from VPS3 **24/24 PASS** (`scripts/ha/etcd_lab_validate.sh`: auth token, put/range, txn CAS leader create existing-fail/fresh-success + term mod_revision success/stale-fail, lease grant/keepalive/expiry deletion/revoke, watch PUT events, outside `/pgrust/` and `/pgrust2/` 403, no-token/wrong-password/no-client-cert/non-empty-CN negatives, root admin); documented etcd v3.5.37 quirks adjusted (auth+mTLS `/v3/` rejects non-empty-CN cert HTTP 400 -> empty-CN `gateway-client.crt` + token; server cert needs `serverAuth,clientAuth` EKU for gateway self-dial; default simple tokens TTL 300s unsigned/re-auth on 401); gRPC/etcdctl auth matrix + TLSv1.3 client/peer verification PASS; quorum: stopped only vps3 etcd -> vps1+vps2 2/3 quorum linearizable put/read + lease grant/put/keepalive/revoke PASS, stopped endpoint refused, restart vps3 caught up + 3/3 healthy; scripts `scripts/ha/etcd_lab_setup.sh` + `scripts/ha/etcd_lab_validate.sh` (`bash -n`/`shellcheck` clean, offline dry-run/CA/cert/config idempotence checks), docs `docs/production/etcd-ha-lab.md` + remote `/opt/pgrust-lab/etcd/README.lab.md`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w249-etcd-lab/`; cluster left running for subsequent pgrust HA live integration, test keys deleted (`/pgrust/` empty); gaps: lab only, no systemd persistence (VPS1/2 iptables runtime-only; VPS3 ufw persists), only 1-node process stop tested (no 2-node no-quorum/firewall partition), simple unsigned tokens no JWT, no cert rotation/CRL/HSM/KMS, no multi-region/24h soak, supervisor/pgrust integration with cluster not yet run |
| W250 | Live pgrust HA gate + etcd supervisor integration on real 3-node etcd (W249 cluster; VPS1/VPS2 data nodes + VPS3 client; VPS4 soak untouched): fresh x86_64 `dist`+`main_main/full` artifact built locally from `main = 770d52d88d` in cached builder (`postgres` SHA-256 `08a2f2ad...`, `pgrust-ha` `4272101f...`); TLSv1.3+SCRAM pgrust + mTLS `pgrust.instance_aux` + `pgrust.ha_lease_file` (500 ms margin) + `pgrust-ha` (etcd JSON gateway empty-CN gateway cert + `pgrust` token, TTL 8 s/renew 2 s, ssh-pkill fence) live PASS: vps2 bootstrap term 1 epoch 1 no_previous_leader -> 0600 primary lease state -> aux promote expected_term=1 timeline 2, row 902; vps1 `pg_basebackup` TLS/SCRAM standby term 1 leader vps2; `SIGKILL` vps2 supervisor -> local lease gate fenced vps2 new writes at +5.79 s (probe last write +5.54 s, `FATAL: the database system is fenced`, no stale writes) before remote fence, vps1 acquired term 2 (+6.60 s), fence confirmed (+8.30 s), aux unfence/promote timeline 3 leader_ready (+8.83 s), etcd term=2 leader vps1 last_leader vps2 term1, row 903 and rows 900–903 intact RPO 0; vps2 rebuilt via `pg_basebackup` timeline 3 rejoin as standby with supervisor observed term 2 leader vps1, lease standby remaining 0, reads 4 rows, write rejected read-only, negative `POST /v1/promote expected_term=2` HTTP 409 `term_mismatch`; docs `docs/production/etcd-ha-live.md`, evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w250-ha-etcd-live/`; **not production_supported**: lab SSH pkill fencing (not STONITH/IPMI/cloud/hardware watchdog), no live fence-failure run, data nodes share the 3 etcd VPS (no separate witness/AZ/region), no network partition/clock skew/2-node etcd loss, no systemd/reboot/cert rotation/CRL/HA load soak/hosted CI; standby aux term null by design |
| W251 | Production-oriented HA deployment artifacts for the W247/W248/W250 stack: `deploy/ha/pgrust-ha.service` (Type=notify, NotifyAccess=main, WatchdogSec=45s justified against 500 ms poll/2 s renew/2500 ms request/3 s fence/3 endpoints; Restart=on-failure/RestartSec=5s/StartLimit 10 per 300 s, TimeoutStart/StopSec=30s, User/Group=postgres, ProtectSystem=strict/ProtectHome/PrivateTmp/PrivateDevices, NoNewPrivileges, empty CapabilityBoundingSet/AmbientCapabilities, RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6, MemoryDenyWriteExecute, ReadOnlyPaths=/etc/pgrust /opt/pgrust, ReadWritePaths=/var/lib/pgrust-ha only, StateDirectory=pgrust-ha 0700, ExecStart=/opt/pgrust/bin/pgrust-ha run --config /etc/pgrust/ha-supervisor.json, no inline secrets) + `deploy/ha/pgrust-ha-supervisor.json.example` (exact `pgrust-ha-supervisor-config-v1` fields, placeholder hosts/paths only, auth password file path only) + `deploy/ha/pgrust.ha.conf.example` (instance_aux=on mTLS, cluster/instance/incarnation, ha_lease_file `/var/lib/pgrust-ha/lease.state`, safety margin 500 ms, 0600/0700 ownership + include_if_exists notes) + `deploy/ha/README.md` (fencing command contract/examples, hardware RuntimeWatchdogSec/RebootWatchdogSec guidance, lab SSH pkill is NOT production fencing) + `scripts/ha/check_ha_units.sh` (static schema/unit/GUC checks, installed-state unit/config 0600 owner/state dir 0700/lease+auth 0600/TLS key/fence executable/placeholder checks, dry-run install helper that never creates active config) + `scripts/ha/test_ha_systemd_units.sh` (offline + optional disposable live systemd container drill) + `docs/runbooks/ha-production-deployment.md` | Offline tests **145 passed** host (**152** with real `pgrust-ha check` schema validation against generated fixtures; 0 failed), bash -n/shellcheck clean; live disposable privileged arm64 Docker `w238-systemd-prune:local` real systemd 257 with current-worktree arm64 `pgrust-ha` (endpoint loopback port 1, no etcd/aux): `systemd-analyze verify` PASS, `systemd-analyze security --offline=yes` PASS, enable/start active `READY=1`/`WATCHDOG=1` stable 3 s `NRestarts=0`, lease state `postgres:postgres 600` `pgrust-ha-lease-v1` role standby, `/proc` `NoNewPrivs=1` `CapEff/CapBnd=0`, graceful stop `STOPPING=1` exit 0 `shutdown_complete`, SIGKILL `Restart=on-failure` restart `NRestarts=1` ~5 s, journal secret sweep clean; `git diff --check`, doc-paths, script-lint, security-ratchet pass. **Still `production_supported=false`**: disposable container/loopback only, no real host/VM boot or live etcd/aux/failover in this drill, no real BMC/IPMI/cloud STONITH provider or destructive fence/hardware-watchdog power-cycle validation (W252 external provider work), no multi-fault-domain etcd placement, cert rotation/CRL, HA soak, SI certification or hosted CI; native PG18 remains source of truth |
| W252 | External fencing provider contract + hardened adapters for `pgrust-ha`: `docs/production/ha-fencing-providers.md`, `scripts/ha/fence_provider_lib.sh`, `scripts/ha/fence_provider_redfish.sh`, `scripts/ha/fence_provider_ipmi.sh`, `scripts/ha/fence_provider_ssh.sh`, `scripts/ha/fence-providers.example.json`, `scripts/ha/fence-providers.example.conf`, fixtures `scripts/ha/fixtures/fake_{curl,ipmitool,ssh}.sh`, `scripts/ha/test_fence_providers.sh` | Contract v1: supervisor direct-argv/no-shell/env_clear hook with exactly `PGRUST_FENCE_{CLUSTER,NODE,TERM,NEW_TERM,REASON}`; strict owner-only 0600 non-symlink JSON/key=value config (`pgrust-ha-fencing-providers-v1`, max 64KiB, owned by current user, credential/trust file refs only, unknown/duplicate/raw-secret fields rejected), node/cluster mapping, bounded timeouts, exit 0 only on confirmed fencing, idempotent already-off, fail-closed unknown node/missing config/tool/malformed/indeterminate state; TLS verification by default (`ca_file` or system trust, `--proto =https`, TLS1.2+, `insecure_tls` explicit lab-only opt-in default false); Redfish adapter uses curl `-K -` stdin basic-auth config (never argv), GET PowerState Off idempotent, POST `ResetType=ForceOff|PowerOff`, GET poll confirms Off; IPMI adapter uses `ipmitool -I lanplus -C N -E` with `IPMI_PASSWORD` only in child env, status/power off/verify `Chassis Power is off`; SSH adapter replaces lab ssh-pkill with `-F /dev/null`, `StrictHostKeyChecking=yes`, required non-symlink `known_hosts_file`, `IdentityFile` 0600, `BatchMode=yes`, `IdentitiesOnly=yes`, `ConnectTimeout`/`ServerAliveInterval`, allowlist-validated `pkill -KILL -u USER -x PROCESS` + `pgrep` absent verify; no secrets in argv/stdout/stderr/temp/logs. Offline `scripts/ha/test_fence_providers.sh` **188 passed / 0 failed** host and `postgres:18` container (fake `curl`/`ipmitool`/`ssh` stubs + temp dirs; env-clear contract, config/perm/symlink/unknown-node injection negatives, success/failure/timeout/indeterminate/idempotent paths, TLS options, auth stdin/env hash checks, canary sweep); `bash -n`/`shellcheck` clean; no `verify-all.sh`/workflow edits. **Not production_supported**: no real Redfish/BMC/IPMI/cloud/hardware fencing validation (fake stubs only), no cloud provider adapters, SSH adapter is process fencing not STONITH; provider correctness/dual control/audit/STONITH/SI certification operator-owned |
| W254 | Live HA fault injection on real 3-node etcd v3.5.37 (VPS1/VPS2 data + VPS3 etcd/client; VPS4 soak untouched; fresh W254 etcd CA/auth/token + peer firewall, `scripts/ha/etcd_lab_setup.sh` install EXIT-trap `tmpdir` bug fixed) using W250 x86_64 postgres + W252 hardened `fence_provider_ssh.sh` (strict known_hosts/dedicated key): (A) stop 2/3 etcd -> VPS2 `leader_verify_failed`/`leadership_lost`/`fence_local confirmed`, aux fenced, write `FATAL: the database system is fenced` (row 911 absent), VPS1 `fail_closed etcd_unavailable` no promote; restart quorum -> VPS2 term2 self reacquire `leader_ready`, row 912 OK; (C) firewall-blocked SSH fence + SIGKILL supervisor **exposed real safety bug**: acquire txn wrote `last_leader=self`, fence took ~13s > 8s lease TTL, restore CAS failed, next term4 skipped remote fence and promoted (VPS2 locally fenced, no dual write); fixed engine ordering (`last_leader` only CAS-updated after confirmed fence + lease/term/aux verification; acquire writes only term/leader; `FENCE_UNCONFIRMED` preserves old leader), regression test with lease-expiry-during-fence hook, fixed x86_64 `pgrust-ha` SHA-256 `504c783c...`; rerun: terms 2–8 all `fence_unconfirmed old_leader=vps2`, no promote; unblock SSH -> term9 fence confirmed, `leader_ready epoch9 term9 timeline3`, sync-acked rows 920/921 preserved + row 922 (RPO 0 small fixture), VPS2 postgres killed, etcd term9 leader vps1; (B) isolate VPS1 from etcd (stop local member + OUTPUT drop 2379/2380, 2/3 quorum VPS2+VPS3): VPS1 probe fenced +5.18s/21 fenced results/Connection refused after remote fence, supervisor `keepalive_failed`/`leadership_lost`/`fence_local`; VPS2 acquired term10 old_leader=vps1, fence confirmed, `leader_ready epoch10 term10 timeline4`, row 923 + rows 900–923 intact; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w254-ha-fault-injection/`, doc `docs/production/ha-fault-injection-live.md`; **not production_supported**: lab SSH process fence (not BMC/IPMI/Redfish/cloud STONITH), shared 3-VPS/no separate witness/AZ, no hardware watchdog/power-loss/disk-loss/restore/cert rotation/CRL/latency/clock skew/HA load soak/hosted CI; TTL 8s < blocked fence ~13s gives repeated fail-closed retries |
| W255 | Real macOS hardware power-loss HA lab (target Apple Mac mini Mac16,10 M4 10c/16GB macOS 27.2.1 no battery; controller MacBook Pro arm64; 3 arm64 etcd v3.5.37 Docker containers on controller TLS/mTLS+auth/RBAC; pgrust macOS arm64 debug from `main=3bb81cf` with Homebrew OpenSSL4 dylibs copied/patched to `@loader_path/lib` + ad-hoc re-sign; Mac mini ad-hoc outbound LAN EHOSTUNREACH worked around with controller→Mac mini SSH loopback tunnels; no smart plug → lab-only operator-attested manual marker fence provider, 30s TTL/90s fence timeout): user physically unplugged/hard-powered-off Mac mini primary (term23 timeline2, sync standby `controller|streaming|quorum`, writer acked seq 2..1091) → post-cut writes failed; marker @`1798601895586`; controller acquired term24 old_leader=mac-mini old_term23 @`1798601900809`, fence confirmed @`1798601901112`, leader_ready epoch24 term24 @`1798601901387`, promoted timeline3 (11:38:21.427 CST); rows count=1107 min1 max1107, missing 1..1091=0, writer2 acked 1092..1107 0 fail, RPO 0 for all 1091 acked rows (small sync fixture); etcd term=24 leader controller. Reboot/recovery: no pgrust auto-start, stale postmaster.pid (dead PID) + pg_control in production → old pgrust crash WAL recovery + clean stop → offline `pg_checksums --check` 955 files/2844 blocks/0 bad; old data 1091 rows max1091 timeline2 no 1092..1107. **Found & fixed real stale-lease restart safety bug**: pre-fix pgrust started alone with stale lease (`term=23 remaining=30000 updated_unix_ms` old) accepted connection/read + BEGIN INSERT ROLLBACK write probe while controller term24 primary (split-brain window); fixed W247 tracker to validate wall-clock freshness (`updated_unix_ms` future>1s invalid, age>=remaining Expired, subtract age before monotonic deadline, wall deadline on unchanged polls) + unit test `ha_tracker_wall_clock_rejects_stale_future_and_suspend_leases` (instaux lib 26 passed; init_small 22); fixed macOS postgres with same stale lease immediately fenced `HA lease expired (term=0 epoch=0)`, rejected read+write `FATAL: database system is fenced`, persisted aux fenced=1, checksums still 0 bad. Rejoin: old PGDATA preserved `pgdata-powerloss-old`; fresh `pg_basebackup` timeline3 to Mac mini; fixed pgrust standby streaming controller rows1107, write rejected read-only, aux standby fenced=false timeline3, supervisor lease standby term24 leader controller, negative promote expected_term24 HTTP409 term_mismatch; controller primary term24 stable. Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w255-macos-powerloss/`, doc `docs/production/ha-macos-powerloss-live.md`; **not production_supported**: one manual power-cut cycle only, no smart plug/PDU/BMC/IPMI/Redfish/cloud STONITH or hardware watchdog, operator-attested marker fence, macOS/APFS not Linux production FS, debug build+manual dylib patch, etcd all on one host, no checkpoint/large-DB/stress matrix, packet loss/clock skew/cert rotation/CRL/HA soak/hosted CI/external audit; native PG18 source of truth |
| W256 | HA data-plane + supervisor hardening: `init_small::instaux` publishes monotonic+wall lease deadlines and connection admission/statement/commit/prepare gates check both (`pg_clock::mono_ms`/`wall_us`) so clock jump/frozen monotonic clock cannot leave writes open before next aux tick; `instaux/src/ha.rs` parser bounds (`lease_ttl_ms <= 3_600_000`, `updated_unix_ms >= 0`) and stale primary lease adopts parsed term/epoch for fence reason (`HA lease expired (term=3 epoch=2)`) while standby remaining=0 keeps term null; new e2e `ha_primary_starting_with_stale_lease_is_immediately_fenced`; `pgrust-ha` check reports `fencing_timeout_may_outlive_lease_ttl` + plan warning for fence timeout >= lease TTL, and pre-`record_last_leader` failure paths skip redundant restore CAS (`restore=false`); validation instaux lib 26, init_small lib 22, ha_supervisor 28 integration, instaux e2e **14/14 PASS** (macOS arm64 debug binary + Homebrew PG18.7), clippy/fmt/doc-paths/script-lint/security-ratchet; code/e2e only, no new hardware run; runtime keepalive during long fence still open; pgrust HA remains `production_supported=false` |
| W257 | HA observability: `instaux/src/ha.rs` exposes `LeaseStatus` snapshot (`valid/block/role/term/epoch/remaining_ms/wall_remaining_ms`) to `/v1/status` `ext.ha_lease_*` (only when `pgrust.ha_lease_file` configured) and native `/metrics` 7 optional `pgrust_instance_aux_ha_lease_*` gauges; aux bridge parses the same ext fields; alerts `PgrustHALeaseInvalid` (valid=0 for 1m) and `PgrustHALeaseExpiring` (valid=1 remaining_ms<2000 for 30s) added (41 rules, 7 groups); dashboard row/panels 65-67 (67 panels, 112 targets, 36 native aux contract); `status_at` surfaces wall-deadline expiry; validation instaux lib **27**, monitoring unittest 17, dashboard validator/self-test, `test_observability_live_drill.sh` 13, promtool 3.17.0 check rules 41 + test rules SUCCESS, clippy/fmt/doc-paths/script-lint/security-ratchet; code/fixture/promtool only, no new live drill/hardware; supervisor/etcd metrics + long-fence keepalive + `pgrust-ha status` still open; pgrust HA remains `production_supported=false` |
| W258 | HA acquisition lease keepalive + pre-`leader_ready` re-verify: `crates/bin/ha_supervisor/src/engine.rs` starts an Engine-owned `LeaseKeepalive` background thread right after the acquisition CAS and runs it across external fencing, aux status/unfence, `POST /v1/promote`, and the promotion poll wait; dedicated `EtcdClient`, candidate-only `/v3/lease/keepalive` every `renew_interval_ms`, never writes lease state/etcd keys or calls aux; stop+join before failure cleanup/final checks/shutdown (RAII Drop), `acquire_keepalive` bounded stats log, spawn/client-init failure logs `acquire_keepalive_unavailable` and keeps fail-closed checks; before final primary state/`leader_ready`, after stopping the thread, synchronous final `lease_keepalive` (TTL > 0) + linearizable `verify_leader_and_term`, failure (`lease_expired_before_leader_ready`/`lease_lost_before_leader_ready`/`leader_key_lost_before_leader_ready`/`leader_verify_failed`) goes through `fail_acquired` (standby, local fence, revoke lease, no `leader_ready`); `tests/common/mod.rs` `MockAux::with_promote_hook`, `tests/leadership.rs` `Node::new_with_lease_ttl` + 5 new regressions (fence keepalive/no publish, fence timeout stops keepalive/fail-closed, promotion-wait keepalive, lease loss during promote, leader-key loss before `leader_ready`); validation **33 integration tests** (config/lease 5, etcd 4, fencing 4, leadership **16**, tls/aux/cli 4), fmt `--check`, clippy `--all-targets -D warnings`, doc-paths, script-lint, workspace-deps, security-ratchet, `git diff --check`; offline fake-etcd/mock-aux only, no new live slow-fence/promote/etcd-partition/hardware run; steady-state leader keepalive, supervisor/etcd metrics, `pgrust-ha status`, etcd ops remain open; pgrust HA remains `production_supported=false` |
| W259 | Single-node support matrix + read-only preflight: `docs/production/single-node-support-matrix.md` freezes the v0.4-beta single-node deployment shape/non-scope (PG18.6 compat/`PGRUST_FORMAT` v1, UTF8-only, systemd/supervisor baseline, `io_method=sync`/`max_stack_depth=60000`, bundled extensions/no C ABI, pgrcolumnar limits, native PG18 backup/PITR path, HA/standby excluded, release-tarball W260 gap); new `scripts/ops/single_node_preflight.sh` checks six pgrust binaries/share + exact `postgres --version`, official PG18 tools major 18/no pgrust, systemd + five backup service/timer/env baselines (rejects `WatchdogSec`, non-false `MemoryDenyWriteExecute`, inline secret `Environment=`, experimental pgrust PITR flags), optional `--backup-env` line parser without source/exec (file/secret owner+mode metadata, active secret-value keys rejected, no secret values/contents printed) and read-only `--data-dir` metadata (`PG_VERSION=18.6`, `PGRUST_FORMAT` fields, `global/pg_control` non-empty, `base/`/`pg_wal/`/`global/`, `standby.signal`/HA lease FAIL, `recovery.signal`/`postmaster.pid` WARN; never reads table/WAL/catalog data contents); `--strict`/`--json`/`--help`, exit 0/1/2; offline `scripts/ops/test_single_node_preflight.sh` **238 passed / 0 failed** wired into `scripts/ci/verify-all.sh --lane script-dry-runs`; `bash -n`, `shellcheck -S warning`, doc-paths, script-lint, `git diff --check`; backup/PITR runbook reconciled with shipped pgrust `pg_checksums`; preflight does not prove online encoding (UTF8 via `psql`/`preflight_upgrade.sh`), backup/RTO/PITR, fsync/power-loss, soak, audit/signing, or HA; release tarball still lacks `scripts/ops`/`deploy`/`docs/runbooks` and official PG18 tools (W260); pgrust stays `v0.4-beta` not production recommended, G0/G1/G2/G4 gates open; W265 correction: pgrust initdb writes PG_VERSION=18 (major marker), not 18.6 (`pg_compat_version=18.6` lives in PGRUST_FORMAT); W259 preflight/docs expectation corrected in W265 |
| W260 | Release tarball operator payload: `scripts/release/build_release.sh` now stages `scripts/ops/` (74 files), `deploy/` (43 files), and `docs/runbooks/` (7 files) beside the six binaries, `bin/share/`, and top-level docs; rejects payload symlinks and missing required preflight/systemd/backup/runbook files; normalizes dirs 0755, executables 0755, other files 0644; writes `BUILD_INFO.json` `payload_dirs: ["deploy", "docs/runbooks", "scripts/ops"]` and layout `bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}, deploy/, docs/runbooks/, scripts/ops/`; in-tarball `SHA256SUMS` covers payload. `scripts/release/smoke_release_tarball.sh` + both inline `.github/workflows/release.yml` smoke steps verify payload dirs/key files, `BUILD_INFO` layout/payload_dirs, payload checksum entries, absence of official PG18 tools, packaged `scripts/ops/single_node_preflight.sh --help`, and `--json --pgrust-dir <missing>` exit 1 with `tool: single_node_preflight.sh` and default `metadata.deploy_dir` resolving `<root>/deploy`. `scripts/release/assemble_release_assets.sh` validates `payload_dirs`/new layout and `MANIFEST.txt` notes operator payload + no official PG18 tools; `test_assemble_release_assets.sh`/`test_build_container_image.sh` fixtures updated (container runtime image still does not copy payload dirs); new `scripts/release/test_build_release.sh` **87 passed / 0 failed** (fixture git repo from real payload dirs + synthetic binaries/share: layout/modes/file counts/bytes, SHA256SUMS, BUILD_INFO, packaged preflight default deploy resolution, byte-identical rerun, missing/symlink payload negatives) wired into `scripts/ci/verify-all.sh --lane script-dry-runs`, `release.yml`, and `release-dry-run.yml`; docs updated (`README.md`, `RELEASE_CHECKLIST.md`, `docs/release/{process,release-artifact-validation,supply-chain-baseline,container-signing}.md`, `docs/runbooks/operations.md`, `docs/production/{single-node-support-matrix,README,GOALS,verification-gaps}.md`); `bash -n`/`shellcheck`/workflow/contract tests/verify-all lint/doc-paths/security-ratchet/`git diff --check` pass. **Limits:** offline fixture-only evidence — no real full dist tarball rebuild/upload/live tarball smoke and no hosted workflow run; historical W57/W157/W160/W166 tarballs are pre-W260 six-binary artifacts and not reused; official PostgreSQL 18 tools, `docs/production/`, and repo-only trees (`scripts/replication`, `scripts/ci`, `crates/`) remain unpackaged (some `scripts/ops` helpers still expect repo paths); pgrust stays `v0.4-beta`, `production_supported=false`, not production recommended; G0/G1/G2/G4 gates open |
| W261 | Real W260-payload tarball rebuild + packaged live smoke on macOS arm64: on clean `32d7a0a702ba4290cd8087e6a1041d3947812057` (docs-only commit on branch) ran native `dist` `main_main/full` build of all six binaries (`cargo build --profile dist --locked --offline --target aarch64-apple-darwin ... --features main_main/full`, `PGRUST_BUILD_ID=32d7a0a`, isolated `CARGO_TARGET_DIR` seeded by CoW clone of W166 `target/` cache — not cold — static RE2 2021-11-01 prefix + local `pkg-config` shim, `CARGO_INCREMENTAL=0`, rc 0 in 6m 46s / `real 406.52 s`); `scripts/release/build_release.sh` (no `--allow-dirty`, `dirty: false`, `source_date_epoch` 1798692037) packaged `pgrust-0.4-beta-macos-arm64.tar.gz` **35,358,482 B**, SHA-256 `b21b44effc6c5dcead761f4ea8672defc6ae4dc374ffd8086edd36f33f8c8e94` with **byte-identical rerun** (`cmp` OK), 748 B `BUILD_INFO.json` (SHA-256 `b54db98a6b82e9f09b46856e26abef38fdc7e9a7ebd7707e5e52a1a44674a936`) carrying `payload_dirs` + W260 layout; tar 1,056 members / 1,013 extracted files / 1,012 `SHA256SUMS` OK / payload 124 files (`scripts/ops` 74, `deploy` 43, `docs/runbooks` 7) / 79 executables / 0755 dirs / 0644 other files / 0 symlinks / 0 official PG18 tools; six Mach-O arm64 linking only system dylibs, linker ad-hoc signed; packaged `smoke_release_tarball.sh --version 0.4-beta --platform macos-arm64 --build-id 32d7a0a` PASS (`SMOKE_OK`: layout/payload/checksums/preflight default-deploy/official-tool absence, six `--version`/`--help`, `initdb`, `pg_controldata` 1800, `pg_checksums` 0 bad/version 1, live SQL/columnar `PostgreSQL 18.6 (pgrust 0.4-beta, build 32d7a0a) on aarch64-apple-darwin, 64-bit`, bounded `pg_waldump`, clean SIGINT); extracted `scripts/ops/single_node_preflight.sh --json --pgrust-dir <root> --pg-bin /Users/nx3/hb/bin` (official PG 18.7 on host, default `deploy` resolution, no `--deploy-dir`) exit 0: 22 PASS / 2 WARN (`backup_env`/`data_dir` omitted) / 0 FAIL, `tool: single_node_preflight.sh`; docs updated (`docs/release/{process,release-artifact-validation,supply-chain-baseline}.md`, `docs/runbooks/operations.md`, `README.md`, `RELEASE_CHECKLIST.md`, `docs/production/{single-node-support-matrix,README,GOALS,verification-gaps}.md`); evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w261-macos-w260-tarball/` and `docs/release/release-artifact-validation.md` §13. **Limits:** local macOS arm64 only, W166 target seed not cold, linker ad-hoc not Developer ID/notarized, no upload/tag/release, no Linux real W260-layout rebuild/smoke, no hosted Actions; official PG18 tools, `docs/production/`, and repo-only trees still unpackaged (some `scripts/ops` helpers still need repo paths); preflight/smoke do not prove online encoding via preflight alone, backup/PITR RTO/RPO, power-loss/fsync, active/72h soak, external audit, or HA; pgrust stays `v0.4-beta`, `production_supported=false`, not production recommended; G0/G1/G2/G4 gates open |
| W262 | Real W260-payload tarball rebuild + packaged live smoke on Linux aarch64/x86_64: from clean `cacf4547c72a2b7fe1dbb030bc2f513878c7d838` (docs-only branch) in digest-pinned Debian 12 builders (`rustc/cargo 1.96.0`) with `--network none`, read-only `/repo` checkout and isolated `CARGO_HOME`/`target` dirs (target seeded by CoW clone from W157/W160 caches — not cold; host `~/.cargo` untouched; disposable `w262-*` containers `--rm`, 0 left) built all six ELF64 binaries with `dist` `main_main/full` (`PGRUST_BUILD_ID=cacf454`, `real` 552.84 s aarch64 native / 803.84 s x86_64 under `linux/amd64` emulation, parallel wall 862 s, all 12 max `GLIBC_2.34`); `scripts/release/build_release.sh` (no `--allow-dirty`, `dirty: false`, `source_date_epoch` 1798694776) produced **byte-identical** reruns: `pgrust-0.4-beta-linux-aarch64.tar.gz` **36,739,563 B** SHA-256 `24cb35ca7f46d4b63ef4684fa054bba3547f255689d256000da1ce0e0b19c131` (`BUILD_INFO.json` 755 B SHA `d368e1e437861eeeaa6d0e85df4756d45f0013428a0c436c868fe7ef8ee9c770`) and `pgrust-0.4-beta-linux-x86_64.tar.gz` **39,590,690 B** SHA-256 `4ceead49ded71b13d98e1a1081b95a981ab0e4fb36b4f0aa5cc74bb2f480048b` (`BUILD_INFO.json` 753 B SHA `6c65bfa3cd2e5f62c57edbec41e3083c015f4012030be9a65dadc88fff65057e`); fresh source SBOM `cargo-cyclonedx 0.5.10` (1,942,179 B SHA-256 `0359c053d0b6ab6e740fa052431fb81de7b3f78e6b960d96606158f0e0249b1f`, CycloneDX 1.5, 1,046 components all in 1,162-package `Cargo.lock`) and `assemble_release_assets.sh --platform linux-aarch64 --platform linux-x86_64` + `--verify-only` + `SHA256SUMS` check PASS; per-tar 1,056 members / 1,013 files / 1,012 checksums OK / 124 payload files / 79 executables / 0 symlinks / modes 0755+0644 / 0 official PG18 tools; packaged `smoke_release_tarball.sh` `SMOKE_OK` in both `postgres` digest-pinned containers (`--network none --user postgres`, live SQL/columnar `build cacf454` on `aarch64-unknown-linux-gnu` / `x86_64-unknown-linux-gnu`) and root→`runuser` builder runs; extracted `scripts/ops/single_node_preflight.sh --json --pgrust-dir <root> --pg-bin /usr/lib/postgresql/18/bin` inside `postgres` (official PG 18.7 tools, default `deploy`) exit 0 on both: 22 PASS / 2 WARN (`backup_env`/`data_dir` omitted) / 0 FAIL, all 9 `tools.pg.*` + all 8 unit/env checks PASS; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w262-linux-w260-tarball/` and `docs/release/release-artifact-validation.md` §14. **Limits:** local Docker on arm64 host (x86_64 emulated, seeded caches), local `dist/` only 2 Linux platforms, no upload/tag/release/hosted Actions, no signing/notarization/provenance attestation, official PG18 tools and `docs/production/` still unpackaged (some `scripts/ops` helpers still need repo paths); preflight/smoke do not prove online encoding via preflight alone, backup/PITR RTO/RPO, power-loss/fsync, active/72h soak, audit, or HA; pgrust stays `v0.4-beta`, `production_supported=false`, G0/G1/G2/G4 gates open |
| W263 | Packaged operator-payload standalone audit + minimal fixes (on extracted W262 `linux-aarch64` tarball, `--network none` arm64 Debian 12 builder as non-root): pre-fix 28/30 `scripts/ops/test_*.sh` suites passed; fixed `scripts/ops/preflight_upgrade.sh` default share fallback to try `<root>/bin/share` before repo `crates/bin/initdb/share` (new `share-fallback` test case, `test_preflight_upgrade.sh` PASS), `scripts/ops/test_wal_archive_crypt.sh` 64-hex check made `mawk`-compatible (182 passed/0 failed), `deploy/ha/pgrust-ha.service` `Documentation=` trimmed to packaged runbook only (HA unit `check_ha_units.sh`/`test_ha_systemd_units.sh` + README/runbook updated to mark repo-only docs), repo-only Python contract tests (`scripts/ops/test_memory_views.py`, `scripts/ops/test_monitoring_dashboards.py`, one `deploy/monitoring/tests/test_dashboards.py` case) now emit explicit SKIP (exit 77 / JSON `status: SKIP` / unittest skip) when run from packaged layout lacking source inputs while repository checkouts keep full checks, and `deploy/monitoring/live_observability_drill.sh` drops host-specific artifact default (requires `--artifact-dir`/`PGRUST_ARTIFACT_DIR` for `--check`/`run`; docs/example neutralized, `test_observability_live_drill.sh` 13/0 asserts no `/Users/` in help). Re-run on overlaid unpacked tree: 29/29 packaged shell suites PASS (`test_single_node_preflight.sh` 238/0; `test_observability_live_drill.sh` 13/0), packaged Python SKIP semantics + `test_monitoring_dashboards.py --self-test` 10/0 + monitoring unittest `OK (skipped=1)`; `scripts/release/test_build_release.sh` extended **87→93 passed / 0 failed** with packaged standalone assertions; payload file counts unchanged (124: 74/43/7); local `verify-all.sh` script-lint/doc-paths/security-ratchet and `git diff --check` pass. **Limits:** audit/fixture-only — no tarball rebuild (W261/W262 artifacts retain pre-W263 payload), no shared CI/hosted run, no new signing/production/HA/data-safety claims; official PG18 tools, `docs/production/`, `scripts/replication/`, `scripts/ci/`, `crates/` still unpackaged and some helpers remain repo-only; `v0.4-beta`, `production_supported=false`, G0/G1/G2/G4 open |
| W264 | Rebuilt W260/W263/W264 payload tarballs + repo-only `scripts/release/check_packaged_payload.sh` (+ `test_check_packaged_payload.sh` 6/0, `test_build_release.sh` 94/0, `verify-all --lane script-dry-runs` PASS) from clean `755441d3c78d09b5de9d281e3933e45911cb5582` on 2027-01-01: fixed repo-only markdown links in packaged runbooks; no Rust/`Cargo.lock` change; `PGRUST_BUILD_ID=755441d`, `source_date_epoch` 1798777314, `dirty: false`, byte-identical reruns, CoW-seeded W262/W261 target caches (not cold). macOS arm64 native `real 710.22 s`: `pgrust-0.4-beta-macos-arm64.tar.gz` **35,361,001 B** SHA-256 `9630049794d1bfc094eab7e15ee452b9bf9f04f8ccfecbdd762d79611b48668d`; Linux Debian 12 builders `--network none` (aarch64 native `real 758.20 s`, x86_64 emulated `real 1171.72 s`, wall 1238 s, all 12 max `GLIBC_2.34`): aarch64 **36,740,222 B** SHA-256 `46c968b9873dfc7a6fb9e48febe4d5498c7d91b52bb01482d142bac5e8dc2ac0`, x86_64 **39,596,524 B** SHA-256 `272aae36809d89626528de43dcdb24b95c01f229ac1086dd0532084cee344788`. Each: 1,056 members, 1,013 files, 1,012 checksums OK, 124 payload files (74/43/7), 876 `bin/share`, 79 executables, 0 symlinks/mode errors/official PG18 tools; fresh `cargo-cyclonedx 0.5.10` source SBOM 1,942,179 B SHA-256 `fc9c00e80da8a1a9de689de2742014305e8ab9dd4b78fc05bda8a7d1d469d95e` (1,046 components); Linux `assemble_release_assets.sh`/`--verify-only`/`SHA256SUMS` PASS (`SHA256SUMS` SHA-256 `506953e55cbb99e8686f46946cc020accc914f5f3bbace4a7a4abc80a3bf141c`). Packaged smoke `SMOKE_OK` all three (macOS host; Linux `postgres` non-root `--network none` and root→`runuser` builders); extracted preflight 22 PASS/2 WARN/0 FAIL all three (Linux official PG18.7 nine `tools.pg.*` PASS, default `/opt/pgrust-extract/deploy`; macOS host PG18.7). New repo-only audit helper full Linux aarch64 41/0 and x86_64 41 passed / 0 failed (all 29 packaged shell suites + Python repo-only SKIP), macOS static 12/0. Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w264-rebuild-payload/`, `docs/release/release-artifact-validation.md` §16. **Limits:** local host/Docker only (x86_64 emulated, seeded caches, macOS linker ad-hoc not Developer ID/notarized), no upload/tag/release/hosted/signing/provenance, official PG18 tools/`docs/production/`/repo-only trees unpackaged (root README still references repo-only docs), some helpers repo-only; no production/HA/data-safety proof; `v0.4-beta`, `production_supported=false`, G0/G1/G2/G4 open |
| W265 | Online single-node preflight + real systemd PID1 single-node deployment/acceptance/backup/restart live drill: `scripts/ops/single_node_preflight.sh` adds opt-in `--online` read-only check (one `SELECT` batch via official PG18 `psql -X -w -A -t -F '\|' -v ON_ERROR_STOP=1`; 9 `online.*` checks: connection, version banner PostgreSQL 18.6/pgrust 0.4-beta, server_version 18.6/180006, UTF8 + zero non-UTF8 DBs, data_checksums=on, not in recovery, io_method=sync, max_stack_depth 60000/60000kB, pgrust.ha_lease_file unset; default host /run/pgrust:5432 user/db postgres, env/flag overrides; no password on argv, no credential output; JSON metadata `online`/`online_host`/`online_port`/`online_user`/`online_db`); fixes W259 `data_dir.pg_version` expectation from 18.6 to major marker `18` (18.6 compat lives in `PGRUST_FORMAT` `pg_compat_version=18.6`, matching `preflight_upgrade.sh`); `test_single_node_preflight.sh` **317 passed / 0 failed**. New repo-only `scripts/ci/single_node_systemd_drill.sh` + `test_single_node_systemd_drill.sh` (**74 passed / 0 failed**; wired into `verify-all.sh --lane script-dry-runs`, help updated to 317+74): root Linux systemd-PID1 container/VM drill installs tarball to /opt/pgrust (`--replace-install` required for existing tree), creates postgres user/0700 PGDATA, initdb, installs service/env + ephemeral 0600 secret metadata (contents never logged), offline strict preflight, systemd start + unit properties, online preflight, heap+pgrcolumnar tables, official PG18 `backup_logical.sh --encrypt none` + `restore_drill.sh --mode local`, SIGHUP, kill -9 crash-restart RTO, stop/start RTO, final `pg_checksums --check`, JSON report; `--preflight-script` overlay recorded in report metadata. Live disposable privileged arm64 Debian 13 container (systemd 257.13 PID1, `--network none`, official PG18.7, image `db1798deaaef...`) with W264 Linux aarch64 tarball (36,740,222 B, SHA-256 `46c968b9...dc2ac0`, `build 755441d`, pre-W265 payload) + W265 preflight overlay: **18 PASS / 0 FAIL** (`SINGLE_NODE_SYSTEMD_DRILL_RESULT=PASS`), offline preflight strict 37/0/0, start 222 ms (MainPID 1009), online preflight 45 PASS/1 expected WARN (`data_dir.running`)/0 FAIL with 9/9 online checks, version `PostgreSQL 18.6 (pgrust 0.4-beta, build 755441d) ... aarch64-unknown-linux-gnu`, heap 42/903 + pgrcolumnar 1000/1001000, backup 6,179 B/139 ms/mode 0600, native PG18 restore `RESTORE_DRILL_OK` 3,871 ms tables=2, SIGHUP same MainPID, kill -9 restart 5,709 ms `NRestarts=1` (post-backup row persisted 43/946), stop 39 ms + start 224 ms, pg_checksums 1,257 files/3,838 blocks/5 columnar/0 bad/version 1; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w265-single-node-live/`; disposable container removed. **Limits:** local privileged arm64 container only (not real host/VM/x86_64/hosted CI); W264 tarball is pre-W265 payload and the drill overlaid W265 preflight (W264 tarballs do not contain W265 changes); repo-only drill not packaged; restore is native PG18 logical restore (not pgrust, no PITR/WAL archive/encryption/offsite/production RPO/RTO claim); small fixture, no power-loss/fsync, workload/soak, HA/fencing, signing/audit/production proof; `v0.4-beta`, `production_supported=false`, G0/G1/G2/G4 open |
| W266 | Rebuilt W265-payload release tarballs + overlay-free systemd single-node drill: built macOS arm64 / Linux aarch64 / Linux x86_64 tarballs from clean commit `ebf0b68864` (`dirty: false`, `PGRUST_BUILD_ID=ebf0b68`, `source_date_epoch=1798786486`, isolated `CARGO_HOME`, seeded target caches, `--network none` Linux builders): macOS 35,367,295 B SHA-256 `b0158325...499df1`, aarch64 36,748,607 B `bbe24693...2cea2d6`, x86_64 39,598,129 B `1cec903c...de8cd65`; all 1,056 members, 1,013 files + 43 dirs, 1,012 in-tarball SHA256SUMS, 124 payload (74/43/7), 876 bin/share, 79 executables, 0 symlinks/0 wrong mode/0 official PG18 tools; byte-identical rerun `cmp` OK; `SMOKE_OK` all three (`build ebf0b68`), extracted preflight 22 PASS/2 WARN/0 FAIL against official PG18.7; W265 payload files blob-identical to build commit in every tarball (`single_node_preflight.sh` `7d5738e7...b71412`, `test_single_node_preflight.sh` `5733c1a8...4ccc4cde`, runbooks); source SBOM 1,942,179 B SHA-256 `f2f1e9af...a9979` (CycloneDX 1.5, 1,046 components; `Cargo.lock` unchanged 1,162 pkgs); assemble + `--verify-only` + `sha256sum -c` PASS (`SHA256SUMS` `86ceb0b9...14a4cf5`, `MANIFEST.txt` `af6f9620...ca695d`); `check_packaged_payload.sh` Linux aarch64 **41 passed / 0 failed**, Linux x86_64 **41 passed / 0 failed** (all 29 packaged shell suites incl. 317-case `test_single_node_preflight.sh` as non-root `tester`), macOS static **12 passed / 0 failed**. Repo-only `scripts/ci/single_node_systemd_drill.sh` reran in disposable privileged arm64 Debian 13 container (systemd 257.13 PID1, `--network none`, official PG18.7, `--replace-install`) against the W266 aarch64 tarball with **no `--preflight-script`** (`preflight_script_overlay: ""`, `preflight=bundled`, installed preflight SHA == repo `7d5738e7...`): **18 PASS / 0 FAIL** (`SINGLE_NODE_SYSTEMD_DRILL_RESULT=PASS`, `08:32:44Z`–`08:32:58Z`), offline preflight strict 37/0/0, start 221 ms (`MainPID=1008`), online preflight 45 PASS/1 expected WARN (`data_dir.running`)/0 FAIL with 9/9 online checks, version `PostgreSQL 18.6 (pgrust 0.4-beta, build ebf0b68) on aarch64-unknown-linux-gnu, 64-bit`, heap 42/903 + pgrcolumnar 1000/1001000, backup 6,179 B/180 ms/mode 0600 SHA-256 `3de5e9e0...f91644`, native PG18 restore `RESTORE_DRILL_OK` 3,289 ms tables=2, SIGHUP same MainPID, kill -9 crash restart 1008→2465 in 5,671 ms `NRestarts=1` (backup age 4,364 ms; post-backup row `43|946`), stop 117 ms + start 228 ms (`MainPID=2569`), `pg_checksums --check` 1,257 files/3,838 blocks/5 columnar/0 bad/version 1; bundled 317-case suite as `postgres` **317 passed / 0 failed** (suite must run non-root: preflight rejects root-owned fixtures). Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w266-rebuild-payload/` and `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w266-single-node-live/`; disposable container removed; repo W266 commit touches only repo-only docs so repository payload stays byte-identical to W266 tarballs. **Limits:** local host/Docker evidence only (x86_64 emulated, seeded caches, macOS linker ad-hoc), no upload/tag/release/registry/signing/notarization/provenance/hosted CI; official PG18 tools and repo-only trees unpackaged; drill is one local container small fixture (no real host/VM, power-loss/fsync, workload/soak, HA/fencing, or production proof); restore is native PG18 logical restore only; `v0.4-beta`, `production_supported=false`, G0/G1/G2/G4 plus 72h G3 soak gates remain open |
| W246 | Clean 24 h 3,000-idle Linux x86_64 VPS soak: local `dist`/`main_main/full` artifact from `2e28f540c6` (`postgres` SHA-256 `826de9ed...`), fresh Ubuntu 24.04 VPS (2 vCPU ~3.8 GiB, unprivileged `pgrustlab`), `soak_long.sh` 3,000 idle / 0 active / 30s ramp×10 / 24h hold / 30s samples / 300s checkpoints, default thresholds unchanged; **PASS** all 7 checks: 2,892 rows / 86,676 s, cadence `max_gap_s=31` `/gaps=0/missed=0`, 289 checkpoints, 0 errors/timeouts/cancels/sampler/server, RSS baseline 387.121 / peak 3,154.344 / steady 2,566.438 / end 2,187.988 MB, **0.7264 MB/conn** (limit 1.0; peak-delta 0.9224), slope **−3.428 MB/h** (R² 0.0860, 2,881 hold points), PSS peak 3,145.363 MB, clean shutdown; local `soak_report.py` re-analysis matches `summary.json`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w246-vps-clean-soak/`, doc `docs/production/soak-linux-results.md` W246; limits: 24h only (not 72h G3/5k/active/OLTP/multi-run/hosted CI/signed release/native PG18 comparison), single VPS loopback; VPS4 temporary data/artifact/key cleaned |
| W243 | Offsite/WORM provider contract + manager/local reference provider/fake WORM fixture: `docs/production/offsite-worm-provider-contract.md`, `scripts/ops/offsite_worm.sh`, `scripts/ops/offsite_worm_local_provider.sh`, `scripts/ops/test_offsite_worm_fixture_provider.sh`, `scripts/ops/offsite_worm_lib.sh`, `scripts/ops/offsite_worm_json.pl`, `scripts/ops/test_offsite_worm.sh`; docs (`backup-restore-pitr.md`, `{GOALS,README,verification-gaps}.md`, root `README.md`) | W243 offsite/WORM provider contract v1: provider CLI `<provider-cmd> <subcommand> --config FILE` (`put`/`stat`/`get`/`list`; operator-owned mode-0600 non-symlink config, JSON or key=value, credential refs/env chains never argv/logs/stdout; `--provider-command PATH` or explicit `--provider-command-arg` argv list; no eval/word-splitting; timeout/bounded stdout 64KiB/stderr suppressed; strict JSON schemas `pgrust-offsite-worm-provider-result-v1`, `journal-v1`, `report-v1`, `status-v1`; write-once/conditional put, idempotent exists, conflict failure, stable version_id, exact sha256/bytes, retention COMPLIANCE/GOVERNANCE proof; local 0444/append-only reference always `object_lock_mode=none`/`retain_until_utc=null`/`worm_proven=false` and NOT WORM). Manager `offsite_worm.sh`: validates W203/W210/W214/W230 immutable offsite dirs (`immutable-manifest.tsv` v2/v3, logical/WAL/basebackup formats, sidecars/companions, no symlinks/unsafe paths/extra files/write bits), `ship` default dry-run no provider calls/journal writes, `--apply` sorted recursive keys prefix+relative path, proof validation (key/sha/bytes/mode/retention >= S now+Dd-300s tolerance/version/worm), append-only fsynced mode-0600 JSONL journal preserving lines, atomic mode-0600 report, partial failure journal run FAIL/report FAIL/nonzero, `verify` read-only stat+get+sha/bytes/private temp cleanup/proof, `status` journal summary, `list-remote`, `--require-worm` rejects false/none/missing/expired/short and defaults ship requested mode COMPLIANCE. Offline `test_offsite_worm.sh` **300 passed** host + container (bash -n/shellcheck clean): dry-run no calls/writes, source validation negatives, config/command/journal/report security, local provider contract direct/JSON config/tamper, manager ship/verify local + idempotent/journal preserve/status, fake WORM COMPLIANCE/GOVERNANCE/require-worm pass/reship exists, short/expired/false-proof/mode-none/null-retention/malformed/extra-stdout/missing-field/nonzero/corrupt-get/conflict/partial failure/secret-stderr/argv no-secret/timeouts, verify tamper/missing/short/expired/proof negatives, list-remote, report/journal 0600. Live disposable arm64 `postgres:18 --network none --user postgres` (PG18.7/OpenSSL 3.5.10/Perl 5.40.1): generated real encrypted artifacts with W230 independent MAC key `w243-live-mac-1` + immutable offsites (basebackup v3 24,606,752 B, WAL archive 5 objects incl `.backup`, logical dump 1,616 B), native offsite verify PASS, dry-run no writes, shipped/verified all three sources to local reference provider (worm_proven=false/NOT WORM warning, PASS) and to **local fake/stub WORM fixture** COMPLIANCE+30d retention (worm_proven true/version_id/retain PASS with `--require-worm`), verified fetch sha/bytes, negatives: local --require-worm rejected, tampered remote, missing remote, mode_none/expired/short/false_proof/malformed fail closed, overwrite conflict remote unchanged/no journal success, partial failure stored=3/failed=1/skipped=1 run FAIL, journal/report/config modes 0600, secret sweep clean (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w243-offsite-worm-contract/`); limits: contract + local reference + local fake/stub WORM fixture only, no real cloud S3/Object Lock/credentials/cloud WORM certification (W244 fake-AWS adapter + manager integration PASS, real cloud not run), backup scripts still have no remote transport, no deletes/retention expiry/automatic re-upload rotation, test wired into `script-dry-runs`, prior gaps unchanged |

| W242 | KMS/HSM key rotation lifecycle for encrypted backup stores: `scripts/ops/backup_keyring.sh` + `scripts/ops/test_backup_keyring.sh` (**145 offline cases PASS**), `docs/production/kms-hsm-key-rotation.md`, docs (`backup-restore-pitr.md`, `{GOALS,README,verification-gaps}.md`, root `README.md`) | Non-secret owner-only `pgrust-backup-keyring-v1` TSV keyring (refs-only `key_id`/roles `encryption-passphrase`/`kms-envelope`/`mac-key`/`mac-kms`/provider file or command+envelope/status `active`/`retiring`/`retired`/timestamps/notes; 0600 non-symlink; rejects secret-looking fields/traversal/loose refs/duplicate ids; commands not run in `check`/`status`/dry-run); read-only `status` classification/unknown+retired refs/active+retiring/immutable+offsite counts (`pgrust-backup-keyring-status-v1`); fail-closed `verify-all` mixed epochs (tries active/retiring passphrase entries for unrecorded v2, exact `kms_key_id`/`mac_key_id` match, invokes `basebackup_crypt.sh verify`, `wal_archive_crypt.sh verify`, `backup_logical.sh --offsite-verify-immutable` where uniform + read-only local logical verification, decrypt-to-`/dev/null` key checks, rejects missing/wrong/retired/ambiguous/tampered/v2-v3 mismatch/immutable-manifest errors; `pgrust-backup-keyring-verify-v1`); batch local logical `kms-envelope` `rekey-logical` via `rekey_backup_envelope.sh` (dry-run default, `--apply --confirm-rotation`, optional independent MAC file/KMS hook rotation, immutable/offsite refused, idempotent already-new, ciphertext/.sha256 unchanged, batch `.meta` rollback; `pgrust-backup-keyring-rekey-v1`); safe `retire` (read-only plan default, refuses if any artifact refs/needs/verifies key or verification fails, `--apply --confirm-retire` atomic keyring status rewrite mode 0600 fsync, never deletes key files/commands; `pgrust-backup-keyring-retire-v1`); live disposable arm64 `postgres:18 --network none --user postgres` (PG18.7/OpenSSL 3.5.10/Perl 5.40.1, no python3): real KMS-envelope logical + passphrase/MAC-hook WAL `archive_command` + basebackup epoch1/epoch2, `status`, `rekey-logical` dry/apply/idempotent (kms-1->kms-2, mac-1->mac-2, ciphertext/.sha unchanged), immutable offsite rekey refused, `verify-all` **21/21** mixed artifacts PASS, `retire` refused for old refs + separate safe retire PASS (key material retained), wrong/missing key FAIL reports, 7 fail-closed negatives, secret sweep PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w242-keyring-rotation/`); limits: manual operator keyring/rotation no automatic scheduler/expiry enforcement, no built-in external KMS/HSM/cloud client (operator hooks/key files only), AES-256-CBC/PBKDF2 + W226/W230 MAC (no AEAD/GCM), immutable/offsite WORM artifacts cannot be rekeyed in place (forward epoch rotation), WAL epoch dirs per MAC key id, keyring file integrity not authenticated/HSM-backed, no cloud WORM/transport/real HSM validation, single arm64 small container run, prior gaps unchanged |
| W235 | Real systemd PID1 encrypted PITR timer live-fire: `scripts/ops/pitr_encrypted_cadence.sh` (restore_command via `/bin/sh` for noexec `/tmp`/PrivateTmp), `scripts/ops/test_pitr_encrypted_cadence.sh` (325/325), `deploy/backup/pgrust-pitr-encrypted-verify.service`/`.timer` live-fired, docs (`backup-restore-pitr.md`, `pitr-pgrust-live-results.md`, `{GOALS,README,verification-gaps}.md`) | Real systemd PID1 encrypted PITR timer live-fire (W235): fixed a noexec-`/tmp` `restore_command` bug (`pitr_encrypted_cadence.sh` now invokes `restore_wal.sh` via `/bin/sh`; `test_pitr_encrypted_cadence.sh` 325/325) and fired the installed repo service/timer under real systemd 257 PID1 in a disposable privileged arm64 `postgres:18` container (native PG18.7 fixture with encrypted WAL/basebackup + local immutable 0444 offsites, ephemeral passphrase never logged; container-only rapid-fire timer drop-in, static `OnCalendar=*-*-* 04:10:00`/`Persistent=true` unchanged): timer-triggered PASS #1 (report/history 0600, full drill, timeline 2, RTO 1s/recovery 1s, age 11s/RPO 3s) + auto rerun PASS #2 + manual start PASS #3; wrong-passphrase and corrupt-basebackup timer runs failed closed exit 1 with FAIL report/history, timer stayed active/rescheduled (auto retry #5), no fixture mutation/secret leak; gated pgrust-source env (`--mode pgrust --experimental-pgrust-pitr --pgrust-bin ...`, W199 pgrust 0.4, 22 `.pgrc` parts, events=4000) also fired PASS #1/#2 (`experimental=true`, `production_supported=false`, RTO 4s/recovery 2s); evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w235-systemd-pitr-timer/`; limits: disposable privileged container/systemd not real host/VM, rapid-fire drop-in only in container, single-host arm64, no x86_64/hosted CI; passphrase-only AES-CBC/PBKDF2+W226 MAC no AEAD/KMS/cloud WORM; pgrust beta/gated experimental `production_supported=false`, native PG18 remains production. |
| **W4** | `SECURITY.md`, `deny.toml`, `docs/security/threat-model.md`, `docs/security/hardening.md`, `deploy/security/pg_hba.conf.template`, `deploy/security/postgresql.hardening.conf` | Static baseline; fill SECURITY.md placeholders; run online cargo-deny/cargo-audit; live TLS/auth/hardening validation; external audit absent. |
| **W5** | `deploy/monitoring/healthcheck.sh`, `deploy/monitoring/alerts.yml`, `deploy/monitoring/queries.sql`, `docs/runbooks/observability.md`; W178 `live_observability_drill.sh`, `live_observability_check.sh`, `tests/alerts_unit_tests.yml`, `scripts/ops/test_observability_live_drill.sh` | Live Linux Docker validation W58/W101/W178 (healthcheck/watcher/exporter/Prometheus/mTLS native `/metrics`, 39 promtool alert unit tests); contract metrics still need external exporter/textfile/log pipeline at runtime, no always-on built-in metrics/health HTTP endpoint (optional off-by-default mTLS `instance_aux` only); W195 live-validated real node_exporter textfile scrape (watcher exit_code 0/2), Alertmanager firing+resolved webhook (test-copy `for: 0s`, prod `for: 2m`), and standby replication metrics (streaming=1/lag/WAL-receiver=1) in the same loopback Docker drill; W217 adds statically validated Grafana dashboard artifacts (`deploy/monitoring/dashboards/pgrust-overview.json`, provisioning example, README, stdlib validator/self-tests); live Grafana server/render, multi-host/clean-host, x86_64/hosted CI, real notification receivers open. |
| **W6** | `scripts/replication/preflight.sh`, `scripts/replication/logical_drill.sh`, `scripts/replication/physical_failover_drill.sh`, `scripts/replication/ha_splitbrain_drill.sh`, `scripts/replication/sync_replication_drill.sh`, `scripts/replication/test_replication_drills.sh`, `docs/runbooks/replication-failover.md`, `docs/production/replication-live-results.md` (W25/W125/W127/W140/W142/W148/W150) | Live macOS W25 and Linux W125/W127/W140/W142/W148/W150 results recorded: logical subscriber, physical streaming, experimental pgrust promotion/timeline bump/post-promote writes+checksums, bounded reconnect/stress, automated TLS/SCRAM drill, gated split-brain/fencing characterization, and synchronous replication (priority/quorum, on/remote_write/remote_apply, replay pause, SyncRep cancel, dead standby blocking, acked-commit RPO=0 across promotion, native PG18 primary -> pgrust sync standby, bounded sustained soak with pause/restart faults, pgrust primary -> native PG18.7 sync standby, W150 cascading async-only sync standby + repeated timeline 1->2->3 promotion chain, 120 s trust / 60 s TLS soak, W163 single-host quorum+fencing simulation, W167 real kernel netns/veth/tc netem/iptables DROP partition drill with live PASS in privileged disposable container, W170 experimental automatic failover state machine with local process-stop fencing only: positive fence-confirmed-before-promote, NO_MAJORITY/stale-epoch/FENCE_UNCONFIRMED refusals, rebuild/rejoin, live PASS; W181 multi-container Docker HA/quorum/container-stop fencing drill with real container network partition, container_stop fence confirmed before promote, client retry, rebuild/rejoin and NO_MAJORITY/STALE_EPOCH/FENCE_UNCONFIRMED refusals, live PASS single Docker host only); promotion/failover remains gated/experimental, HA fencing/quorum manager/automatic failover/production sync HA/multi-host network load/long-duration soak/release/x86_64/CI wiring and advanced logical features remain open; native PG18 remains source of truth. |
| **W7** | `docs/architecture/format-and-upgrade-policy.md`, `docs/runbooks/upgrade.md`, `scripts/ops/preflight_upgrade.sh`, `scripts/ops/logical_upgrade.sh`, `scripts/ops/native_pg_migrate.sh`, `scripts/ops/test_native_pg_migrate.sh`, `scripts/ops/apply_replication_plan.sh`, `scripts/ops/test_apply_replication_plan.sh` | Policy open questions partly resolved (W173 v0.3.1→v0.4 uses v0.3 server + official PG18 pg_dump; W174 native logical interop resolved; W177 metadata/globals closure resolved for both scripts; format-spec docs/extension lifecycle/cross-version marker bump remain open); W173 recorded real v0.3.1→v0.4 logical upgrade, direct-start refusal, columnar handling, failed-restore safety and same-format swap/rollback; W174 native PG18.7 <-> pgrust 0.4 logical migration live-validated (non-UTF8 refusal, columnar fail-closed default/`--convert-columnar-to-heap`, `--globals`); W177 live-validated `--globals --metadata` fidelity (roles/role settings, DB owner/ACL/comment/settings, schema/table/view/sequence/function owners/grants/comments, publications, LOs/extensions) both directions plus fail-closed guards for non-default tablespaces, replication slots/subscriptions (38 offline tests then); W191 adds explicit `--tablespace-map/--tablespace-dir` placement migration and redacted 0600 slot/subscription manifest plans (manual recreate, never auto-copied), live-validated both directions with 68 offline tests; W202 adds semi-automatic `apply_replication_plan.sh` (slots then subscriptions, idempotent/fail-closed, conninfo only from mode-0600 file/stdin, check/dry-run/report-json, live-validated on native PG18.7 target+source incl. active subscription streaming, still requires operator secrets file/resync/publisher cleanup); W224 adds opt-in `--wait-sync-timeout`/`--require-worker-healthy`/`--max-lag-bytes` health/initial-sync/lag wait with fail-closed timeout/unsupported-catalog reports (`sync`/`subscription_sync`), pgrust 0.4-compatible simple stats queries, 148 offline tests, live-validated native and pgrust 0.4 targets; W233 adds `cleanup_replication_plan.sh` explicit `--confirm-cutover` post-cutover target-subscription/publisher-slot cleanup with preflight active-worker/slot/transaction refusal, bounded wait, idempotent rerun and atomic 0600 report (134 offline tests; native PG18.7 TLS/SCRAM live small fixture); automatic subscriber resync and production cutover/TLS/password-login (drill-passed, small-scale)/large-scale/x86_64/hosted CI remain **NEEDS-VERIFICATION**. |
| **W8** | `scripts/soak/connection_soak.sh`, `scripts/soak/soak_report.py`, `scripts/soak/soak_long.sh`, `scripts/soak/linux_container_soak.sh`, `scripts/soak/soak_ci_report.py`, `scripts/soak/test_soak_long.sh`, `.github/workflows/soak-ci.yml`, `docs/production/soak-and-connection-testing.md` | Harness/methodology + offline dry-run/status/collect/interrupt/report self-tests; W145 adds bounded weekly+manual hosted soak lane (10m default, 1k idle + 64 active, disposable `postgres:18`, report-only thresholds by default, `soak-report` artifacts; local Docker validation only, hosted dispatch pending; NOT a 24h/72h replacement); W133 added `soak_long.sh`/`linux_container_soak.sh` and started a detached 24h Linux 5k-idle soak, which was gap-tainted (960s host/VM suspend) and ended early (~1h30m) when OrbStack VM slept/restarted (output preserved under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/`); W139 hardened the wrappers, wired offline tests into `script-dry-runs`, and started run `w139-soak-24h-clean` under host `caffeinate`, which `pmset -g log` later showed was gap-tainted by Clamshell Sleep at 02:39:34Z–06:22:43Z (13,389s sleep episode; `max_gap_s=13349`) despite caffeinate; W169 adds `host_wake_guard.sh` preflight/watch/verify-log and offline `test_host_wake_guard.sh` wired into `script-dry-runs` (owner must fix lid/AC or use dedicated wake-safe host before clean rerun); no completed clean 24–72h result; 5k Linux and 24–72h gates open; ≤1 MB target and RSS creep open. |
| **W9** | `docs/production/columnar-readiness.md`, `docs/production/columnar-test-plan.md`, `crates/backend/access/pgrcolumnar/pgrc_qa/tests/dml_compaction.rs`, `crates/backend/access/pgrcolumnar/pgrc_qa/tests/pgrc_qa_suite.rs` | Not compiled/executed in this checkout; runtime/columnar e2e/backup/PITR/replication/soak paths **NEEDS-VERIFICATION**; W215 later added tests and live SQL differential for MERGE and ON CONFLICT DO NOTHING on plain pgrcolumnar tables; ON CONFLICT DO UPDATE/arbiters and routed/partitioned/triggered MERGE remain unsupported. |
| **W10** | `docs/architecture/extension-and-compatibility-adr.md`, `docs/compatibility-matrix.md`, `docs/production/ecosystem-gap-analysis.md` | ADR Option B proposed pending ratification; bundled extension catalog/per-extension maturity not built; matrix retains `To verify` where no live run exists. |
| **W11** | `scripts/bench/reproducible_bench.sh` (v1.1 p99/rows/timed-output verification/OLTP storage metadata), `benchmarks/queries/README.md`, `benchmarks/queries/fixture.sql`, `benchmarks/queries/queries/`, `benchmarks/queries/expected-checksums.json`, `benchmarks/queries/expected-results/`, `benchmarks/README.md`, `docs/production/performance-gates.md`; W189 `scripts/bench/bench_gate.sh`, `bench_runner.sh`, `bench_gate_report.py`, `test_bench_gate.sh` (76 offline cases wired into `script-dry-runs`), `benchmarks/baselines/linux-arm64-smoke.json`, `.github/workflows/performance-bench.yml` | W189 bounded local smoke gate + local Observed reference baseline (shared arm64 host, W168 artifact) + offline tests + actionlint-validated gated/manual workflow; two live Docker runs recorded (`docs/production/benchmark-baseline-results.md`, evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w189-bench/`), Run 2 variance honest (report-only default, noisy/incomparable skipped). Still open: dedicated pinned runner + calibrated rolling baseline, x86_64 baseline, hosted workflow dispatch (Actions disabled HTTP 422), production SLA, full ClickBench/TPC-H/TPC-DS/TPC-C/ClickHouse/PGO reproduction; README performance claims remain **unverified**; pgrust full benchmark runtime path **NEEDS-VERIFICATION** beyond local arm64 synthetic smoke. |
| **W12** | `.github/workflows/release.yml`, `scripts/release/build_release.sh`, `docs/release/process.md`, `docs/release/supply-chain.md`, `RELEASE_CHECKLIST.md`, `CHANGELOG.md` | Scaffold only, not run here; GA blockers: macOS signing/notarization, SBOM, provenance, pinned cargo-audit, Docker publish/digest automation, tuned/PGO artifacts, glibc floor verification. |

### Cross-cutting reconciliation notes

- **SQL_ASCII vs UTF8-only:** the Baseline bullet above ("server encodings
  limited to UTF8/SQL_ASCII") records the planning-time state. The 2026-09-16
  §11 Addendum in `docs/design/carve-ratifications.md` (owner ruling) and
  `README.md` ("Upgrading"/"What's new in v0.4-beta") make **UTF8 the only
  accepted server encoding**: SQL_ASCII and all other non-UTF8 server encodings
  are refused at `CREATE DATABASE` (including inherited templates) and at
  connect time. Code guards are cited in the addendum (`server_encoding_gate`
  in `crates/backend/commands/dbcommands/src/createdb.rs` and
  `unsupported_database_encoding_error` in
  `crates/backend/utils/init/postinit/src/lib.rs`). Docs under `docs/`,
  `docs/runbooks/`, root `SECURITY.md`, and `CHANGELOG.md` were reconciled to
  UTF8-only (W14 follow-up). The carve pin script
  `scripts/utf8-only-ratification-e2e.sh` is still absent from this checkout,
  so behavior remains documentation/code-fenced, not re-run here.
- **Verification boundary:** nightly/verify-all lanes are *wired*, not shown
  green here; `docs/production/verification-gaps.md` remains the authoritative
  inventory of missing/miswired verification assets. No live runtime evidence
  was added by this documentation sync.
- See `docs/production/README.md` for the single index/dashboard of docs,
  runbooks, scripts, deploy templates, workflows, and benchmark/soak/columnar
  assets.

---

## Phase 2 productization goals (W41+, 2026-12-22)

Starting from the live-verified baseline (macOS arm64 dev build; 112 upstream
SQL regression tests 98 PASS / 14 FAIL; isolation runner restored; fault,
replication, upgrade, soak, psql, security-ratchet and observability
foundations in tree), Phase 2 targets a **production-candidate Linux release
for the analytical-replica wedge** before expanding to a bounded primary.

Priority order stays: **data safety > correctness > operations/security >
performance > feature breadth**. No claim counts until it runs on Linux and in
CI.

| Goal | Objective | Exit gate |
|---|---|---|
| **G5 — Correctness parity closure** | Triage and close or explicitly carve all remaining SQL regression failures; finish full isolation schedule on a non-sleeping Linux host; decide `sysviews Caller tuples` and parallel-aggregate semantics; stage missing conversion/extension modules (`utf8_and_euc_kr`, `injection_points`) via build features or explicit exclusions | Linux CI runs SQL regression smoke (≥ baseline 98/112, no unexplained failures) and full 510-test isolation schedule; every divergence classified as fixed / carved / accepted with reason; new Rust fixes have regression tests |
| **G6 — Linux build, release artifact, and CI execution** | Prove Linux arm64/x86_64 fast-profile build and full (`main_main/full`) release build in a clean container/runner; run `live-pgrust-drills.sh` (`core,columnar,health,supervisor,backup-restore`) against the Linux binary; validate release tarball layout/checksums/glibc floor and Docker image build | Clean-container Linux build + live smoke green with report artifact; release tarball built by `scripts/release/build_release.sh` and validated; `.github/workflows/live-smoke.yml`, `nightly.yml`, `macos.yml` have first real run evidence or documented runner fixes |
| **G7 — Operations and crash-resilience closure** | Real Linux crash/restart drills under `pgrust-supervisor.sh` and systemd unit (SIGKILL, panic/abort, core dump/artifact capture, restart backoff); extend fault-injection matrix to ENOSPC/EIO/fsync/power-loss where feasible; validate pgrust PITR/basebackup experimental path and cross-version upgrade/format marker policy | Documented Linux drill results for supervisor/systemd restart + crash artifacts; fault matrix gaps reduced or clearly hardware-lab-blocked; backup/restore/PITR/upgrade drills repeatable on Linux with recorded RTO/RPO; format/version drift decision implemented or tracked |
| **G8 — Scale, performance, and security closure** | Linux connection soak (5k idle/active, 24–72h, PSS), analyze `step-gap`/ledger overdraw diagnostics, phase-aware memory reporting; run reproducible benchmark baseline vs native PG18; run online cargo-deny/audit baseline, reduce top unsafe/panic offenders, draft SBOM/signing/supply-chain implementation | Linux 5k connection test + 72h soak report (RSS floor/slope, errors, latency); benchmark report + CI trend gate; cargo-deny/audit baseline green or exceptions justified; unsafe/panic ratchet reduced in at least planner + gravity/fn with no increase elsewhere; SBOM/signing implementation plan approved |

### Phase 2 workstreams

| ID | Workstream | Priority | Depends on | Primary outputs |
|---|---|---|---|---|
| W41 | SQL regression failure triage + low-risk fixes/policy | P0 | — | docs/production/sql-regression-triage.md, targeted fixes/tests, accepted-divergence policy |
| W42 | Linux clean-container build + live smoke + release tarball | P0 | — | docs/production/linux-build-live-results.md, Linux binaries/report, build fixes/workflow updates |
| W43 | Supervisor/systemd live crash-restart drill + pgrust PITR experimental | P0 | W42 binary (or local rebuild) | docs/production/supervisor-live-results.md, docs/production/pitr-pgrust-live-results.md, fixes |
| W44 | Fault-injection lab expansion (ENOSPC/EIO/fsync/power-loss) | P1 | W21/W28 | docs/production/fault-injection-lab.md, harness extension / explicit hardware-lab plan |
| W45 | Linux connection soak (5k, 24–72h) + step-gap/ledger diagnostics | P1 | W42 binary | docs/production/soak-linux-results.md, diagnostics, fixes |
| W46 | Reproducible benchmark baseline vs PG18 + CI gate | P1 | W42 binary | docs/production/benchmark-baseline-results.md, runner integration |
| W47 | Supply chain/security baseline execution (cargo-deny/audit, SBOM/signing plan) | P1 | W4 | online audit report, docs/release/supply-chain-baseline.md, fixes |
| W48 | Build feature/extension parity (full features, injection_points, euc_kr, staging) | P1 | W42 | Linux full build report, staged share inventory, exclusion/feature policy |

### Phase 2 status snapshot (W41–W53)

- **G5 (partial, local evidence):** W41 triage + W53
  `docs/production/regression-divergence-policy.md` formalize the 13 remaining
  SQL failures; W48 `main_main/full` closes `euc_kr` and documents
  `PGRUST_TEST_MODULES=1`; W49 Linux full-feature SQL regression is **99 PASS /
  13 FAIL** of 112; W50 full isolation schedule is **510/510** on the full +
  test-module artifact. W175 reruns the 112-test SQL lane on current main
  binary code in Linux Docker (**99 PASS / 13 FAIL / 0 unexpected**) and adds a
  deterministic semantic divergence classifier + 23 offline tests: all 118
  diff hunks classified with 0 real result mismatches / 0 unclassified hunks
  (99 result-equivalent, 4 tie-order, 7 plan-shape, 2
  plan-dependent-architectural). Owner rulings still needed for tie/plan-shape
  acceptance, `aggregates` parallel/Gather charter, and `sysviews` carve;
  x86_64 Linux, `fast-profile` rebuild of the reused W168 dist artifact, and
  GitHub Actions execution remain open.
- **G6 (partial, local evidence):** W42/W48 Linux arm64 `fast-profile` plain
  and full-feature builds + live smoke (11 PASS each) and saved artifacts
  exist; W53 adds `scripts/ci/linux-full-regress.sh` and
  `.github/workflows/linux-regress.yml` to make the W42/W48/W49/W50 lanes
  repeatable (weekly + dispatch), **not yet executed on GitHub Actions**, and
  release/dist profile, release tarball validation, and x86_64 remain open.
- **G7 (partial, local evidence):** W43 Linux supervisor/systemd static drill
  (graceful stop, kill -9 restart + crash artifacts + backoff) PASS and
  experimental pgrust PITR PASS after a recovery-GUC harness fix; W44 real
  ENOSPC + EIO fault drills PASS for native PG18 and experimental pgrust
  (W114 added a syscall fsync/fdatasync error-return lane whose live result
  was explicit SKIP after failed-row WAL replay; true power-loss/silent-loss/
  torn-write hardware lab still open); W116 adds the gated repeatable
  `self-pitr` harness mode and live negatives (missing-segment/archive-failure/
  early-target); W119 adds concurrent-writer-during-basebackup and small
  `pgrcolumnar` DML/flush/compaction PITR scenarios; W126 adds extra-database/
  DDL/sequence and `pgrcolumnar` by-reference `pgrc_archive_parts` PITR with
  missing-archive-part negative (live PASS on W109 artifact); W141 adds
  multi-promotion timeline history 1->2->3 and corrupted `.pgrc`/truncated+
  garbage WAL/missing-timeline-history negatives (live PASS on W109 artifact);
  W143 adds SQL-only extension `intagg`, large objects, long transactions, and
  relocated tablespace (fresh default-feature artifact); W146 adds
  library-backed extension PITR (`pgcrypto`/`hstore`/`uuid-ossp`,
  `--verify-extension`, `--require-library-extensions`) on a fresh
  `main_main/full` artifact (79 offline cases) and finds the WALGEN
  missing-generation mechanism unwired at that time (W149 later wired and
  live-validated it); still experimental and not CI-wired; full systemd
  boot/core-dump live drills, x86_64/release, larger-scale/other-extension/
  multiple-tablespace/WALGEN hot-standby-scale/fsync/offsite PITR, and
  cross-version upgrades remain open.
- **G8 (partial, local evidence):** W45 Linux 5k idle / 5k+64 active short soak
  PASS with 0 errors, steady ~2.31 MB/conn (≤1 MB target not met, 24–72h
  open); W46 benchmark baseline vs PG18 (geomean heap 3.38×, columnar 16.18×,
  OLTP noisy ~0.81× median); W189 bounded benchmark gate (digest-pinned
  `postgres:18 --network none --user postgres`, golden query checksums/rows,
  deterministic `pgrust-bench-gate-report-v1` JSON/MD, local Observed arm64
  smoke baseline, 76 offline tests, gated/manual workflow config) with two
  live Docker runs on W168 artifact `f1f6ea6c2e` (Run 1 pass; Run 2 shared-host
  noisy: 35 noisy skips + 8 report-only heap regressions; enforce replay exit
  1; baseline not a production SLA, hosted run pending); W47 baseline 53
  advisories fixed by W52
  (cargo-deny + cargo-audit all green, 0 vulnerabilities/warnings/yanked);
  W54 wires pinned weekly/release supply-chain audits + experimental SBOM
  scaffold (GitHub Actions not yet executed); unsafe/panic ratchet burndown
  and SBOM/signing/provenance remain open.

### Phase 2 working rules

- Long live tests must run in a container/Linux runner or awake-host wrapper
  that detects suspend gaps; macOS host Maintenance Sleep invalidates
  wall-clock timeouts and previously caused false-positive "hangs".
- Use dedicated non-default ports/temp data dirs and clean up every server,
  socket and temp dir; never touch existing data dirs.
- Do not accept a regression diff silently: either fix it with a test, carve
  it with a documented ruling, or record it as an accepted divergence with
  owner sign-off.
- All production claims must be replayable from a documented command on a
  specified target (Linux x86_64/aarch64, release/full, pinned toolchain).


### GitHub Actions execution evidence (2026-12-22)

GitHub-hosted runs are now green for the pushed main commit family:
`CI` (51001524686; lint-fast/clippy + check-dev + check-fast + tests + xtask),
`Linux full regression` (51001522995; Docker full/test-module build + live
smoke + 112-test SQL policy gate 99 PASS/13 known + 510/510 isolation),
`Linux live pgrust smoke` (50993280544), `Supply chain audit` (50993268673;
cargo-deny + cargo-audit), `macOS static gates` (50996223753, `macos-15`), and
`Wasm gate` (50997429387). Remaining CI gaps: `nightly.yml` and the
release/signing/SBOM workflow have not been executed yet; x86_64 performance
soak/benchmark remain local Linux evidence only.


## Phase 3 status (W57–W61, 2026-12-22)

- Release artifacts, profiles (release/dist) and Docker image validated locally
  on Linux aarch64 with GLIBC 2.34 ceiling; `release.yml` hardened to build
  Linux in digest-pinned Debian 12 with full unpacked smoke (W60); hosted
  release workflow still requires a tag ref execution.
- Live observability stack validated end-to-end (healthcheck, promtool rules,
  postgres_exporter, Prometheus scrape, watcher, aux bridge mTLS) in W58;
  W101/W178 added Prometheus mTLS native `/metrics` scrape (26 gauges), 39
  alert promtool unit tests, live stopped-state healthcheck/up==0/pending
  alert, default-off check and healthcheck wrapper-PID fix
  (`docs/production/observability-live-results.md` W178).
- psql CLI compatibility extended in W59 (`-P`, separators, `--csv`, `-w`);
  wrapped/old-ascii/unicode linestyle work continues in W61.
- GitHub Actions: CI, Linux full regression (SQL policy + 510 isolation),
  Linux live smoke, Supply chain, macOS static gates, Wasm gate, and Nightly
  verification have green hosted-run evidence (latest nightly 51011190408).
  Remaining: hosted release workflow, x86_64 release smoke, signing/notarization/
  SBOM/provenance, 24-72h soak & memory floor, fsync/power-loss VM lab,
  owner rulings for divergence policy.

- **Further Phase 3 evidence:** W63 real systemd lifecycle/hardening/core dump
  PASS (unit `WorkingDirectory` fix); W62/W65 psql HTML/asciidoc/latex/troff
  formats + meta-commands reaching 313/313 byte-identical comparison scripts;
  W64/W66 connection memory breakdown and Linux 5k validation of
  `PGRUST_POOL_IDLE_TAIL` (2.31 -> 1.238 MB/conn) and
  `PGRUST_ALLOCATOR=mimalloc` (1.128 MB/conn), 0 errors and no measurable
  reactivation regression; **W123 made idle-tail default ON for Linux Hearth**
  (`PGRUST_POOL_IDLE_TAIL=0`/`false`/`off` opt-out; non-Linux default off) and
  revalidated current artifact default-on 1.150 / 1.246 / 1.264 MB/conn at
  1k / 5k / 5k+64 vs opt-out 1.961 / 2.507 / 2.334, 0 errors, no consistent
  latency regression within shared-VM noise, `PGRUST_POOL_PEAK_RELEASE=1` no
  gain (1.273), mimalloc 1.130; **W128** cut MessageContext 64→16 KiB,
  SysCacheShapeMemos/OpClassCache prealloc 64→8 and added a Linux zero-page
  stack/TLS trim, measuring 1.0826 / 1.2031 / 1.2088 MB/conn at 1k / 5k /
  5k+64 vs same-base HEAD 1.1571 / 1.2821 / 1.2750 (−0.075 / −0.079 / −0.066;
  5k opt-out 2.0530; 0 errors/timeouts; no consistent latency regression in
  interleaved 200/5k probes); <=1 MB target still unmet (+0.083 at 1k,
  +0.203/+0.209 at 5k/5k+64), 24-72h soak, fsync/power-loss lab, hosted
  release tag flow, signing/SBOM/provenance, meta-command parity, and owner
  divergence rulings remain open.

### Item 6 security/quality status (W67–W73, 2026-12-22)

- psql remaining meta-commands (W67): `\g`/`\gx` options, `\gset`, `\gexec`,
  `\gdesc`, `\if`/`\elif`/`\else`/`\endif`, `\o`, `\qecho`, `\warn`,
  `\cd`, `\getenv`, `\setenv`, `\!`; 90 unit + 55 integration tests and
  107/107 byte-identical comparison scripts; remaining gaps `\copy`, `\watch`,
  `\bind`/prepared, `\h`, `\prompt`, pager/`-W`, some `\d`/result vars.
- Concurrency/Miri/sanitizer gates (W69/W71/W72/W73): hosted
  `quality-gates.yml` run 51040527159 **success** (loom+shuttle, Miri
  `types_error`+`pg_errno`+`pg_qsort`+`secure_zero` 27 tests with 60m timeout,
  Docker ASan `pg_qsort`+`waiter` and TSan `waiter`); Miri UB findings fixed
  (pg_qsort empty-slice, secure_zero Stacked Borrows), waiter ASan test leak
  fixed; pagepool `shuttle_r1` fallback accounting fixed and promoted to the
  shuttle gate (6 shuttle models). W73-hosted re-dispatch pending; remaining:
  UBSan unsupported on rustc 1.96, loom static blockers
  (`memledger`/`pgstat`), pagepool TSan wrapper absent, broader Miri/sanitizer
  coverage.
- Security audit readiness (W70): `SECURITY.md` disclosure metadata finalized
  (GitHub private vulnerability reporting), external-audit readiness package
  `docs/security/audit-readiness.md`, threat-model/hardening status updates.
  External audit, private-reporting enablement, macOS signing/notarization,
  SBOM artifact/provenance, and tag-triggered release workflow execution remain
  open; unsafe/panic ratchet burndown (baseline 20515/19277/1485) still a
  gradual follow-up.


### Item 6 follow-up completion (W74–W79, 2026-12-22)

- **unsafe/panic burndown (W74):** total ratchet reduced to
  `unsafe=20516`, `unwrap_expect=19185` (−92), `panic=1333` (−152);
  biggest drops in `readfuncs` (panic 28→1), `jsonb` (panic 50→9,
  unwrap 63→21), `plpgsql` (panic 38→9), `tablecmds` (panic 31→12),
  `planner` (panic 150→114), `gravity/fn` (unwrap 136→113); added
  `docs/production/unsafe-audit-pilot.md`; next top target is generated
  `gravity/fn` shim blanket `unsafe` (~1.7k).
- **psql copy/watch/help (W75):** `\copy`, bounded `\watch`, `\prompt`,
  `\h`/`\help` (185 SQL topics), result variables, `-o`; 97 unit + 65
  integration tests; comparison 87/91 byte-identical.
- **SBOM validation (W76):** validated `cargo-cyclonedx 0.5.10` (main_main
  SBOM 1,046 components, byte-reproducible with fixed path/epoch) and
  `syft 1.58.0` (17,215 repo components, 1,158/1,158 lock coverage);
  added `scripts/release/generate_sbom.sh`, fixed the release workflow
  optional SBOM step path/glob bug; SBOM attachment/provenance/signing open.
- **loom unblock (W79):** `.github/workflows/quality-gates.yml` expanded loom
  gate from 41 to 104 tests (latch 6, pg_barrier 3, pgrc_read 5, runtime fast
  43, pgrc_write 6) by making memledger/pgstat/pgsync statics loom-compatible;
  hosted quality-gates run **51050771805** all 3 jobs success (loom+shuttle,
  Miri 27 tests, Docker ASan+TSan); psql wasm `\cd` fallback fixed and
  Wasm gate run **51051029901** success.


### Item 6 code-level completion (W80–W84, 2026-12-22)

- **Gravity shim unsafe cleanup (W80):** generator now emits localized unsafe
  only (no blanket per-body wrapper); regenerated 5 shim families;
  `crates/gravity/fn` unsafe 3507→2416, all-crate unsafe baseline 18,576
  after merge (with W82 masker fix); generator `--check`, `gravity_fn` tests
  and clippy pass (pre-existing `t_tiers::lints` alloc-tag drift recorded).
- **Ratchet scanner masker fix (W82):** replaced ad-hoc brace counting with a
  balanced-delimiter stack and attribute parsing (`cfg(test)`,
  test-only `all(...)`); `--self-test` 26 checks; baseline refreshed:
  `unsafe=18,576`, `unwrap_expect=14,593`, `panic=1,156` (0 increases).
- **psql extended query/pipeline (W81):** `\bind`/`\bind_named`/`\parse`/
  `\close_prepared`, `\startpipeline`/`\sendpipeline`/`\syncpipeline`/
  `\endpipeline`/`\flush`/`\flushrequest`/`\getresults`; 105 unit + 85
  integration tests; 85/85 fake-wire comparisons byte-identical incl. message
  logs.
- **pagepool TSan + races (W83/W84):** restored `scripts/pagepool-tsan.sh`;
  fixed W83-F1 (`os.rs::mapped_of` PAGEMAP Acquire/AcqRel) and W83-F2
  (`central.rs` remover serialization/head ordering); promoted
  `pagepool_suite_a`/`global_alloc`; 34-target TSan gate 59 pass/0 fail/55
  ignored (109 TSan test executions), 0 warnings; planner stale-path test and
  macOS `pagepool::pool_kernels` pre-existing failures remain documented.
- **Hosted evidence:** CI push run 51065770619 **success** (all 5 jobs);
  quality-gates run 51065620093 **success** (expanded 104-test loom+shuttle,
  Miri 27 tests, Docker ASan pg_qsort+waiter, TSan waiter+pagepool 34-target).


### Item 6 code-level follow-up (W85–W93, 2026-12-22)

- **Gravity raw-ABI and shim unsafe burndown (W85/W86):** centralized the
  1,621 catalog `Addr(transmute)` casts plus 2 text twins behind audited
  `Addr::from_fn` (`gravity/fn/src/lib.rs`), then replaced most localized shim
  `unsafe` with `ShimExtra<T>`, `View::timetz/varlena_is_plain/varlena_is_short`,
  and slice-bounded `raw.rs` helpers. `crates/gravity/fn` unsafe
  2416 -> 165; generated family body blocks 670 -> 38; all-crate unsafe
  baseline 18,576 -> 16,325; generator `--check`, `gravity_fn` 76 lib tests,
  `t_tiers:: --skip lints` and clippy passed. W95 continues the remainder.
- **Pre-existing test failures (W87/W92):** fixed `gravity_fn` `t_tiers::lints`
  allocation-tag placement in rustfmt-moved expressions/generator plus 34
  hand-written sites, planner stale `fold.rs`/`AggRow` parity path (404 lib
  tests green), macOS pagepool `pool_kernels` via Rust TLS `Shelf::Drop`, and
  remaining `gravity_lint` alloc-site/deps-thread tests (35 passed; 729 tagged
  sites recognized without source changes). W87 also reduced pagepool unsafe
  309 -> 307.
- **psql small meta-commands and describe families (W88/W90):** W88 added
  `\r`, `\p`, `\w`, `\s`, `\encoding`, `\errverbose`, `\copyright`,
  `\restrict`/`\unrestrict`, `\ir`, `\sf`/`\sv`, `\lx` with 112 unit +
  96 integration tests and 102/102 fake-wire comparisons byte-identical;
  W90 ported `describe.c` command families (`\l`, `\dn`, `\dt`/`\dv`/
  `\dm`/`\ds`/`\di`/`\dE`, `\dp`/`\z`, `\du`/`\dg`, `\dx`, `\dy`,
  `\dL`/`\dD`/`\dC`/`\dO`/`\dc`, `\dconfig`, `\dA`/`\db`/`\da`/
  `\dT`/`\dX`, `\df`/`\do`/`\dF*`/`\de*`, `\dRp*`/`\dr*`, `\dP*`,
  full PG18 `\d` relation details), `patternToSQLRegex`, and `ECHO_HIDDEN`
  (`-E`), with 115 unit + 105 integration tests and 349/349 fake-wire
  comparisons byte-identical. Remaining psql gaps: `\dAc`/`\dAf`/`\dAo`/
  `\dAp`, `\dd`, `\dl`, verbose `\dF+`/`\dFp+`, `crosstabview`, large
  objects, editor/pager/`-W`.
- **PG_VERSION_NUM drift (W91):** `types_core::fmgr::PG_VERSION_NUM` updated
  from stale 180_003 to 180_006 (PostgreSQL 18.6), guc_tables uses canonical
  const, compile-time guard in `miscinit` plus regression tests; affected crate
  tests passed and format policy doc updated.
- **pagepool TLS teardown (W89):** moved `small.rs` heap exit cleanup to Rust
  TLS `Drop`, removed pthread-key destructor, added shelf `try_with` teardown
  fallbacks, and avoided shelf/stats-slot access on exiting run homing; fixes
  hosted Linux x86_64 TSan `AccessError` in `pool_kernels`. pagepool unsafe
  307 -> 303 (all-crate baseline 16,323 -> 16,319); local macOS
  `--lib --features global` 14 passed (5 runs), `global_alloc` 10 passed, Docker
  TSan 34-target lane 59 passed/0 failed/55 ignored; hosted quality-gates run
  51083715757 **success** after merge (CI 51083715606 and Wasm 51083715874
  green).
- **Release SBOM attachment and provenance scaffold (W93):** `release.yml`
  now requires source SBOM generation/validation/attachment for all tags,
  pins `actions/attest-build-provenance` (v4.2.2 SHA), adds least-privilege
  `attest` job and `gh attestation verify` in release job; new deterministic
  `scripts/release/assemble_release_assets.sh` with offline fixture tests;
  docs updated. Hosted tag/dispatch run remains unexecuted; macOS signing,
  container SBOM, remaining unpinned Actions and broader GA gates remain open.

- **Unsafe burndown continued (W94/W95):** W95 removed all remaining generated
  `gravity/fn` shim unsafe (38 -> 0) with bounded `raw.rs` helpers and reduced
  hand-written sites (165 -> 117; `unwrap_expect` 14613 -> 14609); W94 replaced
  `gravity/kernels` raw-pointer helpers with safe slice/reference APIs
  (860 -> 760 unsafe, `-100`) and updated `gravity_exec` callers; merged
  baseline `unsafe=16,171`, `unwrap_expect=14,608`, `panic=1,156`.
  Validation: `gravity_fn` 81 lib + 10 `t_tiers::`, `gravity_exec` 293 lib,
  dependent `cargo check` across gravity crates + `main_main`, generator
  `--check`, ratchet OK.

- **Final hosted evidence (996deda814):** CI run 51094295941 **success**
  (all 5 jobs incl. lint-fast/check-dev/check-fast/core tests/xtask); Wasm
  gate 51094296081 **success**; quality-gates 51094650580 **success** (loom+
  shuttle, Miri 27 tests, Docker ASan/TSan + W89-fixed 34-target pagepool-tsan).

### Item 6 follow-up W96–W100 (2026-12-23)

- **W96 fatal/PANIC path hardening:** moved panic hook to `elog`,
  suppressed Rust panic noise for designed exit payloads while keeping plain
  panics loud, added panic-free query lookup, controlled `SIGABRT` handling at
  postmaster/supervisor main boundary and runtime-pool worker boundaries,
  rethrew designed exit payloads in postmaster-lifetime threads (memruntime,
  instaux, bgjobs, cpool), converted checkpointer/bgwriter/walwriter
  critical-section escapes to PANIC/PanicExitThread, and added
  startup/checkpointer boundary tests. Workspace panic baseline 1156 -> 1133
  across W96-W99; live fault-injection rerun still pending.
- **W97 explicit `PGRUST_FORMAT` marker:** persistent format tuple
  (`marker_version=1`, `pgrust_format_version=1`, `pg_compat_version=18.6`,
  `pg_control_version=1800`, `catalog_version_no=202506291`,
  `xlog_page_magic=0xD118`, `pgrc_format_version=1`) written by `initdb`,
  validated by server startup (`--boot`/`--single`/`--check`), `preflight_upgrade.sh`,
  and `pg_combinebackup`; malformed/incompatible markers fail closed with typed
  FATAL, absent marker explicitly accepted as legacy/native PG18 baseline and
  reported WARN by preflight. 7 preflight fixtures, 13 initdb/13+7
  combinebackup/32 miscinit tests passed; bump rules in
  `docs/architecture/format-and-upgrade-policy.md`.
- **W98 `execexpr` safety burndown:** unsafe 463 -> 373, unwrap_expect
  166 -> 1, panic 25 -> 6; typed internal errors for node/field/layout and
  malformed JSON/XML/domain/aggregate paths, bounds-checked interpreter
  step loop and centralized fcinfo/FmgrInfo accessors; 144 tests passed.
- **W99 `bufmgr` storage-safety audit:** unsafe 114 -> 61, unwrap_expect
  26 -> 4, panic 7 -> 4; lock-protected BufferDesc/strategy fields moved to
  atomics, buffer table RAII/fallible partitions, localbuf RefCell, pin/owner/
  checkpoint/IO-wait typed errors with rollback; 121 tests passed; fsync/PANIC
  durability semantics unchanged.
- **W100 built-in metrics:** opt-in `pgrust.instance_aux` now serves read-only
  `GET /metrics` Prometheus text (matching `pgrust_instance_aux_*` contract,
  mTLS policy preserved, non-GET 405, label escaping, status/probe/disk/role/
  TLS metrics); 19 instaux lib tests + 10 monitoring tests passed; live e2e
  with built server artifact and live Prometheus scrape still pending.
- **Merged baseline (W96-W100):** scanned 4,442 files in 942 crates;
  `unsafe=16,028`, `unwrap_expect=14,421`, `panic=1,133`,
  `unimplemented_todo=0`; combined crate tests for execexpr/bufmgr/instaux/
  elog/initdb/miscinit/pg_combinebackup and `main_main` postgres check passed.

- **Hosted verification after W96-W100 (6ec7df5c34):** CI run 51115055083
  **success** (all 5 jobs), Wasm gate 51115054689 **success** (after replacing
  `libc::SIGABRT` with `procsignal::signums::SIGABRT` for wasm32 portability),
  quality-gates 51112535476 **success** (loom+shuttle, Miri 27 tests, Docker
  ASan/TSan + pagepool-tsan).
- **W101 live validation on a current Linux fast-profile artifact (4fc1e7f8a9):**
  built `postgres`/`initdb`/`psql` + `share` in `rust:1.96-bookworm`
  (`--locked --offline --profile fast-profile`, 98 s) outside the repo under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w101-current/`. Live results:
  pgrust fault drill `kill9`, `page_corruption`, `wal_truncate`,
  `wal_corruption`, `enospc` **PASS** (5 PASS/0 FAIL), with `wal_truncate`
  showing `PANIC:` -> controlled startup-process `signal 6` and **no**
  `panicked at ... Box<dyn Any>` / double-panic text; `eio` failed only at the
  harness ext4 restore/remount stage on this Docker kernel (pgrust logged
  expected fdatasync EIO PANIC + controlled signal 6, no Rust panic text) and
  remains open. Live `initdb` wrote the full `PGRUST_FORMAT` tuple; real server
  started, online/offline `preflight_upgrade.sh` reported marker PASS
  (35/4/0 and 26/3/0), malformed/newer marker startup refused with typed FATAL
  (exit 1), and restored marker restarted. Live mTLS `GET /metrics` over TCP
  and aux Unix socket returned 200 Prometheus text (26 families), `/v1/status`
  stayed 200 JSON, POST returned 405, missing/foreign client certs failed TLS,
  and `promtool --extended --lint=none` passed (default lint reports existing
  `_ms` naming warnings only). Details in
  `docs/production/fault-injection-pgrust-results.md`,
  `docs/production/upgrade-live-results.md`, and
  `docs/production/observability-live-results.md`.

- **W102 postmaster.pid EROFS/EIO fail-fast:** `AddToDataDirLockFileStrict`
  raises typed FATAL for startup/crash-restart/readiness pid-file updates
  (`miscinit`, postmaster main_entry/lib), `RecheckDataDirLockFile` treats
  open/read EROFS/EIO as invalid (immediate shutdown), shutdown `stopping`
  updates remain best-effort; 35 miscinit + 52 postmaster lib + integration
  tests passed; live privileged EIO rerun completed in W109 below (typed
  EROFS FATAL from the pre-existing stale-lock removal path; strict
  readiness-write path still unit-only).
- **W109 EIO harness fix + live current-artifact replay:** fixed
  `scripts/ops/fault_injection_drill.sh` EIO restore/remount (retry/lazy
  unmount after `/proc` holder drain, `dmsetup suspend --nolockfs --noflush`,
  mount retry + offline `e2fsck` last resort, preserved `helper.log`, bounded
  post-EIO settle window, pgrust assertion for nonzero supervisor exit +
  typed `postmaster.pid` EROFS/EIO FATAL). Built Linux arm64 fast-profile
  artifact of `7b966c5883` outside repo (`pgrust postgres` SHA-256
  `5cf8d182a00befe1704ffe7abda41149ece188e28d50953873f2b104ad365370`, 118 s,
  `BUILD_RC=0`) and live-ran privileged Docker `eio`: native PG18.7 **PASS**
  (rc=134, rows 1,3); pgrust **PASS** (PANIC fdatasync EIO + signal 6,
  supervisor crash-restart `FATAL: could not remove old lock file
  "postmaster.pid": Read-only file system`, rc=1, restored + crash recovery
  recovered rows 1,3); pgrust `wal_truncate` **PASS** (controlled signal 6, no
  Rust panic text, rc=1); lazy-unmount fallback self-test PASS. Caveat: live
  FATAL is `CreateDataDirLockFile` stale-lock removal (old W101 artifact shows
  the same once the SIGINT race is removed), so W102 strict readiness writes
  remain unit-tested only. Artifacts under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/`; details in
  `docs/production/fault-injection-pgrust-results.md` ("W109 follow-up") and
  `docs/production/fault-injection-lab.md` §3.3. Remaining at W109:
  `fsync`/power loss, `checkpoint_interrupt` hook (W129 later added the
  test-only hold hook and experimental PASS), release/x86_64 live runs,
  crash artifacts.
- **W114 fsync/fdatasync syscall error-return fault injection:** added
  `scripts/ops/fsync_fault_shim.c`, `scripts/ops/test_fsync_fault_shim.sh`,
  and `mode_fsync` in `scripts/ops/fault_injection_drill.sh` (one-shot
  LD_PRELOAD `fdatasync`/`fsync` EIO on `pg_wal/` during COMMIT; explicit SKIP
  without Linux/`/proc/self/fd`/C compiler/dynamic link). Offline shim
  self-test PASS; live Linux aarch64 execution on native PG18.7 and
  experimental pgrust `w109-current` artifact (`7b966c5883`, `postgres` SHA-256
  `5cf8d182...`) returned explicit **SKIP** (0 PASS, 0 FAIL, 1 SKIP each; not
  counted as PASS): injected WAL `fdatasync` EIO fired and COMMIT rc=2 logged
  `PANIC: could not fdatasync file "000000010000000000000001": Input/output
  error`, backend signal 6, crash restart/recovery (pgrust no Rust panic text),
  committed row 1 survived, but already-written failed row 2 was replayed and
  post-recovery row 3 committed (final rows 1,2,3); unprivileged `postgres:18
  --user postgres --network none` explicit SKIP (no C compiler). Honest caveat:
  WAL record was written before the failed sync, so row 2 replay reflects
  ambiguous commit outcome after an fsync error (client saw rc=2/PANIC, no
  silent success) and violates the failed-row-not-committed invariant; `fsync`
  stays explicit SKIP. This is error-return only; true power loss/lost unsynced
  pages/torn writes remain open hardware/VM lab work, as do pgrust
  `checkpoint_interrupt` (W129 later added the test-only hold hook and
  experimental PASS), release/x86_64 live runs, and crash artifacts.
  Evidence under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w114-fsync/`; details in
  `docs/production/fault-injection-lab.md` §4.1,
  `docs/production/fault-injection-pgrust-results.md` ("W114 follow-up"), and
  `docs/production/verification-gaps.md`.
- **W103 read-only `pg_controldata` CLI:** new `crates/bin/pg_controldata`
  (package `pg_controldata_cli`) with full PG18 field output, CRC/WAL-segment
  warnings, read-only `PGRUST_FORMAT` marker reporting; 23 tests passed and
  stdout/stderr/help byte-identical to official PG18.7 on initdb datadir and
  zeroed control file; not yet packaged in release tarball.
- **W104 `gravity/driver` safety burndown:** unsafe 453 -> 415,
  unwrap_expect 45 -> 2, panic 6 -> 5; audited `StmtRef` newtype, safe
  `SinkCalls`/`LegClaims` trampolines, checked spill/park/section/RowMark/
  short-slice paths and bounded `RegionBuf` helpers; driver lib 140 passed
  (1 pre-existing macOS failure skipped); pre-existing full-suite failures
  reproduced unchanged.
- **W105 `execexpr` phase 2:** unsafe 373 -> 87; centralized audited
  cell/slice/state/datum boundary helpers plus safe `OutRef`/`FuncCall`/
  `Call2`/`FuncFrame` accessors; 146 tests passed; Miri/ASan interpreter
  coverage still not run.
- **Merged baseline (W101-W105):** 4,443 files / 943 crates;
  `unsafe=15,705`, `unwrap_expect=14,378`, `panic=1,132`,
  `unimplemented_todo=0`.
- **Hosted verification after W101-W105 (2e9fc81712):** CI run 51126122820
  **success** (all 5 jobs), Wasm gate 51126122779 **success**, quality-gates
  51126244465 **success** (loom+shuttle, Miri 27, Docker ASan/TSan +
  pagepool-tsan).

### Item 6 follow-up W115–W126 (2026-12-23)

- **Safety burndown:** W115 kernels unsafe 760->619 (-141) with checked
  `view.rs` boundaries; W121 `mcx` unsafe 333->271, unwrap_expect 20->2 with
  sealed `AtomicFn`/scoped ledger borrow; W122 `gravity/abi` unsafe 344->268,
  unwrap 4->1; W106 driver unsafe 415->119. Merged baseline (4,449 files / 945
  crates): `unsafe=14,210`, `unwrap_expect=14,312`, `panic=1,130`.
- **Offline tools:** W112 `pg_checksums` (pure safe Rust, `--check`/
  `--enable`/`--disable`, PG18 byte-compatible), W118 `pg_waldump` (shared
  `waldesc` formatting, PG18 options/stats/save-fullpage), W117/W120 packaged
  both into release tarballs/workflow smoke/preflight, W124 fixed
  `pg_checksums` to skip `pgrcolumnar` per-table dirs and `pg_waldump` to stop
  cleanly at all-zero WAL tail (declared difference); live W124 PASS on fresh
  and heap+index+`pgrcolumnar` clusters (960 files/2884 blocks/0 bad; 25,235
  records exit 0).
- **Memory floor:** W123 made `PGRUST_POOL_IDLE_TAIL` default-on on Linux
  Hearth with explicit opt-out; live 5k idle 1.246/1.247 MB/conn (opt-out
  2.507), 5k+64 active 1.264 (opt-out 2.334), 1k idle 1.150, 0 errors/timeouts.
  W128 trimmed per-session MessageContext/SysCacheShapeMemos/OpClassCache
  blocks and added a Linux zero-page stack/TLS trim: final **1.0826 / 1.2031 /
  1.2088 MB/conn** vs same-base HEAD **1.1571 / 1.2821 / 1.2750** at 1k / 5k /
  5k+64 (**−0.075 / −0.079 / −0.066 MB/conn**), 5k opt-out 2.0530, 0 errors/
  timeouts, no consistent latency regression in interleaved 200/5k probes;
  `pgrust: memctx` forest 413,704 → 330,624 B/conn. ≤1 MB/conn remains unmet
  (+0.083 at 1k, +0.203/+0.209 at 5k/5k+64), 24-72h soak/isolated-host
  latency gate open.
- **Replication:** W125 live Linux promotion drill PASS (`pg_promote` true,
  `pg_is_in_recovery=false`, timeline 1->2, post-promote writes, matching
  checksums), bounded reconnect/stress + manual TLSv1.3/SCRAM PASS; W127
  automated `--tls-scram` TLSv1.3 promotion PASS and gated split-brain/fencing
  PASS (old primary stays writable/unfenced, timeline 1 vs 2 divergence,
  rebuild from promoted pgrust + native cascade, injected-gap RPO 20 rows/
  3048 B + RTO ~126 ms); promotion remains gated/experimental
  (fencing/quorum/sync RPO=0/real-partition load/soak/CI open).
- **Backup/PITR:** W126 live pgrust self-PITR extra DB/schema/sequence + 88
  concurrent DDL/insert iterations during basebackup (92 pre-target rows,
  post-target excluded) and `pgrcolumnar` by-reference `pgrc_archive_parts`
  (6 archived parts, 3 rows/sum 6.0, missing-part negative exit 1); W141 live
  multi-promotion timeline history 1->2->3 from one base backup plus corrupted
  `.pgrc` part/truncated+garbage WAL/missing-timeline-history negatives; 58
  offline cases; still experimental small-scale evidence.
- **W129 pgrust checkpoint_interrupt (experimental PASS):** added a
  test-only, default-off `PGRUST_TEST_CHECKPOINT_HOLD` checkpointer hook
  (marker/release handshake before normal checkpoint start; bounded timeout/
  shutdown cleanup; fail-open marker failure; no Cargo.lock change) and
  rewired pgrust `checkpoint_interrupt` in `scripts/ops/fault_injection_drill.sh`
  (old binaries without hook explicit SKIP). Fresh Linux arm64 fast-profile
  artifact (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w129-ckpt/`, 84 s
  build): pgrust `checkpoint_interrupt` **PASS** (marker seq 1 baseline
  released -> seq 2 pending held, CHECKPOINT blocked, starts/completes
  unchanged; tree killed while held; restart crash recovery, 500 committed
  rows, 0 uncommitted row 9999); pgrust 5-mode regression 5 PASS/0 FAIL/0
  SKIP; old `w109-current` artifact explicit SKIP; native PG18.7
  `checkpoint_interrupt` PASS; checkpointer 19 unit tests + clippy OK; script
  `bash -n`/`shellcheck` OK; security ratchet unchanged. Still experimental/
  not production evidence: pending-checkpoint freeze only (not mid-write
  buffer/fsync interruption), one arm64 fast-profile build; release/x86_64,
  fsync/power-loss, crash artifacts remain open. Details in
  `docs/production/fault-injection-lab.md` §4.2 and
  `docs/production/fault-injection-pgrust-results.md` ("W129 follow-up").
- **Hosted verification (094f57cbce):** CI run 51151345486 **success** (all 5
  jobs), quality-gates 51152028173 **success** (loom+shuttle, Miri 27, Docker
  ASan/TSan + 34-target pagepool TSan), Wasm 51152535997 **success**.

### Item 6 follow-up W127–W132 (2026-12-23)

- **W127 HA fencing/split-brain + TLS/SCRAM drill:** `physical_failover_drill.sh
  --tls-scram` automates self-signed certs/SCRAM passfile (0600)/
  `sslmode=verify-full`, verifies TLSv1.3 on client/replica/walsender/promoted
  node (pgrust experimental promotion + native reference live PASS; gated
  default exit 3 preserved); new gated `ha_splitbrain_drill.sh` live PASS
  demonstrates old primary remains writable (no automatic fencing/split-brain
  resolution), timeline 1 vs 2 divergence, 20-row RPO gap / RTO 126 ms, naive
  rejoin failure, rebuild from promoted pgrust via official `pg_basebackup` +
  cascading native standby success; 13 offline tests. Promotion remains
  gated/experimental.
- **W128 connection memory phase 3:** MessageContext 64->16 KiB,
  SysCacheShapeMemos 64->8, OpClassCache 64->8, Linux child-thread zeroed-stack
  page release; live fast-profile default-on idle-tail: 1k 1.0826 MB/conn,
  5k idle 1.2031 (HEAD control 1.2821), 5k+64 1.2088; context forest at 500
  idle 413,704->330,624 B/conn; 0 errors/timeouts; <=1MB still open (+0.083 at
  1k, +0.203 at 5k), 24-72h soak open.
- **W129 pgrust checkpoint_interrupt:** test-only default-off
  `PGRUST_TEST_CHECKPOINT_HOLD=<dir>` marker/release hook pauses checkpointer at
  a safe pre-checkpoint point; live `checkpoint_interrupt` PASS (pending
  CHECKPOINT blocked, starts/completes unchanged, SIGKILL recovery 500
  committed/0 uncommitted); full pgrust drill 5 PASS/0 FAIL/0 SKIP; old
  artifact explicit SKIP; 19 checkpointer tests.
- **W130 lowerv4 safety:** unsafe 309->286, unwrap_expect 224->16; checked
  byte/slice helpers, private `Rt` accessors, 186 `call_host(..).expect` to
  typed `Reason::Bug` refusal; 639 tests passed (2 pre-existing source-text
  failures reproduced on clean HEAD).
- **W131 bufmgr phase 2:** unsafe 61->37; checked extent/address helpers,
  `PageRef`/`PageMut` LSN views, RefCell private-ref TLS; 130 tests passed.
- **W132 gravity/exec safety:** unsafe 291->204, unwrap_expect 144->8; checked
  `bytes.rs`/raw helpers and error propagation; 298 lib + 148 integration tests
  passed (3 pre-existing failures reproduced on clean HEAD).
- **W136 code-level test health (2026-12-23):** resolved documented
  pre-existing failures. `gravity_lowerv4` 641 passed (source-text tests now
  pin `A2END` directly and scan multiline form lists); `gravity_exec` 299 lib +
  3 standalone + 150 suite passed (multiline `answers` scanner; exec
  `WindowAgg` plan-access workaround for missing `types/nodes` plan tag; front
  cost mirrors decompose until root registry fix); `gravity_hosts` 141 lib +
  all suites passed (macOS physical-RAM `sysconf` caps, `d4536` pool-cap guard,
  portable RAM probe, no-libre2 forced-RE2 skip, lazy-lock warmup, Linux-only
  exact-account gate); `gravity_expr` 30 lib + 1 alloc + 76 suite passed
  (`d1832` accepts no-ICU build error only); `gravity_driver` 142 lib passed/1
  ignored + 355/355 suite + all listed standalone tests passed (macOS
  `mincore` resident helper, Linux-only mapping/`/proc`/std-Mutex gates,
  unfiltered `should_panic` parent artifacts fixed). Remaining out-of-scope
  blocker: 5 `gravity_driver` `spill` stored-build tests hit the W122
  debug assertion in `crates/gravity/abi/src/breaker.rs` `zero_entries` via
  `max_cap()` on `BUILD_PARTITION` (2047 cap vs `table_cap_of` 1024). Clippy
  `--lib --no-deps -D warnings`, fmt, metadata, doc paths and ratchet
  `--check` clean; baseline unchanged.
- **W138 ABI breaker / WindowAgg plan-tag fixes (2026-12-23):** fixed the two
  root causes surfaced by W136. `HashBuild::max_cap()` now returns a
  `BUILD_PARTITION`'s dense `cap` (its allocated entry area) instead of the
  region's power-of-two `table_cap_of` ceiling, so `clear`/`zero_entries` no
  longer trip the debug assertion on non-power-of-two partitions and
  `gravity_driver --test spill` is 14/14 green. `types/nodes` plan registry
  now lists the omitted plan tags `WindowAgg`, `TidScan` and `TidRangeScan`
  (41 plan variants; `WindowAgg` base-offset assertion added), with unit tests
  for `as_plan()` and `with_plan_mut()` on all three; the W136 exec
  `raw::plan_of` workaround and front HashJoin cost mirror are removed so exec
  and decompose use `Node::as_plan()` directly. `gravity_abi` 5 lib + 54
  breaker + 65 suite (2 ignored) + 3 unwind green; `types_nodes` 84;
  `gravity_exec` 299 lib + 3 standalone + 150 suite; `gravity_lowerv4` 641;
  `gravity_hosts` 141 lib + suites; `gravity_decompose` 81 lib + 2 census + 7
  histogram + 9 zero-alloc green, with `gravity_decompose_suite` 166 pass/1
  ignored and one unrelated pre-existing failure
  (`procfacts_is_the_generators_output`: rustfmt-expanded generated
  `src/effects/procfacts.rs` vs generator chunking; fixed immediately after
  in the generator via pinned `rustfmt --emit stdout` and the test now passes). Clippy
  `--lib --no-deps -D warnings` on changed crates, fmt on changed files,
  metadata, diff check, doc paths and ratchet `--check` clean; baseline
  unchanged.
- **Merged baseline (W127-W132):** 4,451 files / 945 crates;
  `unsafe=14,076`, `unwrap_expect=13,968`, `panic=1,130`,
  `unimplemented_todo=0`. Wasm portability fix (`bufmgr` sysconf `c_long`
  conversion) applied in `715c3e7949`.
- **Hosted verification:** CI 51168254454 **success** (all 5 jobs, 715c3e7949),
  Wasm 51168254452 **success** (715c3e7949), quality-gates 51167866738
  **success** (loom+shuttle, Miri 27, Docker ASan/TSan + pagepool TSan,
  29de7665a1; only wasm32 sysconf cast differs in 715c3e7949).

### Release dry-run workflow (W137, 2026-12-23)

- **New `.github/workflows/release-dry-run.yml`:** opt-in branch
  `workflow_dispatch` dry-run (existing tag fail-closed `release.yml`
  unchanged) that mirrors release preflight (compiled `PGRUST_VERSION`, no tag
  lookup/creation), pinned cargo-deny 0.22.3 + cargo-audit 0.23.0 + required
  cargo-cyclonedx 0.5.10 source SBOM, Linux x86_64 dist build of all six
  binaries inside the digest-pinned Debian 12 rust container with fail-closed
  `<= GLIBC_2.34` check, optional `include_macos` ad-hoc-only macOS arm64
  build, packaging via `build_release.sh`, unpacked smoke via new shared
  `scripts/release/smoke_release_tarball.sh`, and deterministic
  `assemble_release_assets.sh` + `--verify-only` + aggregate checksum checks
  in a `contents: read`-only job uploading `release-dry-run-bundle` and
  `release-dry-run-report`. No secrets, no signing/notarization, no
  attestation, no `contents: write`, no GitHub Release, no Docker publish.
- **Local validation:** `ruby -ryaml` + `actionlint` clean on all workflows;
  extracted `run:` blocks `bash -n` clean (dry-run 28, release 31); shellcheck
  0.12.0 clean on `scripts/release/**`; `test_assemble_release_assets.sh`,
  `smoke_release_tarball.sh --help`, and `test_preflight_upgrade.sh` PASS;
  clean throwaway-git fixture `build_release.sh` byte-identical rerun (six
  binaries, `dirty: false`) + assembler/`--verify-only`/checksum PASS;
  `verify-all.sh --lane {script-lint,doc-paths,security-ratchet}` PASS.
- **Remaining:** hosted dry-run dispatch/evidence is unexecuted; dry-run
  output is evidence only and does not replace tag-triggered
  `release.yml` draft creation, macOS Developer ID signing/notarization,
  SLSA provenance attestation/verification, container SBOM/provenance,
  Docker publish/digest recording, or Action SHA pinning.


### W134 experimental live-drill CI wiring (2026-12-23; W153 full-feature update)

- **Workflow:** `.github/workflows/experimental-live-drills.yml` (weekly Sunday
  04:37 UTC + `workflow_dispatch` boolean inputs `self_pitr`/`replication`/
  `split_brain`, default true; `contents: read`; no secrets). Jobs:
  `build-artifact` (W153: full-feature fast-profile build of `main_main`,
  `initdb`, `psql`, `pg_controldata_cli`, `pg_checksums_cli`, `pg_waldump_cli`
  with `--features main_main/full`, verifying extension controls; uploads
  `pgrust-fast-profile-experimental`), `self-pitr` (offline 79-case
  `test_pitr_drill.sh`; default gate SKIP/exit-3 check; experimental
  `--modes self-pitr --experimental-pgrust-pitr --require-library-extensions`;
  uploads `experimental-self-pitr-report`; `experimental_report.py` rejects
  skipped library-backed extension coverage), `replication` (offline 13-case
  `test_replication_drills.sh`; default pgrust promotion gate exit 3; explicit
  `--replica-flavor pgrust --experimental-pgrust-promote --tls-scram`; uploads
  `experimental-replication-report`), and `split-brain`
  (`ha_splitbrain_drill.sh --experimental-split-brain`; uploads
  `experimental-split-brain-report`). All live runs use disposable
  `postgres:18` containers as non-root `postgres`, `--network none`, read-only
  repo/artifact mounts, tmpfs `/tmp`, and writable `/out`; TLS keys/passfiles
  and data run dirs are removed inside the container before upload.
- **Honesty helper:** `scripts/ci/experimental_report.py` validates report
  JSON (status, SKIP counts, experimental flags, not-production-evidence
  markers) and appends `EXPERIMENTAL — not production evidence` summaries;
  unexpected SKIP/dry-run/status fails the job, and default gates are checked
  to still exit 3/SKIP. Offline `test_pitr_drill.sh` and
  `test_replication_drills.sh` are also wired into
  `scripts/ci/verify-all.sh --lane script-dry-runs` (nightly `script-gates`).
- **Local validation:** workflow drill-job run blocks executed locally on macOS
  arm64 Docker `postgres:18` (digest `sha256:5bf055c7...`) against the existing
  Linux arm64 `w125-repl` artifact — all exit 0: self-PITR gate
  `PASS_WITH_SKIPS` (3/0/1) + experimental `PASS` (4/0/0, 26 s); replication
  13/13, gate exit 3 `PASS_WITH_GATED_PROMOTE`, TLS/SCRAM promotion `PASS`
  (timeline 1->2); split-brain `PASS` (24 s). `actionlint` all workflows,
  `script-lint`, and `script-dry-runs` passed. The fresh `build-artifact`
  build and GitHub Actions upload/download/dispatch have **not** been executed
  yet; after merge, dispatch the workflow and record run ID/artifact evidence.
- **Not a production gate:** pgrust PITR/promotion/HA remain gated
  experimental; native PostgreSQL 18 remains the source of truth and
  `live-smoke`/PR gates are unchanged.

### Item 6 follow-up W133 (2026-12-23)

- **Long-soak orchestration:** added `scripts/soak/soak_long.sh` (24–72h
  wrapper around `connection_soak.sh`: `--duration`, stable periodic
  checkpoints + `checkpoints/checkpoints.log`, `long-soak-meta.json`,
  `--status`, `--collect`, signal forwarding, `--dry-run`; shellcheck clean)
  and `scripts/soak/linux_container_soak.sh` (disposable fresh-cluster
  in-container launcher with W123/W128 Linux profile, `container-meta.json`,
  artifact SHA-256s, server stop on exit). `connection_soak.sh` server
  discovery now filters wrapper command lines so `--pgrep-pattern` args are
  not counted as server processes. Smoke validation (100 idle + 8 active 12s)
  verified `server_processes=2`, `threads=49+108=157`, PSS, 7 checkpoints,
  `--status`/`--collect`, and an honest memory FAIL (1.459 MB/conn); analyzer
  self-test 6/6.
- **Detached 24h Linux soak started (INTERRUPTED/GAP-TAINTED, not PASS):**
  fresh fast-profile artifact on base `4631bbd4d71e` (`postgres` SHA-256
  `8da3a44d20e5f30ab34f155e6a2a32145d39d37e1d0822df828f76927d8892ac`,
  staged under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/bin/`);
  detached container `w133-soak-24h` (id
  `0e5737c11bd9569ae1a161a39d7aade50d22feeb3292057c020893341f4c3465`),
  5,000 idle, ramp 5×15s, sample 30s, checkpoint 300s, hold 24h, default-on
  idle-tail, output bind-mounted under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/out-24h/`.
  At 37 min wall (~21 min active runtime, including a
detected 960s host/VM suspension gap): 5,000/5,000 connections, 5,049 threads
(`49+5000`), 0 errors/timeouts/cancels/sampler errors, ~5,331 MB RSS = **0.98
MB/conn** plateau (checkpoint 900s `pass=true` 0.9819; checkpoint 2101s
`pass=true` 0.9807; thin ~0.018 MB/conn margin; diagnostic slope −154 to
−184 MB/h R²<0.02; 300s/600s checkpoints were honest FAIL 1.0152/1.0075 during
the post-burst transient). This is ~0.22 MB/conn below W128's 75s
single-burst 5k value (cause not isolated: staggered ramp and/or W129–W132
artifact delta) and **never became a clean 24h/72h result**: `--status`
reported `max_gap_s=960 missed_intervals~31`; last sample was
2026-12-22T22:46:13Z (elapsed 5460s, 153 rows; checkpoint 5400s/151 rows
`pass=true` 0.9783 MB/conn, 0 errors/timeouts) when the OrbStack VM slept and
was restarted to recover Docker at ~1h30m (`Exited (255)`, no
`summary.json`/`container-meta.json`). Original output preserved under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/out-24h/` with key
evidence copied to `out-24h-gap-tainted/`; container removed after archive.
Details: `docs/production/soak-linux-results.md` (“W133 24h Linux soak
(gap-tainted, ended early)”) and `docs/production/soak-and-connection-testing.md`.

### Item 6 follow-up W133–W138 (2026-12-23)

- **W133 long soak + memory stabilization:** added `scripts/soak/soak_long.sh`
  (24-72h wrapper, checkpoints/status/collect/dry-run) and
  `linux_container_soak.sh`; started detached 24h 5k-idle Linux soak
  `w133-soak-24h` from a fresh fast-profile artifact on 4631bbd4d7. At ~1h23m
  wall (latest checkpoint elapsed 4800s, 130 samples): 5,000/5,000 conns,
  5,049 threads, 0 errors/timeouts/cancels/sampler/server errors, hold-median
  **0.9788 MB/conn** RSS/PSS (peak 1.0165), slope -38.3 MB/h R² 0.03,
  checkpoint PASS; detected 960s host/VM suspend gap (`max_gap_s=960`,
  `missed_intervals~31`), so final 24h result pending and a clean wake-locked
  host rerun is still required. The container later exited early at ~1h30m
  when the OrbStack VM slept/restarted (last sample 5460s/153 rows, last
  checkpoint 5400s/151 rows `pass=true` 0.9783 MB/conn); output preserved at
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/out-24h/` and
  `out-24h-gap-tainted/` (incomplete/gap-tainted, not 24h).
- **W134 experimental live-drill CI:** added
  `.github/workflows/experimental-live-drills.yml` (weekly + dispatch inputs
  self_pitr/replication/split_brain; fast-profile artifact build; `postgres:18`
  non-root network-off containers; experimental_report.py fail-closed JSON/SKIP
  checks) and wired `test_pitr_drill.sh` + `test_replication_drills.sh` into
  `script-dry-runs`. Hosted run **51173102611** on c6ab4aca7a **success**:
  build artifact + gated self-PITR + gated replication TLS/SCRAM promotion +
  split-brain jobs all green (still explicitly experimental, not production
  evidence).
- **W135 columnar checksum verification:** `pg_checksums --check` now validates
  pgrcolumnar table dir CRC/structure through `pgrc_format`
  (CURRENT/manifest/parts/sidecars/sections/run files/runrev/rowid/segext/
  bankstats), skips staging/aux, refuses v0.3 `V1_MAGIC`, never mutates
  columnar files in enable/disable; 9 unit + 24 CLI tests; live PASS on fresh
  and heap+index+`pgrcolumnar`+by-reference archive clusters (982 files/2903
  blocks/34 columnar files/0 bad) with corrupt part/manifest/v0.3 negatives
  exiting 1.
- **W136/W138 test health:** fixed documented pre-existing failures in
  gravity_lowerv4 (641 passed), gravity_exec (299 lib + 3 standalone + 150
  suite), gravity_hosts (141 lib + suites), gravity_expr (30 lib + suite),
  gravity_driver (142 lib + 355 suite; spill 14/14) and nodes/abi breaker
  (`gravity_abi` dense partition `max_cap`, `WindowAgg`/`TidScan`/
  `TidRangeScan` plan variants registered, exec workarounds removed);
  `gravity_decompose` generator now rustfmt-formats `procfacts.rs` and
  `procfacts_is_the_generators_output` passes.
- **W137 release dry-run hosted:** added `.github/workflows/release-dry-run.yml`
  + shared `scripts/release/smoke_release_tarball.sh`; fixed hosted workflow
  bugs (container default shell -> bash, `ldd|head` SIGPIPE under pipefail,
  git safe.directory in container packaging step) in both release workflows.
  Hosted **Release dry-run run 51184393648** on 4dc442e2ae **success**:
  preflight, pinned supply-chain audit + source SBOM, Linux x86_64 dist build of
  all six binaries with <=GLIBC_2.34 check, packaging, unpacked smoke, and
  deterministic assemble/verify bundle all passed; no release/signing/
  attestation was performed.
- **Hosted CI/Wasm (ef330eda20):** CI 51185730195 **success**, Wasm 51185730173
  **success** (W133-W138 merged tree).

### Item 6 follow-up W139 (2026-12-23)

- **Old W133 soak preserved and container stopped:** W133's detached 24h run
  was already gap-tainted (960s host/VM suspend gap) and ended early at ~1h30m
  when OrbStack VM sleep wedged the Docker socket; after capturing
  `--status`/logs/inspect, `w133-soak-24h` was removed (`Exited (255)`).
  Original `out-24h/` left as-is; key evidence copied to
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/out-24h-gap-tainted/`
  (status snapshot, samples, checkpoints, metadata, README). Not a 24h PASS.
- **Clean wake-locked 24h run started (IN PROGRESS, not PASS):** fresh current
  main (`b3fefa20a3`) fast-profile artifact built in `rust:1.96-bookworm`
  (1m23s) and staged under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak/bin/` (`postgres`
  SHA-256 `32f380d99ed6233514fa81c72e27cdea01463f729855042a805963d3f357658c`);
  detached container `w139-soak-24h-clean` (id
  `317d111a03363f733841ca2c7ebc7d0dbe8423a8bc299104c52b14e9b605905e`) mounts
  artifact `/artifacts:ro`, worktree `/Users/nx3/ws_outrepo/pgrust-wt/w139-soak-clean`
  `/repo:ro` (keep worktree until completion), and output
  `/out` -> `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak/out-24h-clean/`;
  5,000 idle, ramp 5×15s, sample 30s, checkpoint 300s, hold 24h, default-on
  idle-tail. Host wake-lock: `caffeinate -dimsu -t 120000` (pid 23344,
  pid/log under `w139-soak/`). At 20m30s (`--status` 23:21:55Z, 43 samples):
  5,000/5,000 conns, 5,049 threads, 0 errors/timeouts/cancels/sampler/server
  errors, clean cadence `max_gap_s=30 missed_intervals~0`, latest 0.9753 RSS /
  0.9773 PSS MB/conn, 1200s checkpoint `pass=true` 0.9774 MB/conn (thin
  ~0.0226 margin; 300s/600s transient FAIL 1.0044/0.9986) — in progress, not
  a 24h PASS. Expected completion ~2026-12-23T23:02Z wall;
  collect after `long-soak-meta.json` `status=completed` with
  `bash scripts/soak/soak_long.sh --collect --output-dir
  /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak/out-24h-clean/run/soak`.
- **Soak automation hardening:** `soak_long.sh` rejects `--force` without
  `--collect`/mixed modes, handles omitted `--output-dir` before building the
  child command, and falls back to `long-soak-meta.json` for thresholds/
  interval; `linux_container_soak.sh` adds `--status`/`--collect` delegation;
  new offline `scripts/soak/test_soak_long.sh` (71 checks) + `soak_report.py
  --self-test` wired into `verify-all.sh --lane script-dry-runs`; docs add
  `caffeinate` wake-lock/OrbStack sleep guidance.

### Item 6 follow-up W139–W141 (2026-12-23)

- **W139 clean wake-locked 24h soak:** old W133 5k soak preserved under
  `w133-soak/out-24h-gap-tainted/` (last evidence ~0.9798 MB/conn, 0 errors,
  terminated by OrbStack VM sleep, no summary). Rebuilt fast-profile artifact
  from b3fefa20a3 (postgres SHA-256 `32f380d9...`) and started detached clean
  5k-idle 24h run `w139-soak-24h-clean` (`317d111a...`) with host
  `caffeinate -dimsu -t 120000` (PID 23344, pmset assertions active), output
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak/out-24h-clean/`.
  Early 23 min: 47 samples, 5000 conns/5049 threads, 0 errors/timeouts/cancels/
  sampler/server errors, `max_gap_s=30 missed_intervals~0`, latest **0.9718 /
  0.9738 MB/conn**, checkpoints 900s `pass=true` 0.9775 and 1200s `pass=true`
  0.9774 (300/600s transient FAIL 1.0044/0.9986); expected completion
  ~2026-12-23T23:02Z. Hardened `soak_long.sh`/`linux_container_soak.sh` and
  wired 71-check `test_soak_long.sh` into `script-dry-runs`; w139 worktree must
  be kept until the container completes/collects.
- **W141 PITR multi-timeline/archive corruption:** `pitr_drill.sh` gained
  `--target-timeline latest|N`, `--expect-timeline`, `--after-promote-sql`,
  `--promote-archive`; self-PITR live-validated timeline 1->2->3 multi-
  promotion/history from one base backup plus corrupt `.pgrc` part, truncated/
  garbage WAL, and missing timeline-history negatives (all exit 1); 58 offline
  tests; default gate `PASS_WITH_SKIPS`/exit 3; experimental PASS 4/0/0 (43 s).
- **W140 synchronous replication live verification/hardening:**
  `SyncRepWaitForLSN`/config/candidates/waiter release are live-functional
  (not no-op). New `sync_replication_drill.sh` live PASS: invalid
  `synchronous_standby_names` rejected, FIRST/ANY priority/quorum sync state,
  commit wait `IPC/SyncRep` when standby paused/killed, fallback to next
  candidate, `on` vs `remote_apply` replay semantics, cancel warning, dead
  standby blocks sync commit until `local`/cancel, promotion timeline 1->2
  preserves acked rows, inherited standby names block new writes until cleared.
  Native PG18.7 primary -> pgrust sync standby PASS; 19 replication offline
  tests + syncrep 10 lib tests pass; fixed stale "syncrep unported" comments
  and re-armed `ANNOUNCE_NEXT_TAKEOVER` on walsender thread reuse with unit
  test. Remaining: fencing/quorum manager/auto-failover, partitions/power-loss/
  soak/high-load, TLS+SCRAM sync (W142 later added), x86_64/release, hosted CI
  for new drill (W142 later wired `sync-rep` job).
- **Hosted experiments/release path:** experimental live drills run
  51173102611 on c6ab4aca7a **success** (self-PITR + replication TLS/SCRAM
  promotion + split-brain). Release dry-run run 51184393648 on 4dc442e2ae
  **success** (all five jobs incl. Linux x86_64 dist six-binary build, glibc
  <=2.34, packaging, smoke, SBOM/audit, bundle assemble/verify). Workflow bugs
  fixed in both release workflows (container bash shell default, ldd|head
  SIGPIPE, git safe.directory); a fresh dry-run on the final commit is
  dispatched after this merge.

### Item 6 follow-up W142 (2026-12-23)

- **Sync replication TLS/SCRAM, 2PC, bounded high-load, CI wiring:**
  extended `scripts/replication/sync_replication_drill.sh` with
  `--tls-scram` (disposable self-signed cert SAN IP:127.0.0.1, hostssl +
  scram-sha-256, mode-0600 passfile, sslmode=verify-full, hostnossl rejected,
  TLS verified via pg_stat_ssl on primary/replica1/replica2 clients, both
  walsenders and post-promote; secret never printed/in argv, removed with run
  dir), `twophase_sync` (`PREPARE TRANSACTION` and `COMMIT PREPARED` block on
  `SyncRep` while s1 paused, resume/release, row 350 visible/applied; dead s2
  blocks `PREPARE TRANSACTION` until cancel warning, local prepared state
  rolled back after restoring s1), and `high_load_sync` (bounded
  `--load-workers`/`--load-commits` psql commit workers measuring per-commit
  latency/throughput and verifying all acked rows on primary+s1 checksum and
  `sync_state=sync`, 2000 ms avg sanity bound not a production SLA). Report
  adds `production_supported=false`/`tls`/`two_phase`/`high_load`; offline
  tests now 23 (was 19). Wired new `sync-rep` job + `workflow_dispatch` input
  `sync_rep` in `.github/workflows/experimental-live-drills.yml` (offline
  tests, default trust drill, experimental `--tls-scram` drill in
  `postgres:18 --network none`, logs only, run dir/cert/key/passfile removed)
  and `sync-rep`/`sync-rep-tls` fail-closed validators in
  `scripts/ci/experimental_report.py`. Live on reused W140 Linux aarch64
  artifact (official PG18.7, no Rust change): offline 23/23; trust sync drill
  PASS exit 0 (10 steps; high-load 4x25=100 acked 100, 64 ms, 1562.5/s,
  latency ms min 0.066/avg 0.299/p95 0.923/max 2.160, checksum
  `100:6df89a1cf3906d84f616a01da2be22bf`); `--tls-scram` PASS exit 0 (11 steps;
  TLSv1.3 everywhere, non-SSL rejected; high-load 100 acked, 60 ms, 1666.7/s,
  min 0.101/avg 0.405/p95 1.033/max 1.708); report validators PASS; cleanup
  `LEFTOVER=0`, no secret markers; `script-lint`/`script-dry-runs`/actionlint
  PASS. Drill-only fixes: 2PC prepare local-state assertion replaced with row
  invisibility check (C MarkAsPrepared-then-SyncRepWait fidelity), COMMIT
  PREPARED must be a single psql statement (not combined with SET in one -c),
  promoted-node TLS probes use shared client env, acked-row query narrowed to
  400..403. Remaining: HA fencing/quorum manager/auto-failover, long
  soak/network partitions/power-loss, x86_64/release, pgrust primary -> native
  PG18 sync standby, pgrust cascading sync standby, cert rotation/mTLS/
  credential stores, hosted `sync-rep` CI dispatch. Still experimental
  disposable safety evidence, **not** production HA/failover; evidence outside
  repo under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w142-syncrep/`; see
  `docs/production/replication-live-results.md`.

### Final hosted verification for W139-W141 (3728868c12)

- **CI** run 51198664451 **success** (all 5 jobs).
- **Concurrency quality gates** run 51198760908 **success** (loom+shuttle,
  Miri 27, Docker ASan/TSan + pagepool TSan).
- **Wasm** run 51198766958 **success**.
- **Release dry-run** run 51198755039 **success** on final commit: preflight,
  pinned cargo-deny 0.22.3/cargo-audit 0.23.0 + CycloneDX SBOM, Linux x86_64
  dist six-binary build + <=GLIBC_2.34 check, packaging, unpacked smoke,
  deterministic assemble/verify bundle (no release/signing/attestation).
- **W139 clean 24h soak still in progress**: container `w139-soak-24h-clean`
  Up 49 min at 23:50Z, 92+ samples, checkpoint elapsed 2700s `pass=true`
  **0.9752 MB/conn**, slope -57.8 MB/h R² 0.014, 0 errors/timeouts/cancels/
  sampler/server errors, host `caffeinate -dimsu` PID 23344 active; expected
  completion 2026-12-23T23:02Z, worktree w139-soak-clean retained for mount.

### Bounded soak CI lane (W145, 2026-12-23)

- Added `.github/workflows/soak-ci.yml` (weekly Sunday 04:47 UTC +
  `workflow_dispatch`): `soak-offline` self-tests, fast-profile artifact build
  (`bin/{postgres,initdb,psql,share}`), and `bounded-soak` disposable
  `postgres:18` run (default 10m, 1000 idle + 64 active read-only, 4×5s ramp,
  15s samples, 120s checkpoints; validated inputs capped at 30m / 1500 idle +
  128 active). Threshold policy is report-only by default (honest analyzer
  FAIL is warned, not hidden; `enforce_thresholds=true` fails the job); hard
  failures (missing artifacts, timeout/SIGKILL/runtime rc, nonzero
  errors/timeouts/sampler/server errors/cancels, server death, cadence gaps,
  short duration, under-target connections) always fail. Uploads `soak-report`
  artifacts (Markdown/JSON report, container log/rc/meta, CSV/JSON, checkpoints,
  server/stop logs). **Not a 24h/72h replacement.**
- Script hardening: `soak_long.sh` preserves driver log + `status=aborted`
  metadata on early driver failure before `samples.csv`, maps HUP→129, and
  bounds interrupted TERM→SIGKILL escalation with
  `SOAK_LONG_KILL_GRACE_SECONDS` (default 30s);
  `linux_container_soak.sh` cleanup signals only its own `SERVER_PID` and
  `postgres -D <run-dir>/data` cluster processes (no broad `pkill -x
  postgres`), records `stop_status`/`signaled_pids` in `server-stop.log`, and
  embeds `soak_summary`/`long_soak_meta` in `container-meta.json`;
  `connection_soak.sh` also filters wrapper `--pgrep-pattern` command lines.
- Reporting/tests: new `scripts/soak/soak_ci_report.py` (hard gate + honest
  report-only/`--enforce-thresholds` policy + Markdown/JSON) with 6-case
  `--self-test`; `test_soak_long.sh` expanded to 101 checks (interrupt,
  early-abort log/meta, stuck-driver kill, report gate/policy/cadence/missing
  artifacts); `soak_ci_report.py --self-test` wired into
  `verify-all.sh --lane script-dry-runs`.
- Local Docker validation (workflow container command with W139 Linux arm64
  fast-profile artifact read-only, 5m hold, 1000 idle + 64 active, 15s samples,
  60s checkpoints; container `w145-soak-ci-local` removed after): container
  and soak rc 0, 24 rows/317s, 1064/1064 connections, 1113 threads, 0
  errors/timeouts/sampler/server/cancels, **0.9888 MB/conn** (peak 1.0273),
  slope −199.4 MB/h (R² 0.0879, 21 hold points; short-window transient), all 6
  analyzer checks PASS, cadence `max_gap_s=15 missed_intervals=0`, report gate
  PASS, cleanup `stop_status=stopped signaled_pids=3`. Evidence under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w145-soak-ci/bounded-1k64-5m/`
  and `run-local.sh`.
- Validation passed locally: actionlint (12 workflows), bash -n/shellcheck,
  `test_soak_long.sh` (101 checks), `soak_report.py`/`soak_ci_report.py`
  self-tests, `verify-all.sh --lane {script-lint,script-dry-runs,doc-paths,
  security-ratchet}`, `git diff --check`. Remaining: first hosted dispatch of
  `soak-ci.yml`; clean 24h W139 completion/collection and 72h G3 soak still
  pending; 5m bounded lane does not establish long-term stability/memory gate.

### Item 6 follow-up W142–W146 (2026-12-23)

- **W142 sync-rep TLS/SCRAM + 2PC + high-load + CI:** `sync_replication_drill.sh
  --tls-scram` (self-signed cert, hostssl/scram-sha-256/verify-full, hostnossl
  rejected, TLS on clients/replicas/walsenders/promoted node, no secrets),
  `twophase_sync` (paused standby blocks PREPARE TRANSACTION and COMMIT
  PREPARED on SyncRep; dead standby boundary), `high_load_sync` (4x25=100
  concurrent commits, all acked rows verified, 100 commits in 60-64 ms,
  ~1.6k/s); live trust and TLS+SCRAM runs PASS (11 steps, cleanup LEFTOVER=0);
  replication offline tests 23; `experimental-live-drills.yml` gets `sync-rep`
  job + validator + dispatch input (hosted dispatch pending).
- **W143 PITR objects/lifecycle:** self-PITR now exercises extension `intagg`,
  large objects (`lo_create`/`lo_put`/`lo_get`, multi-page, post-target
  excluded), long transactions (`abort`/`commit-before-target`/
  `commit-after-target` via new `--long-transaction-sql`/
  `--long-transaction-outcome`), tablespaces (`--relocate-tablespaces` with
  `pg_basebackup -T` mapping); fresh W143 artifact live `self-pitr` PASS
  4/0/0 (72 s), default gate PASS_WITH_SKIPS/exit 3, dry-run OK, offline tests
  **71 cases**, no Rust fix needed.
- **W146 full-feature extension PITR + WALGEN finding:** fresh
  `--features main_main/full` fast-profile artifact (`postgres` SHA-256
  `bd9fc673...`, 106 s build) live-validated `self-pitr` PASS 4/0/0 (79 s)
  with `pgcrypto` 1.4/`hstore` 1.8/`uuid-ossp` 1.1 table/custom function/btree+
  GIN indexes/post-target exclusion; new `pitr_drill.sh
  --verify-extension NAME[=VERSION]` and `live-pgrust-drills.sh
  --require-library-extensions` (fail-closed; default artifact skip with exact
  `could not access file` detail), offline tests **79 cases**, gate
  PASS_WITH_SKIPS/exit 3, dry-run OK, full smoke 11/0/0, no Rust fix needed.
  WALGEN investigation: `WalGen`/`missing_generation` and
  `XLOG_SMGR_TABLE_DIR_GEN` redo/description existed but no publish producer or
  `WALGEN` catalog loader was wired then (W149 later wired/live-validated the
  producer, loader and negatives). Remaining: other/`shared_preload_libraries`
  extensions, multiple/large tablespaces, multi-GB LOs, high-volume/MVCC/
  columnar scale, WALGEN hot-standby/scale, fsync/power loss, offsite/
  encryption, x86_64/release, hosted CI wiring (W153 switched the weekly
  workflow artifact to full features with `--require-library-extensions`;
  hosted Actions execution remains blocked), RTO/RPO.
- **W144 archived columnar checksums:** `pg_checksums --check` adds
  `--pgrc-archive DIR` and `--pgrc-spool DIR` (repeatable; auto-scans
  `PGDATA/pg_pgrc_spool`), validates archived `.pgrc`/manifest/sidecars/
  bankstats/sections/run files/runrev/rowid/segext/commit-pointer and spool
  entries through `pgrc_format` CRC chains, skips non-columnar/staging files,
  refuses v0.3, never mutates archive/spool in enable/disable; 39 tests;
  live PASS default (994 files/2915 blocks/91 columnar/0 bad), archive 7 parts
  + spool 7 entries PASS, corrupt/truncated/v0.3 negatives exit 1, disable/
  enable round-trip preserves 91 pgrc + archive files.
- **W145 soak CI hardening:** new `.github/workflows/soak-ci.yml` (weekly +
  manual bounded soak, default 10m/1000 idle+64 active, 30m/1500 cap,
  postgres:18 disposable container, report-only analyzer thresholds by default,
  `enforce_thresholds` option, artifacts always uploaded, never a 24h/72h
  replacement); `soak_ci_report.py` 6-case self-test, `soak_long.sh`/
  `linux_container_soak.sh` interrupted/cleanup hardening, `test_soak_long.sh`
  **101 checks**, wired into `script-dry-runs`; local Docker 5m 1000+64 run
  PASS 0 errors/cadence gaps, 0.9888 MB/conn (short-window).
- **W139 clean soak status:** still running (`w139-soak-24h-clean`, Up ~1h at
  00:16Z; latest checkpoint elapsed 4500s pass=true **0.9739 MB/conn**, slope
  -37 MB/h R² 0.03, 151 rows, 0 errors/timeouts/cancels; expected completion
  2026-12-23T23:02Z; worktree w139-soak-clean kept for mount).
- **Hosted final gate blocker:** GitHub Actions dispatch/push runs for commits
  after c59b1b4758 were rejected/absent (`HTTP 422 Actions has been disabled
  for this repository` from workflow_dispatch; repo permissions API still says
  enabled=true). Last green hosted evidence remains CI/QG/Wasm/Release dry-run
  on 3728868c12 (runs 51198664451, 51198760908, 51198766958, 51198755039) and
  earlier experimental-live-drills run 51173102611; final W142-W145 tree still
  passes local script-lint/script-dry-runs/doc-paths/security-ratchet, 79 PITR
  tests, 23 replication tests, 39 pg_checksums tests, 101 soak tests. Hosted
  rerun needs Actions re-enabled by repository owner/GitHub (external blocker).

### Item 6 follow-up W146–W150 (2026-12-23)

- **W146 full-feature extension PITR:** built fresh `main_main/full` fast-profile
  Linux artifact (`postgres` SHA-256 `bd9fc673...`, 48 extended controls);
  `pitr_drill.sh` adds `--verify-extension`; self-PITR live-validated
  `pgcrypto`/`hstore`/`uuid-ossp` with tables/hstore+GIN/custom HMAC/AES/
  `uuid_generate_v5`, post-backup/post-target rows/indexes/functions, recovery
  extension versions and data; fail-closed `--require-library-extensions`
  (default-feature artifact skips with explicit `could not access file
  "pgcrypto"`, require mode exits 1); full live self-PITR PASS 4/0/0 (79s),
  default gate PASS_WITH_SKIPS/exit 3, full smoke PASS 11/0/0; offline tests
  **79**. WALGEN finding: `WalGen`/generation redo exists but no publish
  producer emitted it and no catalog loader read WALGEN (later wired by W149).
- **W147 pg_checksums WAL-assisted archive binding:** `--wal-dir=DIR`
  (repeatable, `--check` only) scans exact `<24-hex>` WAL segments via shared
  xlogreader, decodes pgrc `FILE_REF` records only, derives archive/spool names
  from timeline/LSN/segment size, verifies locator/length/masked CRC; missing
  or mismatched references exit 1 (summary Columnar WAL references/bound/
  missing/bad); `--enable/--disable` reject `--wal-dir`; 46 tests; live W128
  artifact PASS 7/7 archive + 7/7 spool bindings, unreferenced extra okay,
  missing/swapped/corrupt archive negatives exit 1 (swapped valid archive fails
  binding despite standalone pass).
- **W148 sync-rep high-load soak + cross-flavor:** `sync_replication_drill.sh`
  gains `soak_sync_faults` (bounded continuous `synchronous_commit=on`
  workers, per-commit latency p50/p95/p99, acked-id verification primary+sync
  standby, mid-soak standby SIGSTOP pause/restart waiters release, C
  statement_timeout semantics) and `--replica-flavor native` (pgrust primary ->
  official PG18.7 sync standbys). Live PASS: trust 30s x4 **21,976 acked,
  752.7/s, p99 6.56ms**; TLS/SCRAM+2PC+soak **23,727 acked, 803.7/s, p99
  6.25ms**; native PG18.7 standbys **18,711 acked, 627.7/s, p99 9.57ms**;
  0 errors/timeouts, all acked rows on primary+standby sync_state=sync,
  queued waiters 5/4 released, statement_timeout ignored, promotion timeline
  1->2; offline tests **30**; workflow sync-rep job updated for cross-flavor
  + soak validation. No Rust changes needed.
- **W150 sync-rep cascading sync standby + promotion chain + 120 s soak:**
  `sync_replication_drill.sh` adds `--cascade` (primary -> sync s1 ->
  cascading s3: C gate makes cascading walsender async-only `sync_priority=0`
  even when s1 names s3; acked rows reach s3; paused s1 replay blocks primary
  `remote_apply` on `SyncRep` while s3 receives received-not-replayed WAL; dead
  s3 does not block primary sync commits; s3 follows promotion to timeline 2)
  and `--promotion-chain` (rebuild s3 from promoted s1 via official
  pg_basebackup+verify, attach as sync standby, acked rows 700..703, promote
  to timeline 3 preserving acked rows/checksum, copied sync names block row
  704 until cleared; TLSv1.3 across chain). Report adds cascade/promotion_chain
  fields; offline tests **34**; workflow sync-rep trust/TLS/native runs pass
  flags + fail-closed validators updated. Live on reused W140 Linux aarch64
  artifact under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w150-syncrep/`
  (no Rust change/bug found): trust 120 s x4 **87,435 acked, 729.4/s, p50/p95/
  p99 3.389/6.397/9.413 ms**; TLS/SCRAM 60 s x4 **45,992 acked, 771.9/s,
  p50/p95/p99 3.117/5.974/8.908 ms**; native PG18.7 standbys 30 s x4 **23,210
  acked, 781.1/s, p50/p95/p99 3.018/5.064/7.055 ms**; 0 worker errors, all
  pause/restart waiters released, cascade/chain checksums matched. Still
  experimental disposable safety/semantics evidence, not production HA/SLA:
  fencing/quorum/automatic failover, hours/24-72h soak, partitions/netem/
  multi-host, power-loss/fsync, x86_64/release, long chains, cert rotation/
  mTLS/credential stores and hosted workflows remain open.

- **W156 sync-rep partition proxy + TLS cert/credential rotation:**
  `sync_replication_drill.sh` adds `--partition-proxy` (+ `--proxy-port`
  55456, `--proxy-delay-ms` 20, `--proxy-commits` 20) with a privilege-free
  Perl-core TCP proxy `scripts/replication/tcp_partition_proxy.pl` (works under
  `postgres:18 --network none`, TLS end-to-end) and `--cert-rotation` (requires
  `--tls-scram`: disposable CA/leaf + client trust bundle reload via
  SIGHUP/`pg_reload_conf`, `openssl s_client -starttls postgres` new
  serial/fingerprint/not_after checks, old established session preserved,
  old-only CA rejected, walsender reconnect, SCRAM password mode-0600 passfile
  rotation old-rejected/new-accepted, logs scanned for secrets). Live on reused
  W140/W150 Linux aarch64 artifact under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w156-syncrep/`: trust 20 ms
  delay + cascade/chain + 10 s soak PASS 15 steps (acked proxy rows
  `500,510,511,512` checksum `4:269fb4092f6d6c114573d317eac20ecf`, latency p99
  88.3 ms, 237 soak acked/0 errors); TLS/SCRAM 50 ms delay + cert rotation +
  proxy + cascade/chain + 10 s soak PASS 17 steps (serial `1001->2002`, old CA
  rejected, old session preserved, old password rejected/new accepted, proxy
  latency p99 152.2 ms, 91 soak acked/0 errors); offline tests **60**;
  `experimental_report.py` and workflow TLS run fail-closed on new fields.
  Script-only fixes: proxy-port passfile entry, secret statement-log
  suppression, soak drain monitor; no pgrust Rust TLS/walsender/sync-rep bug
  found (reload works, old sessions survive). Still experimental disposable
  single-host evidence: no fencing/quorum/auto-failover, hours/24-72h soak, real
  multi-host network/netem, power-loss/fsync, external PKI/HSM/mTLS credential
  stores, x86_64/release, or hosted workflow dispatch.
- **W159 sync-rep partition-triggered failover + split-brain + rejoin/rebuild
  chain:** `sync_replication_drill.sh` adds `--partition-failover` (requires
  `--partition-proxy`) + `--failover-fence-policy unfenced|stop`: fresh
  disposable primary+s1 split-brain phase with proxy drop blocking sync commit
  on `SyncRep` (canceled; C cancel completes row 802 locally without sync ack),
  old-primary local-only rows while unfenced (or manually SIGSTOPped with
  `stop`, still no automatic fencing), s1 `pg_promote(true, timeout)` to TLI2
  while old primary stays TLI1, acked rows 800/801 + checksum preserved on
  promoted and local-only rows absent, inherited `synchronous_standby_names`
  block-until-cleared (row 803 cancel-local), old primary wiped/rebased from
  promoted s1 via official `pg_basebackup`+`pg_verifybackup`, async then sync
  rejoin with local-only rows excluded, new sync rows 820..822, and second
  promotion to TLI3 preserving acked rows 800/801/820/821/822 + full checksum
  (copied sync names block-until-cleared on rebuilt node, rows 824/825 after).
  Report `partition_failover` block fail-closed validated by
  `experimental_report.py`/workflow trust+TLS sync-rep runs (native unchanged);
  65 offline tests. Live on reused W140 Linux aarch64 artifact under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w159-syncrep/`: trust 16 steps,
  TLS/SCRAM+cert-rotation 18 steps, stop-policy 12 steps all PASS; TLS rejoin
  walsender/second-promote client TLSv1.3; no Rust bug found. Remaining:
  automatic fencing/quorum/leader election/auto-failover (manual stop policy
  only), hours/24-72h soak, true power-loss/fsync faults, real multi-host
  network/netem latency, external PKI/HSM/mTLS credential stores, arbitrary
  chain lengths, x86_64/release/CI dispatch.
- **W149 WALGEN publication/loader wiring + live PITR negatives:** logged
  columnar publishes now emit `XLOG_SMGR_TABLE_DIR_GEN` and write/replace
  `dir/WALGEN` via tmp + durable rename; `MANIFEST_RESERVED_WALGEN`
  (reserved bit, legacy optional) and `catalog::load_dir_with` validate
  `WALGEN` against manifests/parts/chain with typed `missing_generation`/
  corrupt/mismatch refusals. Fresh Linux arm64 fast-profile artifact
  (`postgres` SHA-256 `7ed600e6...`, `pg_waldump` `17133312...`); live:
  `pg_waldump` 10 `TABLE_DIR_GEN` records, BASE1 PITR preserved `WALGEN`,
  BASE1 with `WALGEN` deleted rebuilt it by redo, removed/truncated/missing-
  generation/removed-part negatives exit 1 with typed refusals, existing
  `columnar,self-pitr` harness PASS 5/0/0 (85s); offline `pgrc_write` 317,
  `pgrc_am` 223, `pgrc_wal` 22, `pgrc_qa_suite` 43, `pgrc_format` 174 plus
  storage/rmgr/catalog_storage tests green. Remaining: WALGEN hot-standby/
  failover/multi-table/DDL/power-loss soak and broader PITR scale/extension/
  tablespace/archive/CI gaps; artifact built with image rustc 1.96.1.
- **W139 clean 24h soak ongoing:** at 00:41Z Up 2h, 202 samples, checkpoint
  elapsed 6000s pass=true **0.9735 MB/conn**, slope -22.1 MB/h R² 0.023,
  0 errors/timeouts/cancels/sampler/server errors; expected completion
  2026-12-23T23:02Z; `w139-soak-clean` worktree kept for mount.
- **Hosted blocker persists:** `gh workflow run wasm.yml` still returns HTTP
  422 `Actions has been disabled for this repository`; no hosted runs for
  commits after c59b1b4758. Final local lanes on 2b2a0b9b68 pass (doc-paths,
  script-lint, script-dry-runs, security-ratchet; 79 PITR / 30 replication /
  46 pg_checksums / 101 soak tests). Owner/GitHub must re-enable Actions before
  hosted CI/Wasm/Quality-gates/Release dry-run/Experimental live drills/Soak CI
  can run on the final commit.

### Item 6 follow-up W149–W151 (2026-12-23)

- **W149 WALGEN publisher/loader wiring:** columnar publish now emits
  `XLOG_SMGR_TABLE_DIR_GEN` and writes/replaces `PGDATA/.../WALGEN` via
  tmp+fsync+rename under crit section; `MANIFEST_RESERVED_WALGEN` marks stamped
  generations; catalog loader reads/validates WALGEN against manifests/parts/
  base chain with typed `missing_generation`/corrupt/mismatch refusals and
  legacy unstamped dirs remain readable. Fresh Linux arm64 artifact
  (`postgres` SHA-256 `7ed600e6...`, image rustc 1.96.1): `pg_waldump` showed
  10 `Storage TABLE_DIR_GEN` records; PITR preserved WALGEN, deleted WALGEN
  was rebuilt by redo, removed/truncated/mismatch/removed-part negatives exit
  1 with typed errors; existing `columnar,self-pitr` harness PASS 5/0/0 (85s);
  offline pgrc_write 317 / pgrc_am 223 / pgrc_wal 22 / pgrc_qa_suite 43 /
  pgrc_format 174 etc green; ratchet lowered unwrap 13968->13967.
- **W150 sync-rep cascading + promotion chain:** `--cascade` (primary -> sync
  s1 -> cascading s3, cascading walsender async-only gate, acked rows/checksum,
  paused s1 replay blocks remote_apply, dead s3 non-blocking/restart catch-up,
  s3 follows promotion timeline 2) and `--promotion-chain` (rebuild s3 from
  promoted s1 via official pg_basebackup+verify, ack 700..703, promote
  timeline 3 preserving acked rows/checksum, inherited sync config blocks until
  cleared; TLSv1.3 across chain). Live on reused W140 artifact: trust 120s x4
  **87,435 acked, 729.4/s, p99 9.413ms**; TLS/SCRAM 60s x4 **45,992 acked,
  771.9/s, p99 8.908ms**; native PG18.7 standbys 30s x4 **23,210 acked,
  781.1/s, p99 7.055ms**; 0 errors, waiters released; 34 offline tests; no
  Rust change.
- **W151 pg_checksums manifest/generation binding:** with PGDATA columnar dirs
  plus `--pgrc-archive`/`--wal-dir`, `--check` validates CURRENT->newest
  manifest, every manifest vs live parts (names/lengths/footer offsets/rows/
  geometry/grain/schema fingerprint/relfilenumber), DV, bankstats/sections/
  stats runs/runrev, archive/spool binding to live manifest chain
  (patch-aware part header/footer), and FILE_REF to live table dir+manifest;
  missing/corrupt/stale CURRENT, missing/corrupt/swapped manifests, swapped
  part, unreferenced extra archive part, WAL table mismatch all exit 1;
  52 tests (13 unit + 39 CLI); live clean archive+WAL PASS (table bindings 1,
  archive 7, WAL 7/7, 0 bad), spool 7/7 bound; `.partial` ignored/documented.
- **W139 clean soak intermediate:** latest checkpoint 01:21:14Z / elapsed
  8400s / 281 rows: `mb_per_conn=0.9740` and 0 errors/timeouts, but
  `pass=false` due short-window slope +28.7 MB/h (R² 0.073) exceeding the
  unchanged 1.0 MB/h threshold; container `w139-soak-24h-clean` still Up
  ~2h20m, expected completion 2026-12-23T23:02Z; final 24h summary still
  pending and must be reported honestly (do not raise thresholds).
- **Hosted blocker persists:** `gh workflow run wasm.yml` still HTTP 422
  `Actions has been disabled for this repository.` No hosted runs for commits
  after c59b1b4758; last green hosted evidence remains 3728868c12 (CI
  51198664451, QG 51198760908, Wasm 51198766958, Release dry-run 51198755039)
  and experimental-live-drills 51173102611. Final tree d0a981836f local lanes
  pass (doc-paths/script-lint/script-dry-runs/security-ratchet; pg_checksums
  52 tests; pitr 79; replication 34; soak 101; pgrc_am 223 etc).

### Item 6 follow-up W153 (2026-12-23)

- **W153 full-feature extension PITR on W149+ WALGEN tree + workflow
  full-artifact:** built fresh current Linux arm64 fast-profile artifact from
  `afc16a8350` with all six binaries and `--features main_main/full`
  (`postgres` SHA-256 `4818f186...`, 48 extension controls, 96 s, isolated
  cargo volumes); live in Docker `postgres:18` (official PG18.7 tools):
  experimental `self-pitr --experimental-pgrust-pitr --require-library-extensions`
  **PASS 4/0/0** (53 s), default gate **PASS_WITH_SKIPS** 3/0/1 (exit 3),
  dry-run **DRY_RUN** 1/0/3, require-without-experimental exit 2, full
  `core,columnar,health,supervisor` smoke **PASS 11/0/0**, offline
  `test_pitr_drill.sh` **79/79**. `pgcrypto` 1.4/`hstore` 1.8/`uuid-ossp` 1.1
  verified (`extensions=3`), plus intagg/LO/long-tx/tablespace/timeline/
  columnar/by-reference and expected negatives; WALGEN stamps
  (`pgrc-walgen 1` entries) present in source/basebackups and accepted through
  columnar PITR recovery. No pgrust extension/PITR/columnar-WALGEN bug found;
  no Rust fix. `.github/workflows/experimental-live-drills.yml` now builds all
  six packages with `--features main_main/full`, checks extension controls,
  and `self-pitr` passes `--require-library-extensions`;
  `scripts/ci/experimental_report.py self-pitr` fails closed on skipped
  library-extension coverage (rejects W149 default artifact, accepts W153
  full). Local actionlint/shellcheck/verify-all lanes pass; **hosted CI still
  blocked** by Actions disabled (HTTP 422), no hosted run claimed. Evidence
  under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w153-pitr-full/`.
- **Remaining gaps:** WALGEN hot-standby/streaming/failover/multi-table/DDL/
  power-loss/scale; other/`shared_preload_libraries` extensions; multiple/
  large tablespaces; multi-GB/import-export LOs; high-volume/MVCC/columnar
  scale; prepared/two-phase xacts; archive retention/backlog; ENOSPC/EIO/
  fsync/power loss; offsite/encryption; x86_64/release; RTO/RPO; hosted CI
  blocked by repository Actions disabled. Experimental small-scale evidence,
  not production PITR; native PG18 remains source of truth.

### Item 6 follow-up W152 (2026-12-23)

- **W152 WALGEN lifecycle/hot-standby/failover drill:** added
  `scripts/replication/walgen_lifecycle_drill.sh` (`--check`/gating/no-promote)
  and 15 offline cases in `scripts/replication/test_replication_drills.sh`
  (49 passed). Live Linux arm64 Docker `postgres:18` run on the reused W149
  artifact (`postgres` SHA-256 `7ed600e6...`, official PG18.7 tools) passed 18
  stages: 5-table publish/flush/compact; ALTER ADD/DROP/RENAME COLUMN;
  TRUNCATE and ALTER TYPE relfilenumber changes; VACUUM FULL renumber; 4-round
  reclaim + DROP; clean and SIGQUIT crash restart (removed `ddl_t/WALGEN`
  rebuilt by `TABLE_DIR_GEN` redo); 60 `Storage TABLE_DIR_GEN` records across
  7 table dirs matching WALGEN; official `pg_basebackup -X stream -c fast` +
  `pg_verifybackup`; pgrust hot-standby streaming of post-backup DDL/
  TRUNCATE/ALTER TYPE/VACUUM FULL/create+drop with matching checksums/WALGEN
  and read-only enforcement; pause/resume; SIGKILL while paused + restart;
  four typed WALGEN recovery negatives (corrupt/removed/stale/missing-
  generation on a fresh post-CHECKPOINT recovery copy with primary stopped;
  unaffected table still readable; restore recovers); experimental promotion
  `pg_promote(true, 90)` timeline 1->2 with post-promote WALGEN publish/new
  table + clean restart. Default gated run exited 3 and `--no-promote` exited
  0 live; bash -n/ShellCheck/doc-paths/script-lint/script-dry-runs/
  security-ratchet passed; **no pgrust Rust bug found, no Rust change**.
  Evidence under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w152-walgen/`;
  details in `docs/production/pitr-pgrust-live-results.md` (W152 addendum).
  Still open: fsync/EIO/ENOSPC/power-loss fault injection, multi-node
  partition/fencing/automatic failover, scale soak, x86_64/release,
  scheduled CI wiring, WALGEN repair path.

### Item 6 follow-up W152–W155 (2026-12-23)

- **W152 WALGEN lifecycle + hot-standby/failover drill:** new
  `scripts/replication/walgen_lifecycle_drill.sh` (`--check`, gates,
  `--no-promote`, evidence-dir) + 15 offline cases (replication tests now
  **49**). Live Linux aarch64 Docker `postgres:18` on W149 artifact
  (`postgres` SHA-256 `7ed600e6...`): 18 stages PASS — 5-table
  publish/flush/compact; ALTER ADD/DROP/RENAME COLUMN; TRUNCATE and ALTER TYPE
  relfilenumber changes; VACUUM FULL renumber; 4-round reclaim+DROP; clean and
  SIGQUIT crash restart (deleted `ddl_t/WALGEN` rebuilt by TABLE_DIR_GEN redo);
  `pg_waldump` 60 TABLE_DIR_GEN records across 7 dirs; official
  `pg_basebackup`/`pg_verifybackup` + pgrust hot-standby streaming of DDL/
  TRUNCATE/ALTER TYPE/VACUUM FULL/create+drop with matching checksums/WALGEN
  and read-only enforcement; pause/resume; SIGKILL/restart catch-up; four
  typed WALGEN recovery negatives (corrupt/removed/stale/missing-generation on
  post-CHECKPOINT recovery copy with primary stopped; unaffected table readable,
  restore recovers); experimental promotion timeline 1->2 with post-promote
  WALGEN writes/restart; default gate exit 3 / `--no-promote` exit 0. No Rust
  change/bug found; still open: fsync/EIO/ENOSPC/power-loss fault injection,
  multi-node partition/fencing/auto-failover, scale/soak, x86_64/release, CI
  wiring, WALGEN repair path.
- **W153 full-feature extension PITR on W149+ WALGEN tree + workflow:** built
  fresh current `main_main/full` Linux arm64 artifact (`postgres` SHA-256
  `4818f186...`, all six binaries, 48 extension controls, 96 s); live Docker
  `postgres:18 --network none`: `self-pitr --experimental-pgrust-pitr
  --require-library-extensions` PASS 4/0/0 (53 s) with pgcrypto 1.4/hstore
  1.8/uuid-ossp 1.1 extensions=3 + 12 verify-SQL + intagg/LO/long-tx/
  tablespace/timeline/columnar/by-reference; default gate PASS_WITH_SKIPS
  3/0/1 (exit 3), dry-run DRY_RUN 1/0/3, require-without-experimental exit 2,
  full smoke PASS 11/0/0, offline 79/79; `.github/workflows/experimental-live-drills.yml`
  build-artifact now builds six binaries with `main_main/full`, checks extension
  controls, self-pitr requires library extensions, and `experimental_report.py`
  fails closed on skipped extension coverage; WALGEN stamps present in
  source/basebackups and recovered by columnar PITR; no Rust change needed.
- **W154 pg_checksums WALGEN record binding:** `--check --wal-dir` decodes
  `RM_SMGR_ID` info `0x80` (`XLOG_SMGR_TABLE_DIR_GEN`: 12B locator + 32B
  `WalGen`) and binds each live table's WAL generation chain to live WALGEN
  entries, CURRENT/held manifest generations/publishers/prev_gen/
  MANIFEST_RESERVED_WALGEN and newest WAL gen/base/publisher; detects malformed
  records, missing/stale/tampered/corrupt WALGEN, WAL ahead/behind, base/
  publisher mismatch, missing intermediate generation, duplicate conflicts,
  held-manifest stamp divergence; legacy unstamped dirs allowed, absent locator
  records ignored; fixed recycled/stale-page zero-tail scan; 47 CLI + 13 unit
  tests; live W149 artifact 14 TABLE_DIR_GEN final 1..14 bound (missing 0/bad
  0, PGDATA unchanged), missing/stale/tampered/corrupt and WAL ahead/behind
  negatives exit 1; enable/disable reject/unchanged.
- **W155 WALGEN publish fault injection + offline repair:** new
  `scripts/ops/walgen_fault_shim.c` one-shot `LD_PRELOAD` fsync/fdatasync/
  rename/open/dir-fsync fault shim (`test_walgen_fault_shim.sh` PASS), live
  `scripts/ops/walgen_fault_repair_drill.sh` (19 offline cases) and offline
  `pg_checksums --repair-walgen` mode (`repair.rs`, candidate validation in
  `walgen.rs`, 51 CLI + 13 unit tests; clippy/fmt/metadata/workspace-deps/
  security-ratchet pass). Live Linux arm64 on W149 artifact + fresh
  `pg_checksums` (`c4dddc2e...`) + shim (`a637e64b...`): 16 PASS stages —
  fsync(WALGEN.tmp) EIO/ENOSPC, rename(WALGEN.tmp->WALGEN) EIO, table-dir
  fsync EIO, open(WALGEN.tmp) EACCES each fired -> PANIC/SQL rc 2, failed row
  absent, committed state safe, auto-recovery + retry publish + clean restart
  aligned; final read-only `--check --wal-dir` 18 generations bound/0 bad;
  repair of missing/corrupt/stale/tampered WALGEN restored exact `(8 758,9 758)`
  stamp and `--check` + server reload passed; WAL ahead/behind and broken
  CURRENT/manifest refused exit 1 with no file changes. W152 lifecycle
  regression PASS (16 stages, `--no-promote`). Remaining: true power-loss/
  torn-write/filesystem ENOSPC/dm-error lab, multi-node partition/fencing/
  auto-failover, scale soak, x86_64/release, scheduled CI wiring, automatic
  repair (explicit offline operator action only).
- **W139 clean 24h soak intermediate:** container `w139-soak-24h-clean` Up 3h
  at 01:56Z; checkpoint elapsed 10500s/343 rows: `mb_per_conn=0.9751`, 0
  errors/timeouts/cancels/sampler/server errors, but `pass=false` due slope
  +43.3 MB/h (R² 0.24) exceeding unchanged 1.0 MB/h threshold; expected
  completion 2026-12-23T23:02Z; `w139-soak-clean` worktree retained for mount.
- **W157 local Linux release dry-run equivalent (2026-12-23):** with hosted
  Actions disabled (`HTTP 422`), clean commit `43a5936828eb` ran the current
  tree's release path locally in Docker (`rust@sha256:a339861...`/Debian 12 +
  Rust 1.96.0, isolated cache/target under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w157-release/`): dist
  `main_main/full` build of all six binaries (359 s, max `GLIBC_2.34` each),
  reproducible `pgrust-0.4-beta-linux-aarch64.tar.gz` (33,784,480 bytes,
  SHA-256 `05eceb3ac14a7f6dfb5819bb0ec45cdc688e2b9976edeee59e6aef9341604b7d`),
  `generate_sbom.sh` with `cargo-cyclonedx 0.5.10` (CycloneDX 1.5, 1,046
  components, SHA-256
  `b5845a3f5891006f2129aca3dcc3e009ca88cb30f8401482730d54bfe896d526`),
  `assemble_release_assets.sh` + `--verify-only` + `sha256sum -c SHA256SUMS`
  deterministic PASS, and `smoke_release_tarball.sh` in `postgres:18
  --network none --user postgres` PASS (`SMOKE_OK`, live SQL/columnar +
  `pg_controldata`/`pg_checksums`/`pg_waldump`). No release script/smoke fix
  needed. Dry-run/local evidence only: no tag/release, no signing or faked
  attestations; hosted dry-run/release run URLs, Linux x86_64, macOS
  build/smoke, provenance attestations, container SBOM/publish remain open
  (Actions disabled).
- **Local final verify on adac8d3110:** lanes `proofs-manifest`,
  `workspace-hygiene`, `script-lint`, `script-dry-runs`, `security-ratchet`,
  `doc-paths`, `gaps` all rc=0; tests `pg_checksums_cli` 47 CLI (13 unit),
  `pgrc_am` 223/6 ignored, `pgrc_wal` 22, replication offline 49, PITR offline
  79, soak 101 all pass. Hosted Actions still disabled (`HTTP 422 Actions has
  been disabled for this repository`); last green hosted evidence remains
  3728868c12 (CI 51198664451, QG 51198760908, Wasm 51198766958, Release
  dry-run 51198755039) and experimental-live-drills 51173102611.

### Item 6 follow-up W155–W157 (2026-12-23)

- **W155 WALGEN fault injection + explicit repair:** added `scripts/ops/
  walgen_fault_shim.c` + `test_walgen_fault_shim.sh` (one-shot LD_PRELOAD
  EIO/ENOSPC/EACCES on WALGEN tmp fsync/open, rename tmp->WALGEN, table-dir
  fsync), `walgen_fault_repair_drill.sh` live Linux arm64 `postgres:18` **16
  PASS stages** (fsync_tmp EIO/ENOSPC, rename EIO, fsync_dir EIO, open_tmp
  EACCES: SQL rc2 PANIC, old stamp preserved except uncommitted gen 13 after
  dir-fsync EIO which loader treats uncommitted and retry gen 15 replaces;
  retries/recovery/clean restart aligned; final `pg_checksums --check
  --wal-dir` 18 WAL generations bound/0 missing/bad/0 bad columnar; W152
  lifecycle regression 16 PASS), 19/19 offline drill tests. Added explicit
  offline `pg_checksums --repair-walgen --wal-dir` (`repair.rs`): stopped
  cluster + >=1 WAL dir, plan-all-before-write, reconstruct only provable
  missing/corrupt/stale/tampered WALGEN via tmp+fsync+rename+dir-fsync, refuses
  WAL ahead/behind, conflicts, missing intermediate/base evidence, broken
  CURRENT/manifest, legacy-with-records (exit 1, zero writes); live repaired
  stamps pass `--check --wal-dir` and server reload rows=5. `pg_checksums_cli`
  **51 CLI + 13 unit** tests pass; error-return shim only, true power-loss/
  torn-sector hardware/VM lab and automatic repair remain open.
- **W156 sync-rep network partition proxy + TLS cert/credential rotation:**
  added `scripts/replication/tcp_partition_proxy.pl` (Perl core TCP proxy,
  works `--network none`, no privileges, TLS end-to-end) and
  `--partition-proxy` (`SIGSTOP` freeze -> sync commit blocks on SyncRep;
  `SIGUSR1` drop -> walsender gone/sync commit blocks, old primary local row
  511 commits while s1 in recovery `automatic_failover/fencing=false`;
  `SIGUSR2` resume reconnect/catch-up/releases blocked row, checksum verified;
  per-direction delay latency) and `--cert-rotation` (requires `--tls-scram`:
  rotate CA/leaf/client trust bundle via pg_reload_conf, new serial 1001->2002
  fingerprint/not_after, old CA rejected, established TLS session survives
  same pid, walsenders reconnect TLSv1.3 with new cert, SCRAM passfile/password
  rotation mode0600 old rejected/new accepted, no secret leak). Live Linux
  arm64 `postgres:18` on W140 artifact: trust+proxy 20ms+chain+10s soak PASS
  15 steps, proxy acked rows 500/510/511/512 checksum match, 20 commits p99
  88.294ms/avg 49.943ms, soak 237 acked/0 errors; TLS+cert-rotation+proxy
  50ms+chain+10s soak PASS 17 steps, rows 480/481/482, 20 commits p99
  152.191ms/avg 115.970ms, soak 91 acked/0 errors; 60 offline tests.
- **W159 sync-rep partition-triggered failover/split-brain/rejoin chain:**
  added `--partition-failover` (requires `--partition-proxy`) and
  `--failover-fence-policy unfenced|stop` to `sync_replication_drill.sh`:
  fresh disposable cluster, proxy drop blocks a sync commit on `SyncRep`
  (canceled; C cancel completes row 802 locally without sync ack), old primary
  accepts local-only row 810 and (unfenced) 811 or is manually SIGSTOPped
  before promotion with `stop`, s1 `pg_promote` to TLI2 while old primary stays
  TLI1 (timeline divergence), acked rows 800/801 checksum preserved and
  local-only rows absent on promoted, inherited sync names cleared (row 803
  cancel-local), old primary stopped/wiped/rebuilt from promoted s1 via
  official `pg_basebackup`+`pg_verifybackup`, rebased async then sync with
  local-only rows excluded, new sync rows 820/821/822, second promotion to
  TLI3 preserving acked rows `800,801,820,821,822`/checksum and clearing copied
  sync names (row 823 cancel-local, post rows 824/825). Live Linux arm64
  `postgres:18` on reused W140 artifact: trust 16 steps, TLS/SCRAM+cert
  rotation 18 steps, stop-policy 12 steps PASS; TLS rejoin walsender and
  second-promote client TLSv1.3; report `partition_failover` fail-closed
  validated by `experimental_report.py` and workflow trust/TLS sync-rep runs;
  65 offline tests; no Rust bug found. Still experimental disposal
  single-host characterization, not production HA/fencing/SLA (no automatic
  fencing/quorum/auto-failover, hours soak, power-loss/fsync, real multi-host
  network, arbitrary chain, external PKI/HSM/mTLS, or hosted workflow dispatch).
- **W157 local Linux release dry-run equivalent:** built current 43a5936828
  Linux arm64 **dist** six-binary `main_main/full` artifact in digest-pinned
  Debian 12 `rust@sha256:a339861...` (359 s; 876-file share); all six
  stripped ELF64 AArch64 PIE max **GLIBC_2.34**; `build_release.sh` clean tree
  (dirty:false) two runs byte-identical; CycloneDX 1.5 SBOM via pinned
  cargo-cyclonedx 0.5.10 (1,046 components, 1,161 lock packages); assemble +
  `--verify-only` + SHA256SUMS PASS; `smoke_release_tarball.sh` in `postgres:18
  --network none --user postgres` SMOKE_OK (six binaries version/help, fresh
  initdb, pg_controldata 1800, pg_checksums 0 bad/version1, live SQL/columnar
  PostgreSQL 18.6 pgrust 0.4-beta build 43a5936, clean SIGINT, bounded
  pg_waldump, root->runuser re-exec); tarball 33,784,480 B SHA-256
  `05eceb3a...04b7d`, evidence under `w157-release/`; no release script/smoke
  fix needed; Linux x86_64/macOS/cargo-deny-audit/SBOM-syft not rerun locally.
- **W139 soak status (06:26Z):** `w139-soak-24h-clean` Up 7h; sample cadence
  shows a large host/VM suspend gap between 02:36Z and 06:22Z (~3.7h, rows
  frozen at 423 until wake despite host caffeinate PID 23344—likely lid
  close/forced sleep/OrbStack pause); latest checkpoint elapsed 26700s/440
  rows `mb_per_conn=0.9781`, 0 errors/timeouts/cancels/sampler/server errors,
  `pass=false` due slope +26.2 MB/h R² 0.23; even after wall completion
  23:02Z this run is gap-tainted and needs awake/lid-open dedicated Linux
  rerun for clean 24h/72h G3 evidence.
- **Local verification (b564ba929c):** `verify-all.sh` lanes `proofs-manifest`,
  `workspace-hygiene`, `script-lint`, `script-dry-runs`, `security-ratchet`,
  `doc-paths`, `gaps` pass; `pg_checksums_cli` 51 CLI+13 unit, `test_walgen_
  fault_repair_drill.sh` 19, `test_replication_drills.sh` 60, `pgrc_am` 223,
  `pgrc_wal` 22, `test_pitr_drill.sh` 79, `test_soak_long.sh` 101 pass.
  Hosted Actions still disabled (HTTP 422); last green hosted remains
  3728868c12.


### W160 local Linux x86_64 release dry-run equivalent (2026-12-23)

- **W160 local Linux x86_64 release dry-run equivalent:** with hosted Actions
  still disabled (`HTTP 422`), clean current-main commit `f781be701d` was
  validated locally in Docker `--platform linux/amd64` (Rosetta/VirtualApple
  emulation) with digest-pinned Debian 12 `rust@sha256:a339861...` + exact
  Rust 1.96.0 and isolated caches under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w160-x86/` (host `~/.cargo`
  not mounted writable; W157 registry cache copied read-only into isolated
  cache). Dist six-binary `main_main/full` build took **950.52 s** under
  emulation (`BUILD_RC=0`, 876-file share); all six binaries are stripped
  ELF64 x86-64 PIE with max **`GLIBC_2.34`** (`objdump -T` and `readelf
  --version-info` agree), six-binary `--version`/`--help` pass. Packaging
  `pgrust-0.4-beta-linux-x86_64.tar.gz` (36,493,132 B, SHA-256
  `4212f691b3060c9a7206fe77a42721f8a38074b955b9fab3b8de51e98efd855c`,
  `dirty: false`, clean-tree) was byte-identical on rerun (916 members = 888
  checksums + SHA256SUMS + 27 dirs). Source SBOM via pinned
  `cargo-cyclonedx 0.5.10` (CycloneDX 1.5, 1,046 components all in
  1,161-package `Cargo.lock`, SHA-256
  `bae53c94efb64576fa5887cb88c38eb6f3d0d336952ec6b2f16685ef6afe07e7`);
  `assemble_release_assets.sh` + deterministic rerun + `--verify-only` +
  `sha256sum -c SHA256SUMS` PASS (`SHA256SUMS` SHA-256
  `e144e024db7717c37d4676d9a88cc30bfca5cf9cd81e1cc3092d10a988631528`,
  `MANIFEST.txt` SHA-256
  `76d8e99843bf10d6f10d01ba18246af61b2d60d56e4b916be89a0841d0d2f9aa`); no
  signature/attestation assets created. `smoke_release_tarball.sh` in amd64
  `postgres@sha256:5bf055c7e002... --network none --user postgres` PASS
  (`SMOKE_OK` 6.88 s: sidecar + 888 internal checksums, six-binary
  version/help, fresh `initdb`, `pg_controldata` 1800 no stderr,
  `pg_checksums` 0 bad/version 1, live SQL/columnar server `PostgreSQL 18.6
  (pgrust 0.4-beta, build f781be7) on x86_64-unknown-linux-gnu, 64-bit`, clean
  SIGINT, bounded `pg_waldump`; root→`runuser` re-exec PASS 5.61 s). No
  release script/smoke fix needed. Remaining: hosted Actions dry-run/tag
  `release.yml` remains disabled (`HTTP 422`); macOS build/smoke and Developer
  ID signing/notarization not run; provenance attestation/`gh attestation
  verify` unexecuted; `cargo-deny`/`cargo-audit`/syft rerun, container
  SBOM/Docker publish still open. Evidence:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w160-x86/` and
  `docs/release/release-artifact-validation.md` §10.

### Item 6 follow-up W158 (2026-12-23)

- **W158 WALGEN repair write-fault hardening + CI wiring:** `--repair-walgen`
  write path now uses `WALGEN.tmp` `create_new`, preserves old `WALGEN` before
  rename, removes tmp or reports cleanup failure loud, refuses pre-existing
  stale `WALGEN.tmp` before writing, treats post-rename directory-fsync
  failure as a loud replaced-stamp error with idempotent rerun, and separates
  planning refusal from write failure (`WALGEN repair failed while writing
  WALGEN`, no false "no files changed"). `walgen.rs` WAL binding selects the
  canonical chain from newest record downward and ignores off-chain duplicate
  `TABLE_DIR_GEN` records from abandoned/aborted publishes (real false-positive
  conflict fixed). Shim adds one-shot `write_tmp` partial-write injection; CLI
  tests add stale tmp/non-shutdown/multi-table plan-abort/permission/duplicate
  chain + Linux `LD_PRELOAD` repair faults (`open_tmp` EACCES, `write_tmp`
  EIO, `fsync_tmp` ENOSPC, `rename` EIO, `fsync_dir` EIO): Linux
  `pg_checksums_cli` **56 CLI + 13 unit** passed (macOS 55 CLI + 13 unit).
  Live drill adds six repair-fault/stale-tmp stages + `--json-report`
  validated by `experimental_report.py walgen-fault-repair`; offline drill
  test **23**.
  `scripts/ci/verify-all.sh --lane script-dry-runs` runs the WALGEN offline
  tests (shim self-test PASS on Linux / explicit SKIP on macOS without
  `/proc/self/fd`) and corrects PITR 79/replication 65/WALGEN 23 counts.
  `.github/workflows/experimental-live-drills.yml` stages the compiled shim in
  the build artifact and adds gated `walgen` job (`walgen_fault_repair` input:
  offline shim/drill tests, live fault/repair drill + fail-closed JSON
  validation, W152 lifecycle `--no-promote` regression, artifact upload);
  actionlint/YAML local pass. Local Linux arm64 Docker equivalent
  (`postgres:18 --network none`, reused W149 artifact, fresh `pg_checksums`
  `f2d0c252...` + shim `7f4f0065...`, evidence under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w158-walgen-ci/`): live drill
  **22 PASS stages** (three consecutive runs), W152 **16 PASS stages**,
  report validation PASS; no
  pgrust server/WALGEN producer Rust bug found. Hosted Actions disabled
  (HTTP 422): no hosted `walgen` run claimed. Remaining: true power-loss/
  torn-write/ENOSPC filesystem lab, multi-node partition/fencing/auto-
  failover, scale soak, x86_64/release, offsite/encryption, automatic repair
  (intentionally unimplemented), hosted workflow dispatch.

### W162 local supply-chain audit rerun + syft inventory (2026-12-23)

With hosted GitHub Actions still disabled (`HTTP 422`), reran the online
supply-chain gates and syft inventory locally on current tree
(`swarm/w162-supplychain-audit` based on main `04a139e287`; `Cargo.lock`
SHA-256 `eca614ee89e6023e83eb31ac839071bec1a7ecb9c5e53acf0c2de243c0bbf823`,
1,161 packages = 949 path/workspace + 212 crates.io + 0 git; repo/artifacts
read-only and caches under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w162-supplychain/`;
host `~/.cargo` not mounted writable):

- `scripts/release/supply_chain_audit.sh --full` in digest-pinned
  `rust@sha256:a339861...` installed `cargo-deny 0.22.3` and `cargo-audit
  0.23.0` into isolated cache (`cargo install --locked`): exit **0** in
  **1:50.85** wall (including tool installs). `cargo deny check advisories
  bans licenses sources` and full `cargo deny check` both exited **0**
  (`advisories ok, bans ok, licenses ok, sources ok`; 0 advisory/yanked/
  unmaintained/license/source/bans errors; only 4 non-failing duplicate
  warnings `getrandom`, `hashbrown`, `syn`, `windows-sys`; `ignore = []`
  and `deny.toml` unchanged). `cargo audit` exited **0** (1,688 RustSec
  advisories loaded, 1,161 lockfile crates scanned, 0 vulnerabilities/
  warnings). `cargo metadata --locked --no-deps` exited 0 (947 workspace
  members/packages). No dependency/lockfile change was needed.
- Pinned `syft 1.58.0` (`anchore/syft@sha256:1be4f32a...`) whole-checkout
  scan via `scripts/release/generate_sbom.sh --mode syft --version 0.4-beta`
  exited 0 in 7.921 s: CycloneDX 1.7, 17,234 components (1,710 unique
  name/version), 2 licensed, 1,161/1,161 root `Cargo.lock` packages covered,
  SHA-256 `20ccb7233d5b2f1024cc2e0b270231a3cc4e467ea5916f520f11bbcb4b4ca727`
  (whole-checkout superset: 549 unique pairs outside root lock from nested
  proof/workspace crates/GitHub Actions; 3,210 with purl incl. 55 GitHub
  Actions). Existing W157/W160 cargo-cyclonedx 0.5.10 source SBOMs still
  revalidate (1,046 components all in lock, 148 licensed, hashes unchanged).
  Syft scans of W157 aarch64 and W160 x86_64 extracted tarballs and the W160
  tarball archive yielded **0 components** (stripped binary-only artifacts
  have no OS package DB/embedded metadata syft recognizes); source SBOM +
  container image SBOM remain the required evidence. No release script fix
  needed; no tag/signing/attestation/container SBOM/Docker publish created.
  Evidence: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w162-supplychain/`,
  `docs/release/supply-chain-baseline.md` §12,
  `docs/release/sbom-validation.md` §12.

### Item 6 follow-up W167 (2026-12-23)

- **W167 real kernel netns/veth/tc netem/iptables network-partition drill:**
  added `scripts/replication/network_partition_drill.sh` (gated
  `--experimental-netns-partition`, default exit 3 no temp dirs/namespaces;
  `--check`/`--dry-run` no root or side effects; bounded timeout/commits/
  delay/block-hold; cleanup of processes/iptables/qdisc/netns/veth;
  JSON report), `scripts/replication/network_partition_image.Dockerfile`
  (digest-pinned PG18.7 `postgres@sha256:5bf055c7...` + apt `iproute2` 6.15.0
  `iptables` 1.8.11 nf_tables `nftables` 1.1.3 `procps` 4.0.4),
  `scripts/ci/experimental_report.py netns-partition` fail-closed validator,
  `scripts/replication/test_netns_partition_report.py` (10 Python report
  tests), +11 offline tests in `test_replication_drills.sh` (now 86 host/85
  container), and gated `netns_partition` input/job in
  `.github/workflows/experimental-live-drills.yml` (actionlint PASS, hosted
  dispatch pending). Feasibility probe on OrbStack kernel
  `Linux 7.2.12-orbstack-00394-gbecdd6130068` aarch64 showed privileged Docker
  supports `ip netns add`, veth across netns, netem delay/loss/reorder and
  iptables-nft/nft DROP; stock `postgres:18` lacks `ip/tc/iptables/nft`, and
  `--user postgres --cap-add SYS_ADMIN --cap-add NET_ADMIN` has `CapEff=0`,
  `/run/netns` permission denied and veth `Operation not permitted`; so the
  drill runs as root (`--privileged --network none`) for netns/qdisc/iptables
  setup and drops to `postgres` via `setpriv` for DB processes. Live reused
  W140 artifact (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w167-netns/`):
  baseline sync rows `100..119` checksum `20:090506...` latency avg 1.367 ms;
  netem 25 ms bidirectional rows `200..219` checksum `20:8686b8...` latency
  min/avg/p50/p95/p99/max 51.904/54.934/54.187/60.002/61.317/61.317 ms
  (delta +53.567 ms, qdisc packets 47/63); iptables DROP rules blocked standby
  TCP, sync row 300 waited 1029 ms on `SyncRep`, canceled via
  `pg_cancel_backend` with C SyncRep warning and local-only commit (no silent
  ack), local-only row 301 committed while standby in recovery, walsender
  timeout disconnected pid 1064; restore reconnected pid 1090 in 1054 ms,
  catch-up 11 ms, acked rows `100..119,200..219` checksum
  `40:f1e6d8...` preserved, local-only `300,301` checksum `2:c71257...`
  replicated, resumed sync rows `400,401` checksum `2:538d20...` acked, final
  checksum `45:78929e...` over 45 rows matched, cleanup complete. Report
  validator PASS, 15 tamper mutations rejected exit 1, no pgrust Rust bug/fix.
  Remaining: single-host Linux namespaces in disposable privileged
  container/VM only, not multi-host physical network/clocks/asymmetric
  routes, no production latency/SLA benchmark, no long packet-loss/corrupt/
  reorder/blackhole soak, no automatic failover/fencing/quorum/consensus, no
  power-loss/fsync, external PKI/HSM/mTLS, arbitrary promotion chains or
  x86_64/release hosted workflow dispatch; promotion remains gated/experimental
  and native PostgreSQL 18 remains the source of truth.

### Item 6 follow-up W163 (2026-12-23)

- **W163 experimental single-host quorum+fencing coordinator characterization:**
  added `scripts/replication/ha_quorum_drill.sh` (gated:
  `--experimental-ha-quorum`, default exit 3 no temp dirs; `--check`
  dry-run) and `scripts/replication/quorum_witness.pl` (3 independent
  localhost TCP witnesses with atomic file-backed state; monotonic terms,
  same-holder renewal, `STALE_EPOCH` refusal; single-host simulation, not
  Byzantine/network-partition consensus). Drill demonstrates lease epoch 1
  3/3 majority + sync acked rows `900,901`, proxy partition + witness minority
  1/3 refusing primary renewal and standby epoch 2 promotion
  (`NO_MAJORITY`, gated, standby stays in recovery/no new timeline),
  stale epoch 1 refused by all witnesses (`STALE_EPOCH`, 0/3, no new
  timeline), 2/3 majority epoch 2 grant, manual SIGSTOP fence of old primary
  before `pg_promote` with fenced write probes rejected (no dual-writable
  accepted rows), timeline 1->2 preserving acked rows/checksum and excluding
  canceled SyncRep local-only row `902`, clearing copied sync names, and
  rebuild/rejoin via official `pg_basebackup`+`pg_verifybackup` async->sync
  with new sync rows `910,911,912` + final checksum matched. Report includes
  lease epochs, quorum votes, fence action/result, promotion allowed/refused
  reasons, old/new timeline, acked/local-only rows,
  `automatic_failover=false`, `automatic_fencing=false`,
  `production_supported=false`. `scripts/ci/experimental_report.py ha-quorum`
  fail-closed validator + `scripts/replication/test_ha_quorum_report.py`
  (13 Python tests; tamper rejection); `test_replication_drills.sh` now 75
  offline tests (+10); experimental workflow adds gated `ha_quorum` input/job
  (actionlint PASS). Live Linux arm64 Docker `postgres:18 --network none` on
  reused W140 artifact (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/
  w163-ha-quorum/`): live drill PASS exit 0 (8 steps), report validator PASS,
  8 live-report tamper mutations all exit 1, host/container offline 75/75,
  Python 13/13; no pgrust Rust bug/fix. Remaining: production HA/fencing/
  consensus/quorum manager, multi-host/network-partition consensus, STONITH/
  hardware fencing/automatic failover, power-loss/fsync faults, hours/24-72h
  soak, real multi-host latency, external PKI/HSM/mTLS, x86_64/release/hosted
  workflow dispatch; pgrust promotion remains gated/experimental.


### Item 6 follow-up W161 (2026-12-23)

- **W161 real filesystem/block-device fault lab + WALGEN recovery fix:**
  new `scripts/ops/filesystem_fault_drill.sh` (+ 23-case offline
  `scripts/ops/test_filesystem_fault_drill.sh`, `scripts/ops/
  filesystem_fault_drill.Dockerfile`) runs in privileged Docker on loopback
  disks with `dm-linear`/`dm-error` ext4 mounts and real pgrust binaries.
  Feasibility probe on this host's Linux 7.2.12-orbstack aarch64 kernel:
  `dmsetup targets` exposes only `striped v1.7.0`, `linear v1.5.0`,
  `error v1.7.0`; `dm-flakey`/`dm-delay` are unavailable, so no dropped or
  torn block writes are simulated and the drill is **not** true power-loss
  evidence. Implemented and live-validated (6 PASS stages + JSON PASS):
  real ext4 ENOSPC during columnar publish (SQL rc=1 `No space left on
  device`, old WALGEN/CURRENT/table-dir unchanged, free+retry/restart/check
  rows=3:6); real ext4 ENOSPC during `pg_checksums --repair-walgen` (exit 1
  write-failure + ENOSPC, no tmp/no PGDATA change, free space restores exact
  WALGEN, reload rows=3:6); real `dm-error` block EIO during publish (rc=1
  until EOF, Read-only file system/PANIC, offline `e2fsck -fy` + remount,
  old WALGEN/CURRENT intact, committed rows=4:10 survived, failed row absent,
  retry gen 9 + checks pass); real block EIO during CHECKPOINT (checkpointer
  PANIC/EIO, e2fsck/remount, committed t=6:4013/heap=3:6 survived, failed row
  absent, retry checkpoint + checks pass gen 12); SIGKILL of the whole pgrust
  process group during an open transaction that flushed an uncommitted
  publish, then loop/dm detach-reattach and ext4 remount (committed
  t=7:6033/heap=3:6 survived, uncommitted row absent). The crash exposed and
  fixed a real WALGEN recovery gap: recovery cleanup now rewrites a `WALGEN`
  stamp naming an aborted publisher's generation above effective `CURRENT`
  back to the effective committed generation (using replayed
  `TABLE_DIR_GEN` stamps recorded by `storage_xlog` redo, or the base
  manifest fallback), so `WALGEN/CURRENT` agree after recovery (normalized
  `pgrc-walgen 1|14 763|15 763|` at gen 15 vs pre-fix stale gen 18). At W161
  time offline `--check --wal-dir` conservatively refused the aborted WAL
  publish record typed (`missing_generation`); W165 subsequently added
  stopped-primary `pg_xact`+`pg_control` commit-status awareness so provably
  aborted ahead records are ignored/counted and check passes, repair is a
  no-op exit 0, committed/in-progress/unknown/prepared remain refuse-exit-1,
  and a committed retry publish (gen 18) still makes `--check` pass. Tests: pgrc_write 317/1 ignored,
  pgrc_wal 22, pgrc_am 223/6 ignored, storage_xlog 3, pgrc_qa suite 46; new
  cleanup regression tests in `pgrc_qa/tests/clog_fence.rs`. Offline tests
  wired into `verify-all.sh --lane script-dry-runs` and the experimental
  `walgen` workflow job (offline only; privileged live job not wired; hosted
  Actions disabled). Evidence under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w161-powerloss/`. Remaining:
  true power-loss/dropped/torn block writes need a Linux host/VM with
  dm-flakey+power-cut harness, multi-node partition/fencing, scale soak,
  hosted workflow dispatch.


### Item 6 follow-up W165 (2026-12-23)

- **W165 offline pg_checksums commit-status awareness for aborted publish WAL
  records:** added `crates/bin/pg_checksums/src/xact.rs` and integrated it
  into `walgen.rs`/`repair.rs`/`main.rs`. Offline evidence is the stopped
  primary's `pg_xact` CLOG SLRU (2 bits/xid, full `BLCKSZ` page required;
  missing/truncated = unknown) plus shutdown `pg_control`
  `checkPointCopy.nextXid` full-xid reconstruction (`fxid < nextXid`, epoch
  matches current/previous window). CLOG `ABORTED` is aborted; `IN_PROGRESS`
  is crash-implicit aborted only for clean primary `DB_SHUTDOWNED` shutdown
  with no matching `pg_twophase` file (standby/PITR
  `DB_SHUTDOWNED_IN_RECOVERY`, prepared transactions, subcommitted, recycled
  epochs, and missing evidence stay fail-closed). Ahead-of-effective
  `TABLE_DIR_GEN` records from provably aborted publishers are ignored and
  counted (`Columnar WAL aborted generation records ignored`,
  `WALGEN aborted WAL generation records ignored`, verbose per-table note);
  committed/in-progress/prepared/unknown ahead still fail typed
  `missing_generation` with status reason, malformed/conflicting duplicates
  still fail, and `WALGEN`/CURRENT stamp binding is unchanged. `--repair-walgen`
  plans with the same evidence (valid no-op/missing/corrupt safe rebuild;
  unproven ahead refusal zero writes). Tests: `pg_checksums_cli` **60 CLI +
  17 unit** macOS (**61 CLI + 17 unit** Linux incl. cfg shim; was 55/56+13),
  fmt/clippy/security-ratchet pass. Live Linux arm64 Docker
  (`postgres:18 --network none`) on the W161 pgrust artifact: real
  crash-killed uncommitted publish above effective (gen 4..6 publisher 758
  vs effective 3, `pg_xact` status 0 in-progress) after recovery -> offline
  `--check --wal-dir` PASS read-only with 3 aborted ignored/3 bound/0
  missing/0 bad; `--repair-walgen` exit 0 no-op ignored 3; committed/prepared/
  unknown negatives exit 1 typed ignored 0; committed retry gen 6 PASS.
  Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w165-walgen-offline/`.
  Remaining: true power-loss/dm-flakey lab, WAL commit/abort epoch
  correlation for PITR/standby in-progress, `pg_subtrans` offline resolution,
  multi-node fencing/scale soak/x86_64/release, hosted Actions dispatch.


### Item 6 follow-up W188 (2026-12-24)

- **W188 offline pg_checksums publisher status beyond stopped-primary CLOG:**
  extended `crates/bin/pg_checksums/src/{xact,wal,walgen,repair,main}.rs`:
  `DB_SHUTDOWNED_IN_RECOVERY` trusts explicit complete `pg_xact` committed/
  aborted statuses but keeps in-progress recovery publishers fail-closed;
  `RM_XACT_ID` `COMMIT`/`ABORT`/`PREPARE`/`COMMIT_PREPARED`/`ABORT_PREPARED`
  records are decoded/validated during WAL scan (malformed records fail check
  with `Bad WAL transaction records` and refuse repair) and correlated to the
  64-bit publisher fxid only inside the `nextXid`/`oldestXid` full-xid window,
  after the publisher's `TABLE_DIR_GEN` LSN and (clean primary) at/before the
  shutdown checkpoint; terminal WAL records supplement missing/truncated CLOG
  and resolve prepared files while CLOG-vs-WAL or WAL self-conflicts fail
  closed; complete `pg_subtrans` pages resolve `SUB_COMMITTED` parent chains
  (committed/aborted/crash-aborted; missing/truncated/cycle/invalid unknown);
  all verdicts/errors/verbose ignored notes report `[evidence: CLOG|WAL|
  CLOG+WAL|prepared-file|none]`; WALGEN/CURRENT binding, committed/in-progress/
  prepared/unknown refusals and zero-write repair safety unchanged. Tests:
  `pg_checksums_cli` **68 CLI + 25 unit** macOS (**69 CLI + 25 unit** Linux
  incl. shim; was 60/61 + 17), fmt/clippy/security-ratchet pass. Live Linux
  arm64 Docker (`postgres:18 --network none`, W161 pgrust artifact + fresh
  `pg_checksums` SHA-256
  `45fbd59e491351fe2d59407f185735bf7b2797a3833f9bcd3dcede40510186f5`):
  real crash-killed uncommitted fixture (publisher 757, oldest 745/next 758,
  CLOG 0) check read-only PASS 3 ignored `[evidence: CLOG]` + repair no-op;
  recovery-state copies in-progress refusal/aborted ignored+repair no-op/
  committed refusal+zero-write repair; synthetic prepared fail-closed check+
  repair zero writes; synthetic pg_subtrans committed refusal/aborted ignored/
  missing unknown; fresh explicit-rollback fixture real WAL abort record
  proved aborted with missing and truncated `pg_xact` (`[evidence: WAL]`),
  CLOG committed vs WAL abort conflict failed closed, WAL-only repair restored
  byte-identical effective `WALGEN`; `W188_LIVE_RESULT: PASS`, evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w188-pgchecksums-xact/`.
  Remaining: recovery/standby evidence used state-patched real PGDATA copies
  (a real live standby stop is now covered by W200 below), in-progress recovery stays
  fail-closed, WAL epoch correlation relies on `nextXid`/`oldestXid` + LSN
  ordering (no full xid in WAL), prepared contents/partial pg_subtrans not
  parsed, true power-loss/dm-flakey, multi-node fencing/scale soak, x86_64/
  release and hosted Actions dispatch open.

- **W194 pg_checksums all-zero future WAL segment discovery:** fixes the W192
  NBD drill finding (`invalid WAL page magic 0x0000` on clean all-zero
  segment `...0002`). WAL discovery now classifies segments before grouping:
  trailing all-zero segments per timeline are skipped/counted
  (`Columnar WAL zero segments skipped`, repair analogue) with a diagnostic;
  a zero segment followed by an initialized same-timeline segment is a fatal
  `missing_records` gap (no checkpoint-end LSN in `pg_control`); partially
  zero/nonzero bad-magic/wrong-length segments keep typed failures; W154
  recycled stale-page resume unchanged; shared by FILE_REF/XACT/WALGEN scan
  and `--repair-walgen`. Tests `pg_checksums_cli` **72 CLI + 25 unit** pass,
  fmt/clippy `-D warnings` clean; live Docker `postgres:18 --network none`
  native PG18 checksummed cluster: normal PGDATA and `--wal-dir` PASS, plus
  synthetic trailing 16 MiB zero segment skipped rc=0 (evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w194-zero-wal/`). Remaining:
  W192 NBD rerun with fixed binary (closed by W199), x86_64/hosted/scale open.

### Item 6 follow-up W171 (2026-12-23)

- **W171 long-soak final report cadence gap gate:** wired sample-cadence
  analysis into `scripts/soak/soak_report.py` (used by
  `connection_soak.sh`, `soak_long.sh` checkpoints/`--collect`): derives
  expected `sample_interval_s` from `--metadata` or explicit
  `--expected-sample-interval` (missing/fewer-than-two/non-monotonic elapsed
  fails closed), excludes the post-workload sample, computes
  missed intervals/max gap over full non-post CSV with default
  `--max-missed-intervals 0`, emits `sample_cadence` check + top-level
  `cadence` object (`expected_interval_s`, `max_gap_s`, `missed_intervals`,
  `gap_count`, `row_count`, `elapsed_row_count`, `allowed_missed_intervals`),
  and fails `summary.pass`/exits 1 on gaps while memory/slope/error/timeout
  thresholds stay unchanged. `soak_long.sh` passes interval from
  run-meta.json/long-soak-meta.json and keeps `--status` cadence warning (now
  excluding post; summary digest shows `[FAIL] sample_cadence` after gapped
  collect/checkpoint). Tests: `test_soak_long.sh` 117 checks (gapped collect
  rc 1/pass false/exact cadence counts, missing metadata fail-closed, direct
  override, status digest; existing CI gap test still passes),
  `soak_report.py --self-test` 10 cases (regular/meta/gap/missing/short),
  `soak_ci_report.py --self-test` 6 unchanged, verify-all self-test count
  updated. Read-only W139 copy evidence
  (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w171-long-soak-cadence/`):
  `soak_report.py` and `soak_long.sh --collect --force` exit 1 with
  `[FAIL] sample_cadence actual=681 limit=0` (`max_gap_s=13349`, 3 gaps)
  while `per_connection_memory=0.982`, `rss_slope=0.431`, errors/timeouts 0
  PASS; `--status` shows warning and after collect `summary: pass=false` +
  `[FAIL] sample_cadence`. Remaining: W139 already-running automation uses
  old worktree scripts, so its final collect still needs manual gap caveat
  (gap-tainted/incomplete, not clean 24h); next clean 24h/72h rerun on
  wake-safe host uses gated report and remains open; thresholds unchanged.

### Item 6 follow-up W170 (2026-12-23)

- **W170 experimental automatic failover state machine characterization:**
  added `scripts/replication/ha_auto_failover_drill.sh` (gated
  `--experimental-ha-auto-failover`, default exit 3 no temp dirs; `--check`/
  `--dry-run`; bounded `--lease-ms` 500..60000, `--renew-ms` 50..10000 <=
  lease-ms, `--failure-timeout-ms` 100..30000, `--timeout` 1..600; `--report`;
  reuse W140 pgrust artifact + official PG18 tools in disposable
  `postgres:18 --network none`). Models `STABLE -> SUSPECT -> FENCING ->
  PROMOTING -> REJOIN` (terminal refusal `REFUSED`) with 3 localhost Perl TCP
  witnesses + renewal loop, bounded probes (primary SQL timeout, process table,
  lease renewal/expiry, sync standby state), and local process-stop fencing
  only (`fencing_kind=local_process_stop`, SIGCONT+SIGKILL old-primary tree +
  process-table/write-probe confirmation; not STONITH/remote/hardware/storage
  fencing). Negative B witness minority 1/3 + proxy partition -> renewal
  `NO_MAJORITY`, canceled SyncRep row 902 local-only, epoch 2 standby grant
  1/3 -> `REFUSED` `NO_MAJORITY` (no fence/promote, standby in recovery, no
  timeline 2), stale epoch 1 refused 3/3 `STALE_EPOCH`. Negative C majority
  epoch 2 3/3 + injected fence-command failure -> `FENCE_UNCONFIRMED` refusal
  (no promote, old primary alive, no dual-write). Positive A SIGSTOP primary +
  expired lease + replication partition -> bounded SQL probe failure
  `failed_rc=2`, 1000 ms failure window, epoch 2 majority 3/3, local fence
  2->0 processes + post-fence write probe `connection_failed_rc=2` confirmed
  before `pg_promote(true, 90)=t`, timeline 1->2, acked rows 900/901 checksum
  `2:850c...` preserved, local-only 902 absent, copied sync names cleared,
  row 904, no dual-writable accepted rows; lab failover RTO 3634 ms (single-
  host observation only, not SLA). Rejoin wipes dead old primary and rebuilds
  from promoted via official `pg_basebackup` + `pg_verifybackup`, async->sync
  (`received_tli=2`, local-only excluded, full checksum `4:0264...`), new sync
  rows 910..912 checksum `3:746c...`, final checksum `7:7d80...` matched.
  Report flags `experimental_ha_auto_failover=true`,
  `production_supported=false`, `automatic_failover=true` (positive path
  exercised), `automatic_fencing=true` only for `fencing_kind=local_process_stop`,
  `consensus_simulation=true`, `stonith_proof=false`,
  `production_fencing=false`. `scripts/ci/experimental_report.py
  ha-auto-failover` fail-closed validator + 17 Python report tests
  (`test_ha_auto_failover_report.py`); `test_replication_drills.sh` now 97
  offline tests host/96 in postgres:18 (+11), wired into `verify-all.sh
  --lane script-dry-runs`; gated `ha_auto_failover` workflow input/job added
  (actionlint PASS, hosted dispatch pending). Live `postgres:18 --network none`
  PASS exit 0 (7 steps, 14 s), validator PASS, 14 live-report tamper mutations
  rejected exit 1 on reused W140 artifact (evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w170-ha-auto-failover/`); no
  pgrust Rust bug/fix. Remaining: production HA/failure detector/consensus,
  multi-host partitions/time skew/storage lease fencing, STONITH/remote/
  hardware fencing, autonomous reconciliation/automatic rejoin, power-loss/
  fsync faults, hours/24-72h soak, x86_64/release and hosted workflow dispatch;
  pgrust promotion remains gated/experimental, native PG18 source of truth.

### Item 6 follow-up W181 (2026-12-23)

- **W181 experimental multi-container HA/quorum/container-stop fencing drill:**
  added `scripts/replication/ha_multicontainer_drill.sh` +
  `scripts/replication/ha_multicontainer_node.sh` (gated
  `--experimental-ha-multicontainer`, default exit 3 with no temp dirs/containers/
  networks/volumes; `--check`/`--dry-run` no Docker contact; bounded
  `--lease-ms`/`--renew-ms`/`--failure-timeout-ms`/`--timeout`; `--report`,
  `--keep`; no published host ports). Creates an isolated Docker bridge network
  with separate containers/PID/network namespaces: pgrust primary, sync
  standby, 3 independent Perl TCP witness containers with persistent state
  volumes, coordinator/tooling container on local `postgres:18` (servers run
  as `postgres`, pgrust artifact mounted read-only, container-local volumes).
  Live on W168 arm64 artifact: initial epoch 1 3/3, acked rows 900/901
  checksum `2:630ae183...` matched timeline 1, healthy renewals; positive A
  real `docker network disconnect` -> bounded SQL probe timeout, local-only
  row 902 on isolated old primary, synchronous row 903 blocked on `SyncRep`
  and bounded client timeout without ack/commit, witness majority epoch 2 3/3,
  automatic container-stop fence (`docker stop --timeout 5`, running true->false
  exit 0, post-fence write probe rejected) confirmed **before**
  `pg_promote=true`, timeline 1->2, acked checksum preserved, local-only 902
  absent, copied sync names cleared, post-promote row 904, client retry to
  standby container IP succeeded attempt 2 (1 failed, 1686 ms), failover RTO
  6326 ms (single-Docker-host lab observation only, not SLA); rejoin removed
  old primary container/volume, rebuilt fresh via official `pg_basebackup` +
  `pg_verifybackup` async->sync (`received_tli=2`, full checksum `4:9be9392b...`,
  new sync rows 910..912 checksum `3:f1304511...`, final checksum
  `7:5875c2f0...`); negative B stop 2/3 witness containers -> renewal and
  epoch 3 promotion 1/3 `NO_MAJORITY` refused (no fence/promote, timeline
  unchanged), stale epoch 1 0/3 `STALE_EPOCH`; negative C network disconnect +
  injected container-stop command failure (nonexistent target rc=1) with
  majority epoch 4 3/3 -> `FENCE_UNCONFIRMED` refusal, no promote, old primary
  alive, standby recovery rejects write row 907, timeline unchanged, restore
  resumes sync replication. Flags `experimental_ha_multicontainer=true`,
  `production_supported=false`, `automatic_failover=true` (exercised),
  `automatic_fencing=true`, `fencing_kind=container_stop`,
  `fencing_scope=local_docker_daemon`, `multi_host=false`,
  `consensus_simulation=true`, `stonith_proof=false`,
  `production_fencing=false`. Added `scripts/ci/experimental_report.py
  ha-multicontainer` fail-closed validator + 15 Python report tests
  (`test_ha_multicontainer_report.py`) wired into `verify-all.sh --lane
  script-dry-runs`; `test_replication_drills.sh` now 107 offline tests (+10).
  Live default cleanup removed containers/network/5 volumes (leftovers 0/0/0,
  no host ports); validator PASS; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w181-ha-multicontainer/`; no
  pgrust Rust bug/fix. Remaining: single Docker host/local daemon only (not
  multi-host/physical failure domains), simplified witness consensus
  simulation, no STONITH/out-of-band/storage lease fencing, no production
  failure detector/SLA/guaranteed RTO-RPO, no autonomous rejoin/long soak/
  power-loss faults, hosted/x86_64 pending; promotion remains
  gated/experimental, native PG18 source of truth.

### Item 6 follow-up W169 (2026-12-23)

- **W139 gap root cause confirmed (Clamshell Sleep) + W169 host-awake guard:**
  `pmset -g log` evidence saved as
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak/pmset-sleep-wake-2026-12-23.log`
  shows the macOS host entered Clamshell Sleep at `2026-12-23 10:39:34 +0800`
  (`02:39:34Z`, DarkWake due to `'Clamshell Sleep'` on AC 53%), entered Sleep
  at `10:39:39 +0800` due to `'Clamshell Sleep'` using battery (53%), cycled
  through DarkWake/Maintenance Sleep until `14:22:43 +0800` (`06:22:43Z`)
  `Wake from Deep Idle ... Using BATT (53%)`. `--verify-log` reports a
  continuous 13,389s (3h43m09s) sleep episode, 13,329s total sleep-state time,
  2 clamshell events, 12 darkwake events and 1 full wake; the 06:33:43Z status
  snapshot (`w139-soak/status-gap-check-0635z.txt`) shows `max_gap_s=13349
  missed_intervals~453`. Host `caffeinate -dimsu -t 120000` (PID 23344) was
  asserting `PreventSystemSleep`/`PreventUserIdleSystemSleep`/display/disk
  assertions but **cannot override clamshell/lid-close sleep**. W139
  (`w139-soak-24h-clean`) is therefore **gap-tainted/incomplete evidence, not
  a clean 24h PASS**; analyzer/soak thresholds remain unchanged and must not be
  relaxed to hide host gaps.
  Implemented `scripts/soak/host_wake_guard.sh` (+ `host_wake_guard.py`) and
  offline `scripts/soak/test_host_wake_guard.sh`: `--check`/`--preflight-file`
  fail by default on battery/discharging or closed lid/clamshell and missing
  caffeinate on macOS (Linux: sysfs power/lid + systemd-inhibit sleep/idle
  block), warn on historical pmset sleep only; `--watch`/`--start` records
  `host-wake-guard.{json,log,pid}` (start/end, max wall gap, power/lid/
  caffeinate, pmset counts) and fails fast on battery (unless explicit
  non-gated `--allow-battery`), closed lid, lost caffeinate, wall gap over
  `--max-gap` (default interval+5s), or pmset sleep/clamshell in window;
  `--status` reports live/stale/final state; `--verify-log` parses saved
  `pmset -g log` or `host-wake-guard.log` and fails on any sleep interval over
  `--max-sleep-s` (default 0), any Clamshell Sleep, or incomplete sleep.
  Offline tests (146 checks, cross-platform PATH shims/synthetic W139 fixture,
  clean/gap/lid/battery/TERM/status cases) pass locally and are wired into
  `scripts/ci/verify-all.sh --lane script-dry-runs`; docs updated in
  `docs/runbooks/soak-host-wake-guard.md` and
  `docs/production/soak-and-connection-testing.md`.
  **Owner requirements for the next clean 24h/72h run:** keep the lid open on
  AC power with `caffeinate -dimsu -t` covering hold+margin, or have the owner
  run `sudo pmset -a disablesleep 1` manually (restore `disablesleep 0` after
  collection), or use a dedicated Linux host/VM with never-suspend and
  systemd sleep/idle inhibit. Guard never runs sudo, never changes pmset, and
  never touches soak containers/servers. Runbook flow: preflight
  (`--check --evidence-dir` + `--preflight-file`) -> start `--watch` before
  the soak with `--duration` >= hold+ramp+margin -> existing detached
  `linux_container_soak.sh`/`soak_long.sh` -> `--status` and `--verify-log` on
  both the guard log and saved `pmset -g log --since <started_epoch>` -> only
  report a clean 24h/72h result if guard status is clean and both verifies
  exit 0; any violation means gap-tainted evidence (preserve/collect partial
  honestly, rerun in a fresh output directory). W169 local validation evidence
  (actual-host preflight, short clean watch dry-run, W139 saved-log verification
  FAIL, offline test output) is under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w169-soak-guard/`.

### Item 5 follow-up W176 (2026-12-23)

- **W176 cross-platform isolation closure + CI wiring hardening:** added
  digest-pinned image defaults and `--platform` to
  `scripts/ci/linux-full-regress.sh`, pinned `libpq5`/`libpq-dev` to
  `18.7-1.pgdg13+5` in the isolation container, fixed rustup toolchain install
  for registry-only isolated `--cargo-home` caches, preserved raw
  SQL/isolation dirs in `--save-artifacts`, added the 38-check offline
  `scripts/ci/test_linux_full_regress.sh` (wired into `script-dry-runs`), and
  pinned `.github/workflows/linux-regress.yml` image env/`--platform`.
  `nightly.yml`/`verify-all.sh`/`verification-gaps.md` no longer call the live
  isolation runner absent; hosted Actions remain disabled (`HTTP 422`) so this
  is local evidence only. Results (local Linux x86_64, bounded macOS arm64
  host-guard blocker, isolated cache paths) are in
  `docs/production/isolation-linux-results.md` and evidence under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w176-isolation/`.

### Item 6 follow-up W168 (2026-12-23)

- **W168 production container image packaging + local SBOM/digest/smoke
  validation:** added `scripts/release/build_container_image.sh`,
  `scripts/release/container/Dockerfile`,
  `scripts/release/container/entrypoint-wrapper.sh`,
  `scripts/release/smoke_container_image.sh`,
  `scripts/release/generate_container_sbom.sh`, and offline
  `scripts/release/test_build_container_image.sh` (40 hermetic checks, wired
  into `scripts/ci/verify-all.sh --lane script-dry-runs`). The packager
  validates a six-binary release tarball (sidecar/internal SHA256SUMS,
  BUILD_INFO `dirty:false`/dist/main_main/full, ELF64 arch match, share
  tree/docs) and packages it into a non-root (`USER postgres`, uid 999)
  runtime image on digest-pinned
  `postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`
  (PostgreSQL 18.7-1.pgdg13+5, Debian 13.8), with OCI/`dev.pgrust.build.*`
  labels, `pg_isready` healthcheck, PG18 PGDATA layout, and an entrypoint
  wrapper that sources unchanged `docker/entrypoint.sh` while fixing pgrust
  `psql`'s socket host to `/var/run/postgresql`. Local-only by design
  (no push path; `--push` rejected). On clean base commit `f1f6ea6c2e`
  (fresh dist builds including W165 pg_checksums; arm64 9m03s, x86_64
  15m10s emulated, all six max `GLIBC_2.34`; tarballs SHA-256
  `97b6218d...825ae` / `6b351668...75cb9`, byte-identical reruns):
  arm64/x86_64 container builds (9 s / 11 s) produced byte-identical rerun
  OCI archives (`083f74d1...ba9c1` 202,885,120 B / `151fbc71...8c53c`
  206,508,032 B; manifest/config digests recorded in evidence metadata),
  non-root direct + detached entrypoint/initdb/psql/`pg_isready`/SIGINT smoke
  PASS on both arch (x86_64 under QEMU emulation, no host mounts/network,
  clean cleanup), and container SBOMs via pinned `syft 1.58.0` (153
  components each = 148 Debian OS packages + Debian 13.8 + 4 gosu Go modules;
  stored SHA-256 `3fc83d0d...da86f` / `14ed985f...d6670`; pgrust binaries not
  identified by syft — documented gap), compared with fresh source SBOM
  (1,046 components, SHA-256 `909f50e7...27a7a`, overlap 0). Found/fixed
  pgrust-psql entrypoint socket mismatch and smoke temp-server race.
  Evidence under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/`.
  Remaining GA blockers: no registry push/published immutable digest
  recording, no hosted workflow container job/run (Actions disabled HTTP
  422), no image signing (`cosign`/notation approval) or provenance/SBOM
  attestation/upload/verification, base-image 18.7 client vs 18.6 pgrust
  policy decision (and root `Dockerfile` still tag-pinned `RUST_IMAGE`/old
  18.6 base), syft binary identification gap, native x86_64 host smoke, and
  existing macOS signing/notarization, Action SHA pinning, and PGO/tuned/
  universal artifact gaps.

### Item 6 follow-up W174 (2026-12-23)

- **W174 native PostgreSQL 18 <-> pgrust logical migration validation:**
  live drill in disposable Docker `postgres:18 --network none` as non-root
  `postgres` (Linux arm64, Debian 13, official PG18.7 tools) using the W168
  pgrust 0.4-beta arm64 artifact (commit `f1f6ea6c2e`, tarball SHA-256
  `97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`).
  No pgrust Rust code or `Cargo.lock` changed.
- **Native PG18 source -> pgrust 0.4 target:** native UTF8/checksum cluster
  fixture (`appdb`/`analytics`/`postgres` + `latin1db` LATIN1; schema `app`,
  enum/domain, JSONB/arrays/bytea/hstore, FKs/checks/unique/indexes,
  sequences/identity, views, pgcrypto 1.4/hstore 1.8/uuid-ossp 1.1, 43-byte
  large object, table/column comments, roles `app_owner`/`app_ro` with role
  setting, DB comment/work_mem). `preflight_upgrade.sh` online exit 0
  `PASS 36 / WARN 7 / FAIL 0` (native flavor PASS, missing `PGRUST_FORMAT`
  WARN, server 18.7 vs 18.6 WARN, LATIN1/roles WARN, columnar none,
  extensions match) and offline exit 0 `PASS 30 / WARN 3 / FAIL 0` with
  stopped datadir path/size/mode/mtime/SHA-256 manifest byte-identical before
  and after two runs (`ee15d235...0a228`). `logical_upgrade.sh --dry-run`
  exit 0 (no files), real per-DB run exit 0 `databases=3 tables=9
  checksums=9 extensions_upgraded=0`; independent pgrust target queries
  matched counts/values, UTF8, JSONB/array/hstore/enum/domain, exact LO
  bytes, comments, views, sequences, 9 indexes/33 constraints, extension
  versions; roles/DB comment/DB `work_mem` not migrated (documented limits).
  New early source-encoding guard in `logical_upgrade.sh` refuses non-UTF8
  source DBs before dump/target creation (LATIN1 live dry-run and
  `--all-databases` real negative exit 1 with DB list and remediation; no
  dirs created; pre-guard checksum mismatch evidence captured). Localized
  script fix only; offline guard test added in `test_native_pg_migrate.sh`.
- **pgrust 0.4 source -> native PG18 target:** added
  `scripts/ops/native_pg_migrate.sh` (official PG18 `pg_dump`/`pg_restore`/
  `psql`/`initdb`/`postgres`, optional `--globals` via `pg_dumpall
  --globals-only`, private socket/new port, empty/new datadir, SHA-256 dumps,
  manual cutover only) and offline `scripts/ops/test_native_pg_migrate.sh`
  (26 cases, wired into `scripts/ci/verify-all.sh --lane script-dry-runs`).
  Live dry-run and real pgrust `plaindb`/`analytics`/`postgres` -> native
  PG18.7 with `--globals` exit 0: 9 tables/9 checksums/4 views/4 sequences/
  14 indexes/16 constraints/1 LO; independent native target queries matched
  data/UTF8/JSONB/arrays/hstore/enum/domain/LO text/comments/sequences/
  extensions/roles incl `statement_timeout=30s`; DB comment/settings not
  migrated (documented). Columnar: default fail-closed on
  `appdb:public.events` (exit 1, lists table + remediation, no dump/target
  and pre-existing empty target untouched); explicit `--convert-columnar-to-
  heap` (plain-SQL archive transformed to remove pgrcolumnar AM / restore
  heap) exit 0 with 3 tables/3 checksums/1 view/3 indexes/3 constraints,
  target `events` AM `heap`, no `pgrcolumnar` pg_am row, 3 rows/sum 9 values
  and view/FK/index/roles verified; columnar reloptions/partitioned tables
  refused (offline tests). pgrust target binaries refused; unsupported target
  extensions refused; non-empty datadir refusal left sentinel unchanged; no
  secrets in argv/logs.
- **Validation/evidence:** `test_native_pg_migrate.sh` 26 passed/0 failed on
  bash 3.2.57; `test_preflight_upgrade.sh` unchanged PASS; bash -n/
  shellcheck changed scripts PASS; `verify-all.sh --lane script-dry-runs`
  and `--lane doc-paths` PASS; `git diff --check` PASS. Evidence under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w174-native-pg/` (`README.md`,
  `env.log`, `artifact-sha256.txt`, `logs/`). Docs updated in
  `docs/production/upgrade-live-results.md` W174, `docs/runbooks/upgrade.md`,
  `docs/architecture/format-and-upgrade-policy.md`,
  `docs/production/{GOALS,README,verification-gaps}.md`.
- **Remaining gaps:** production cutover/rollback, TLS/SCRAM/config handoff,
  large-scale timing/space, x86_64/release artifact and hosted CI wiring;
  database-level owners/ACLs/comments/settings, tablespaces, slots/
  subscriptions and cross-DB snapshot consistency remain manual; columnar
  reloptions/partitioned conversion or manual-export rehearsal; non-UTF8
  conversion path (refusal by design); v0.3 -> v0.4 pgrust upgrade and
  cross-version marker/catalog drills remain open.

### Item 6 follow-up W177 (2026-12-23)

- **W177 migration metadata/globals and tablespace/replication closure:**
  live-validated in disposable Docker `postgres:18 --network none` as non-root
  `postgres` using reused W168 pgrust 0.4 arm64 artifact (`f1f6ea6c2e`,
  SHA-256 `97b6218d...825ae`). Both `scripts/ops/logical_upgrade.sh` and
  `scripts/ops/native_pg_migrate.sh` gained `--metadata` (requires
  `--globals`) and logical gained `--globals`; with both flags scripts restore
  roles/role settings (`statement_timeout`), database owner/ACL/comment/
  settings (`pg_db_role_setting`), schema/table/view/sequence/function owners,
  effective privileges (`acldefault`/`aclexplode`), table/schema/column
  comments and publications, and verify equality. Globals SQL is mode `0600`,
  never printed/logged, and log/metadata secret scans found no hash or
  plaintext leak. Both scripts now fail closed before dump/target writes on
  source non-default tablespaces (`oid >= 16384`), replication slots and
  subscriptions (publications preserved/verified); default behavior without
  flags keeps `--no-owner --no-privileges --no-tablespaces` and warns what was
  not migrated.
- Native PG18.7 -> pgrust 0.4 `logical_upgrade.sh --globals --metadata` exit
  0 (3 DBs/7 tables/7 checksums, metadata+roles verified; independent pgrust
  target inspection confirmed DB owner/ACL/comments/settings, schema/table/
  view/sequence/function owners+ACLs+comments, publication, roles/role
  settings, LO 43 B, UTF-8/hstore/JSONB/arrays, extensions). pgrust 0.4 ->
  native PG18.7 `native_pg_migrate.sh --globals --metadata` exit 0
  (1 DB/4 tables/4 checksums/1 view/2 sequences/6 indexes/9 constraints/1 LO,
  metadata+roles verified; independent native target matched). Columnar
  default refusal with metadata flags exit 1 lists `appdb:public.events` (no
  dirs); `--convert-columnar-to-heap --globals --metadata` exit 0 restores
  heap tables with owner/grants/comment and DB metadata (`work_mem=6MB`),
  no `pgrcolumnar` AM, data/view/FK/index verified. Live negatives: tablespace
  refusal on both source flavors/scripts, slot refusal both flavors/scripts,
  subscription refusal, non-UTF8 refusal, non-empty sentinel unchanged,
  overlapping target refused, post-restore `--verify-sql false` failure leaves
  source snapshot unchanged and target preserved. Script-only fixes during
  live run: PostgreSQL 18 `pg_db_role_setting` settings source, SQL
  `relkind::text`/`acldefault(::"char")` casts, and PUBLIC ACL revoke.
- Offline `scripts/ops/test_native_pg_migrate.sh` extended to **38 passed, 0
  failed** (metadata requires globals, tablespace/slot/subscription guards
  both scripts, metadata dry-run, logical missing `pg_dumpall` refusal,
  metadata disabled warning); bash -n/shellcheck clean; existing
  `script-dry-runs` wiring unchanged; docs updated (`upgrade-live-results.md`
  W177, `upgrade.md`, `format-and-upgrade-policy.md`,
  `production/{GOALS,README,verification-gaps}.md`). Evidence:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w177-migration-metadata/`.
- Remaining: user tablespaces/slots/subscriptions are refused rather than
  migrated; cross-DB snapshots; role password-login/rotation verification;
  production cutover/TLS; large-scale/timing/x86_64/release/hosted CI;
  columnar reloption/partitioned conversion and v0.3 metadata rerun.
  (Superseded in part by W191 below.)

### Item 6 follow-up W191 (2026-12-24)

- **W191 migration tablespace mapping and replication plans:** both
  `scripts/ops/logical_upgrade.sh` and `scripts/ops/native_pg_migrate.sh`
  gained repeatable `--tablespace-map OLD=NEW` + `--tablespace-dir
  NEW=ABS_DIR` (every source non-default tablespace mapped exactly once;
  duplicate/unknown/conflicting maps, missing dirs, relative/symlink/
  non-empty/unsafe-mode/overlapping dirs, and non-bootstrap owners without
  `--globals` refused before dump/target writes; defaults still refuse
  unmapped tablespaces) and `--slot-mode/--subscription-mode
  refuse|manifest` + `--replication-plan FILE` (default refuse; manifest
  writes a new mode-0600 non-secret plan, conninfo `REDACTED`, never
  auto-copied, `pg_dump --no-subscriptions`, target slots/subscriptions
  verified 0). Mapped runs use `pg_dumpall --roles-only`, create target
  tablespaces on the fresh target, rewrite DDL to target names, and verify
  database-default + relation/index/partition placement and owners.
- Live arm64 Docker `postgres:18 --network none` (PG18.7 tools, reused W168
  pgrust 0.4-beta arm64 artifact `f1f6ea6c2e`, tarball SHA-256
  `97b6218d...825ae`): native PG18.7 -> pgrust 0.4 with 2 mapped tablespaces +
  slot/subscription manifest exit 0 (4 tables/4 checksums, placement/owner/
  role-default-tablespace preserved, slots=0/subs=0, plan 0600 redacted);
  pgrust 0.4 -> native PG18.7 with 1 mapped tablespace + physical-slot
  manifest exit 0 (3/3). Active-slot manifest, pgcrypto 1.3->1.4 extension
  upgrade, and SCRAM password login/rotation drills passed; negatives
  (unmapped/duplicate/missing-dir/non-empty/unsafe-mode, default slot/
  subscription refusal, dry-run no-writes) all fail closed. Secret scan of
  evidence/dumps/logs found no test password/conninfo outside fixtures.
  Offline `scripts/ops/test_native_pg_migrate.sh` **68 passed, 0 failed**
  (was 38); bash -n/shellcheck clean; no Rust changes. Evidence:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w191-migration-tablespaces/`
  (`docs/production/upgrade-live-results.md` W191).
- Remaining: slots/subscriptions are manual-recreate plans only (LSN reset,
  resync, conninfo not stored); cross-DB snapshot consistency; simple-
  identifier tablespace names only; target tablespace dirs must be preserved/
  backed up with the target; large-scale/x86_64/release/macOS-Windows live,
  crash-during-create, production cutover/TLS remain open.

### Item 6 follow-up W197 (2026-12-24)

- **W197 migration fidelity tail:** both migration scripts gained
  `--test-role-login USER:PASSFILE` (requires `--globals`; preserved
  `rolpassword` hash equality source-vs-target plus live SCRAM login and
  wrong-password rejection under a temporary target `pg_hba.conf` rule that
  is restored/reloaded after; passwords env-only from passfiles, never
  argv/logged; bootstrap superuser/duplicates/bad passfiles refused),
  `--update-extensions` with always-on preflight `default_version` mismatch
  WARN (post-restore `ALTER EXTENSION UPDATE` fail-closed for any extension
  below target default; normally `pg_restore` creates at default so
  `extensions_updated=0` while `extensions_upgraded` counts the change),
  and `--pre-dump-check`/`--require-quiesced` (per-database
  `pg_current_xact_id`/snapshot-xmin/open-transaction recording, mismatch
  WARN, fail-closed on open writer transactions at check time; explicitly
  not atomic cross-database snapshots). Live arm64 Docker both directions
  (native PG18.7 <-> pgrust 0.4, W168 artifact): 2 SCRAM logins verified
  each way, pgcrypto 1.3->1.4 + hstore 1.4->1.8 with data intact (genuine
  standalone ALTER drill md5 unchanged), quiesced-negative and
  wrong-password-negative fail closed with no target/`pg_hba` residue.
  Offline `test_native_pg_migrate.sh` **86 passed** (was 68). Evidence:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w197-migration-extupdate/`
  (`docs/production/upgrade-live-results.md` W197). Remaining: script-level
  ALTER branch not triggered by normal `pg_restore` path; cross-DB
  atomicity still manual (freeze writes/final dump); large-scale/x86_64/
  hosted CI and production cutover/TLS remain open.

### Item 6 follow-up W175 (2026-12-23)

- **W175 fresh SQL regression + machine-checked semantic divergence closure:**
  ran the unmodified nine-batch 112-test SQL regression selection in Linux
  Docker (`postgres:18`, aarch64) on current main binary code (`c1b403aa53`,
  reusing the W168 arm64 `main_main/full` dist artifact built from
  `f1f6ea6c2e`; no crate/Cargo lock changes between commits; tarball SHA-256
  `97b6218d...825ae`; binary SHA-256 recorded in docs). Both fresh runs:
  **112 unique, 99 PASS / 13 FAIL / 0 unexpected / 0 conflicts / 0 markers**;
  policy gate PASS.
- Added deterministic stdlib classifier `scripts/regress/analyze_sql_divergences.py`
  and 23 offline synthetic-fixture tests
  `scripts/regress/test_analyze_sql_divergences.py` wired into
  `scripts/ci/verify-all.sh --lane script-dry-runs` (`script-lint`,
  `doc-paths`, `security-ratchet` also validated). It parses expected/actual
  psql output blocks, verifies tie/unordered results by row multiset + ORDER BY
  key sequence, separates EXPLAIN plan shape, verifies ordinary results for
  `aggregates`/`sysviews` while reporting the explicit `balk` (NULL vs 495000)
  and `Caller tuples` (1 row vs 0) deltas, and fails closed on any value
  mismatch, added error marker, missing known test, or unclassified hunk. It
  never edits expected outputs/SQL.
- Fresh-run classification (archived report under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w175-sql-semantic/reports/`):
  112 statuses = 99 result-equivalent, 4 tie-order, 7 plan-shape, 2
  plan-dependent-architectural, 0 mismatch; all 118 diff hunks classified
  (`explain-shape=105`, `tie-order=6`, `unordered-order=3`,
  `explain-shape+unordered-order=2`,
  `explain-shape+plan-dependent-balk=1`, `sysviews-caller-tuples=1`), 0
  unclassified hunks, 0 real result mismatches. The optional
  `scripts/ci/linux-full-regress.sh --semantic-report` writes semantic
  Markdown/JSON after the unchanged policy gate and preserves raw results/diffs.
- Docs updated in `docs/production/sql-regression-linux-full-results.md`,
  `docs/production/regression-divergence-policy.md`,
  `docs/production/verification-gaps.md`, and `README.md`; raw evidence and
  report hashes retained outside the repo. **Remaining owner decisions:** ratify
  or reject result-neutral plan-shape acceptance (`select_distinct`,
  `select_distinct_on`, `subselect`, `union`, `join`, `portals`,
  `btree_index`), rule on `aggregates` parallel/Gather charter, ratify
  `sysviews` carve, countersign tie-order register rows; rebuild the reference
  `fast-profile` artifact (W175 reused W168 `dist`) and keep hosted/x86_64
  checks open.


### Item 6 follow-up W173 (2026-12-23)

- **W173 real v0.3.1 → v0.4 cross-version upgrade + swap/rollback drill:**
  built the real v0.3.1 server from git `1bc8065fa9` in isolated Docker
  (`postgres --version` -> `pgrust 0.3.1 (PostgreSQL 18.6 compatible)`,
  binary SHA-256 `ca214f2a...fad1334`; v0.3.1 shipped only `postgres`, no
  initdb/psql/pg_dump) and ran it in disposable `postgres:18 --network none`
  as non-root `postgres` with official PG18.7 tools. A fresh v0.3.1 cluster
  used official PG18 initdb (no `PGRUST_FORMAT`), realistic ordinary
  tables/PK/FK/checks/indexes/sequences/views/jsonb/UTF-8/role plus a real
  v0.3 `pgrcolumnar` `events` table (`base/16385/16455`, 8192 B, first 8 bytes
  `3165726f74736263` = little-endian `V1_MAGIC`; old `CB_VERSION=8`;
  UPDATE/DELETE unsupported in v0.3.1; no `pgrc_flush`). Preflight
  `--scan-v03-columnar` positively detected 1 V1_MAGIC among 1515 files (WARN)
  online/offline with zero data-dir mutation; v0.3.1 legacy current `initdb`
  missing was fixed from FAIL to WARN (target still requires pgrust initdb) and
  offline tests extended/wired into `script-dry-runs`. Direct v0.4 startup on
  an ordinary-only v0.3.1 copy tolerated legacy absent `PGRUST_FORMAT`
  (remained absent) and read identical data; on a columnar-bearing copy it
  started, read ordinary data, and refused v0.3 columnar SELECT/INSERT/UPDATE/
  DELETE with typed SQLSTATE `0A000` (hint to dump with v0.3 binary; no
  panic/wrong data; old file hash unchanged); v0.4 `pg_checksums --check`
  refused the V1_MAGIC file read-only. `logical_upgrade.sh --all-databases`
  (official PG18.7 pg_dump/pg_restore) dumped and restored all 3 DBs including
  `CREATE ACCESS METHOD pgrcolumnar` and v0.3 `events` into a fresh v0.4 target
  (`LOGICAL_UPGRADE_OK databases=3 tables=5 checksums=5 columnar=1`; target
  `PGRUST_FORMAT` valid, new `pgrc_*` layout, no V1_MAGIC; source/target
  ordinary/columnar/catalog/analytics snapshots identical, including
  sequences/views/UTF-8/jsonb and columnar rows/sum). Preflight online warned
  `online.roles` 1 non-builtin role; `pg_dumpall --globals-only` captured
  `CREATE ROLE app_ro`; target role absent as documented. Failed partial
  restore (fault-injected pg_restore after pre-data) exited 1 leaving no temp
  run dir, preserving partial target schema/0 rows and source unchanged;
  v0.3.1 restarted on clean snapshot with role/ordinary/columnar data intact
  (magic unchanged). Same-format swap between v0.4 builds `f1f6ea6` (W168) and
  `43a5936` (W157) preserved the 162-byte `PGRUST_FORMAT` hash and data across
  A→B→A including B-written ordinary/columnar rows. No Rust engine bug or
  logical-upgrade logic bug found; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w173-upgrade/` (README/evidence/
  live driver/logs), docs updated in `docs/production/upgrade-live-results.md`,
  `docs/runbooks/upgrade.md`, `docs/architecture/format-and-upgrade-policy.md`.
  Remaining: native PG18 interop/upgrade; globals/roles/tablespaces/ACLs not
  restored by per-DB logical script; large/multi-segment/reloption columnar
  coverage; production cutover/TLS/service handoff; hosted CI.

### Item 6 follow-up W179 (2026-12-23)

- **W179 encrypted logical backup + verified offsite copy/restore closure:**
  extended `scripts/ops/backup_logical.sh` with backward-compatible optional
  `--encrypt none|auto|openssl-aes-256-cbc` streaming `pg_dump -Fc` through
  OpenSSL AES-256-CBC (salted PBKDF2-HMAC-SHA256, 200000 iterations) to
  `<base>.dump.enc` with `.sha256`/`.meta` over ciphertext, `--passphrase-file`/
  `BACKUP_ENCRYPT_PASSPHRASE_FILE` (OpenSSL `-pass file:<path>`, no secret in
  argv/logs/meta, mode-0600 file warning, no plaintext dump or temp left),
  `--offsite-dir` verified staging copy (fsync + SHA-256 verify + atomic rename
  + no-overwrite of differing files + `offsite-manifest.tsv` `status=verified`),
  and local/offsite retention (`--keep`/`--offsite-keep`) covering both
  `.dump` and `.dump.enc` plus sidecars; offsite failure skips pruning.
  Extended `scripts/ops/restore_drill.sh` with
  `--passphrase-file`/`BACKUP_ENCRYPT_PASSPHRASE_FILE` and auto-detection of
  encrypted dumps (`.enc`/meta), verifying ciphertext SHA-256 before decrypting
  into a private 0700 temp dir removed even with `--keep`; wrong key,
  truncated/tampered ciphertext/checksum, missing key/checksum, and meta
  conflicts fail closed. New 39-case offline
  `scripts/ops/test_backup_encryption.sh` (bash 3.2/shellcheck clean, wired
  into `scripts/ci/verify-all.sh --lane script-dry-runs`) covers args, dry-run,
  plain regression, streaming encryption/no-plaintext, secret/argv redaction,
  offsite copy/idempotence/no-clobber/retention, mixed sidecar pruning,
  pg_dump failure cleanup, encrypted restore dry-run + negatives.
- **Live validation:** one `postgres:18 --network none` non-root `postgres`
  arm64 run with official PG18.7 `pg_dump`/`pg_restore` and OpenSSL 3.5.10 on
  a UTF8 native PG18 source fixture (3/200/50 rows + 2 large objects) passed:
  encrypted+offsite backup (`--compress gzip:6`, ciphertext 15,184 B, local and
  offsite `sha256sum -c` + identical sidecars + manifest verified, mode
  0600/0700, no plaintext/partial leftover), 3-run `--keep 2 --offsite-keep 2`
  retention preserving newest 2 with sidecars local+offsite, encrypted restore
  drill from the offsite copy (4 table row counts/checksums + 2 SQL/LO
  assertions, `encrypted_backup=yes`, temp cleaned; tiny fixture
  `restore_seconds=0`, ~4 s wall including cluster init — observation only),
  plain backup+restore regression, and 8/8 negatives (wrong key, missing key,
  checksum-file tamper, ciphertext tamper without/with recomputed `.sha256`,
  truncation, offsite target file, offsite copy failure after dump) all exit 1
  with no secret leak/no temp leftover.
- **Evidence/docs:** `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w179-backup/`
  (`README.md`, `live-run.log`, `live_validation.sh`, `live/` logs/meta/manifest);
  docs updated in `docs/runbooks/backup-restore-pitr.md` §2/§3/§4/§5,
  `docs/production/{GOALS,README,verification-gaps}.md`. Scripts/docs only; no
  pgrust Rust code changed.
- **Remaining gaps:** scheduled/recorded restore/PITR RTO-RPO cadence and
  history (manual observation only); external/versioned/immutable offsite
  transport (S3/object lock/air-gap sync); HSM/KMS/envelope encryption, key
  rotation/re-encryption, AEAD; WAL archive/basebackup encryption/offsite
  retention; globals encryption/offsite; production-scale performance.


### Item 6 follow-up W203 (2026-12-28)

- **W203 immutable/WORM-style offsite mode and KMS-envelope encryption:**
  `scripts/ops/backup_logical.sh` adds `--offsite-immutable` /
  `BACKUP_OFFSITE_IMMUTABLE=1` (requires `--offsite-dir`, incompatible with
  `--offsite-prune`/`--offsite-keep`; chmods published backup/.sha256/.meta
  0444, fsyncs directory, validates append-only `immutable-manifest.tsv` format
  `pgrust-immutable-offsite-manifest-v1` with fields verified_at_utc,
  backup_file, sha256, bytes, encryption, key_id, mode; conflicting hash
  refused, identical republish idempotent, optional `--offsite-chattr`
  attempts `chattr +i` and warns honestly if unavailable/unsupported),
  `--offsite-verify-immutable` standalone fail-closed verification (entries,
  missing/writable/wrong-hash files, sidecars/meta consistency, unaccounted
  backups/sidecars), readonly-aware pruning, and `--encrypt kms-envelope`
  (random 32-byte `/dev/urandom` DEK, operator `--kms-wrap-command` /
  `BACKUP_KMS_WRAP_COMMAND` receives DEK on stdin, outputs wrapped key, env
  `KMS_KEY_ID` from `--kms-key-id`/`BACKUP_KMS_KEY_ID` default `default`;
  OpenSSL AES-256-CBC PBKDF2 via private `-pass fd:3`; `.meta` stores
  `kms_wrap_scheme=operator-command-v1`, `kms_key_id`, base64 `wrapped_dek`;
  `auto` prefers kms-envelope when configured; bad command/empty/oversize
  output fails closed with 0600 temp cleanup and no DEK in argv/env/logs/meta;
  passphrase AES-CBC path unchanged).
  `scripts/ops/restore_drill.sh` adds `--kms-unwrap-command` /
  `BACKUP_KMS_UNWRAP_COMMAND` and `--kms-key-id` (metadata key id must match,
  wrapped DEK stdin -> exact 32-byte DEK stdout, private temp dir cleanup, wrong
  key/command/id/tamper fail closed); `scripts/ops/rekey_backup_envelope.sh`
  atomically rewraps `.meta` `kms_key_id`/`wrapped_dek` via old unwrap/new wrap
  commands (ciphertext/.sha256 unchanged, 0600 temp + fsync + rename, refuses
  read-only `.meta` unless `--force-readonly` and refuses immutable-manifest
  targets). `scripts/ops/backup_cadence.sh` accepts 0444 immutable offsite
  artifacts and kms-envelope metadata plus KMS unwrap options. 68 offline
  cases in new `scripts/ops/test_backup_immutable_kms.sh`; existing 39-case
  `test_backup_encryption.sh` and 49-case `test_backup_cadence.sh` still pass.
- **Live validation:** one native PG18 `postgres:18 --network none` non-root
  `postgres` arm64 run (official PG18.7, OpenSSL 3.5.10, stub KMS wrap/unwrap
  using local key files generated only in the disposable container) on fixture
  items 3 / orders 200 / events 50 / lo_docs 2 passed: KMS-envelope backup
  (`appdb_20261228T045122Z.dump.enc`, 15,184 B, SHA-256 `d6a0df35...adbe73`) +
  immutable offsite (offsite files mode 0444, `immutable-manifest.tsv`
  encryption=kms-envelope key_id=key1 mode=0444) + verify-immutable entries=1
  + cadence verify-only PASS; restore drill from immutable offsite with a newly
  provided unwrap command verified 4 tables, 2 checksums, 2 SQL/LO checks,
  `RESTORE_DRILL_OK`, temp cleaned (~3 s wall); rekey key1->key2 left
  ciphertext/.sha256 unchanged, old key failed, key2 restore PASS; 12
  fail-closed negatives (removed/misdirected/wrong unwrap, old key after rekey,
  immutable+prune rc2, tampered ciphertext with/without recomputed sha, bad
  wrapped_dek, immutable verify tamper/writable/extra, rekey immutable refusal)
  all failed as expected; `--offsite-chattr` warned honestly when chattr was
  unavailable (files remained 0444) and verify-immutable passed; DEK
  raw/hex/base64 absent from metadata/logs/argv/manifest; KMS stderr marker
  suppressed. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w203-backup-immutable-kms/`.
- **Remaining gaps:** local 0444/append-only manifest/optional chattr is not
  cloud object-lock/WORM or remote offsite transport; KMS is an
  operator-supplied command hook (no built-in external KMS/HSM/HSM client,
  key policy, multi-party/dual control, or AEAD — AES-CBC+PBKDF2 + sha256/meta
  integrity); rekey rewrites only local `.meta` (ciphertext re-encryption,
  offsite/immutable manifest rewrite, and KMS-side rotation workflows not
  automatic); scheduled cadence timers/deploy units unchanged; WAL
  archive/basebackup/globals encryption/offsite remain open. Scripts/deploy/
  docs only; no pgrust Rust change.

### Item 6 follow-up W210 (2026-12-28)

- **W210 encrypted WAL archive + immutable offsite delivery + working PITR
  restore_command:** new `scripts/ops/wal_archive_crypt.sh` (`push`/`fetch`/
  `verify`/`--verify-archive`, strict rc2 usage, rc1 fail-closed, `--help`,
  `--check`/`--dry-run`). `push` accepts completed WAL segments
  `[0-9A-F]{24}`, timeline history `[0-9A-F]{8}.history`, and PostgreSQL 18
  backup-history/label files `[0-9A-F]{24}.[0-9A-F]{8}.backup` (discovered
  live: PG18 `archive_command` also archives `.backup`, so rejecting it stalls
  archiving), refuses `.partial`/non-WAL/traversal names; streams plaintext
  directly through OpenSSL AES-256-CBC + salted PBKDF2-HMAC-SHA256 (200000)
  into a 0600 temp (no plaintext temp), fsync + SHA-256 verify + atomic
  no-overwrite link `<filename>.enc` + dir fsync; fsynced manifest
  `wal-archive-manifest.tsv` format `pgrust-wal-archive-manifest-v1` (10 fields
  received_at_utc..status) with plaintext/ciphertext SHA-256/bytes; idempotent
  identical re-push (exit 0, no duplicate/re-encrypt), fail-closed differing/
  orphan/symlink/missing-empty-symlink passphrase; `fetch` verifies manifest/
  ciphertext SHA-256/bytes, decrypts to 0600 temp in target dir, checks
  plaintext hash/bytes, fsync + atomic publish exact target (idempotent
  identical target; differing/symlink refused; wrong passphrase/corrupt/missing
  fail closed; verified `--offsite-dir` fallback when local absent, present-
  corrupt local never masked). `verify` read-only fail-closed manifest/
  duplicates/objects/hash/size/encryption metadata/symlinks/unexpected files
  and optional immutable offsite manifest cross-check 0444/non-writable.
  `--offsite-dir --offsite-immutable` publishes verified encrypted object
  0444 + dir fsync + append-only `immutable-manifest.tsv` format
  `pgrust-wal-archive-immutable-manifest-v1` (conflicts refused, `--offsite-prune`
  rc2 refused, optional `--offsite-chattr` honest warning fallback); passphrase
  only (KMS options rc2 refused, no key rotation/AEAD). 124 offline cases in
  `scripts/ops/test_wal_archive_crypt.sh`; bash -n/shellcheck clean.
- **Live validation:** one native PG18.7 `postgres:18 --network none` non-root
  `postgres` arm64 Docker run (OpenSSL 3.5.10) configured native source
  `archive_mode=on` with `wal_archive_crypt.sh push ... --offsite-dir
  --offsite-immutable` and `pg_basebackup`; workload markers
  before_backup/before_backup2/before_target/after_target/post_target/
  post_switch + `pg_switch_wal`/`CHECKPOINT` produced 5 encrypted archive and
  offsite objects (4 WAL segments + `.backup` history; offsite mode 0444,
  append-only immutable manifest, ciphertext lacks raw WAL magic/plaintext
  marker), verify PASS entries=5 (local/offsite/immutable), direct fetch
  plaintext/ciphertext SHA-256 matched manifest. Fresh PG18 target clusters
  with `restore_command` -> `wal_archive_crypt.sh fetch` recovered to T1
  (`before_backup,before_backup2,before_target`, items=20) and T2
  (`after_target,before_backup,before_backup2,before_target`), excluding
  post_target/post_switch; promoted timeline 2, `pg_is_in_recovery()=f`,
  CHECKPOINT on timeline 2. Fail-closed negatives all failed as expected:
  wrong-passphrase fetch + real restore startup failure, corrupt archive
  verify/fetch + restore failure, missing archive verify/fetch + restore
  failure, writable immutable offsite verify refusal; passphrase absent from
  logs. Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w210-wal-archive-crypt/`.
- **Remaining gaps:** passphrase AES-256-CBC/PBKDF2 only (no KMS/HSM hook,
  no AEAD/MAC, no automatic WAL-archive key rotation/re-encryption);
  immutable offsite is local mode-0444 + append-only manifests + optional
  `chattr +i`, not cloud object-lock/WORM or remote transport; WAL archive
  retention/pruning, offsite shipping, archiver monitoring, and scheduled
  timer firing remain operator-managed/open; basebackup/globals encryption/
  offsite remain open; verify requires quiescent archive (in-flight push temp
  rejected as unexpected). Scripts/docs only; no pgrust Rust change.

### Item 6 follow-up W214 (2026-12-28)

- **W214 encrypted basebackup + immutable offsite + encrypted WAL PITR:** new
  `scripts/ops/basebackup_crypt.sh` (`backup`/`restore`/`verify`/
  `--verify-backup`, strict rc2 usage, rc1 fail-closed, `--help`,
  `--check`/`--dry-run`). `backup` runs official PG18 `pg_basebackup -w -X none
  -c fast|spread -l LABEL -D <temp>` (libpq env/pgpass or
  `--host/--port/--user`/`--password-file`; bounded options only), rejects
  symlinks/tablespace layouts, runs `pg_verifybackup --no-parse-wal`, creates a
  deterministic tar (GNU tar), streams it through OpenSSL AES-256-CBC +
  salted PBKDF2-HMAC-SHA256 (200000) into a 0600 temp, fsyncs, SHA-256/byte
  verifies, atomically publishes `<backup-dir>/<label>/basebackup.tar.enc`
  without overwrite, deletes plaintext workdir immediately on success and on
  every failure, and fsyncs `basebackup-manifest.tsv`
  (`pgrust-basebackup-manifest-v1`: recorded_at_utc, backup_label, stored_name,
  plaintext_tar_sha256/bytes, backup_label_sha256, ciphertext_sha256/bytes,
  encryption, key_id, status). Passphrase file mandatory non-symlink non-empty
  owner-only (0600; group/world refused), never in argv/logs/manifests;
  existing valid label idempotent, orphan/corrupt/conflict fails closed.
  Optional verified `--offsite-dir` (staged/fsynced/SHA-256 verified/atomic
  no-overwrite) with `--offsite-immutable` 0444 object + append-only
  `immutable-manifest.tsv` (`pgrust-basebackup-immutable-manifest-v1`),
  conflict/write-bit refusal, `--offsite-prune`/`--prune` rc2 refused, optional
  `--offsite-chattr` honest fallback; `--kms-*` rc2 refused. `restore` verifies
  manifest/ciphertext, stream-decrypts without plaintext tar, validates tar
  member names (no absolute/`..`) and types (only regular files/dirs; symlink/
  hardlink/special refused), verifies plaintext-tar SHA-256/bytes and
  `backup_label` SHA-256, extracts to private staging, runs `pg_verifybackup`,
  and atomically publishes `--target` only on success (existing empty target
  supported; non-empty/non-dir/symlink refused; failure leaves target absent/
  unmodified); verified `--offsite-dir` fallback when local object absent,
  present-corrupt local never masked. `verify` read-only fail-closed manifest/
  object/hash/size/extra/symlink/offsite/immutable validation with `--list`.
- **Offline tests:** 243 cases in `scripts/ops/test_basebackup_crypt.sh` PASS
  (`logs/offline-test.log`), bash -n/shellcheck 0.12.0 clean; stub PG18
  binaries + real OpenSSL/tar, malicious tar traversal/absolute/symlink
  fixtures, passphrase/label/target/symlink/conflict/idempotence/offsite/
  immutable/verify/restore negatives, plaintext cleanup and secret sweep.
- **Live validation:** single `postgres:18 --network none --user postgres`
  arm64 container (PG 18.7, OpenSSL 3.5.10, PG18.7 Debian) ran native source
  with `archive_mode=on` and W210 encrypted/immutable WAL archive_command;
  `backup_crypt.sh backup --offsite-immutable --offsite-chattr` produced
  24,657,952 B ciphertext (plaintext tar 24,657,920 B), local mode 600,
  offsite mode 444, manifests, honest chattr-unavailable warning, no plaintext
  basebackup/tar/workdir, ciphertext not readable as tar/PG_VERSION/
  backup_label/markers, verify PASS; 5 encrypted WAL objects (segments 1-4 +
  `.backup`) archived offsite 0444; restore + explicit pg_verifybackup PASS and
  PITR to T1 (`before_backup,before_target`, items=20) promoted timeline 2;
  immutable-offsite fallback restore + pg_verifybackup PASS and PITR to T2
  (`after_target,before_backup,before_target`, later markers absent) promoted
  timeline 2 with checkpoint; all negatives rc1 with failed-restore targets
  absent: wrong passphrase (`bad decrypt`), corrupt/missing local object,
  tampered manifest, writable immutable offsite, tampered immutable manifest;
  secret sweep passed; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w214-encrypted-basebackup/`.
- **Remaining gaps:** passphrase AES-256-CBC/PBKDF2 only (no AEAD/MAC
  manifest-plaintext authentication, no KMS/HSM hook or automatic key
  rotation; `verify` cannot detect plaintext-hash manifest tamper without
  restore/decrypt); local 0444/append-only/chattr is not cloud WORM/remote
  transport; retention/scheduling/shipping/archiver monitoring operator-
  managed; tablespace symlink layouts rejected; globals not included;
  `pitr_drill.sh`/`pitr_cadence.sh`/`backup_cadence.sh`/`verify-all.sh` not
  modified to wire encrypted basebackup (task constraint). Scripts/docs only;
  no pgrust Rust change.

### Item 6 follow-up W219 (2026-12-28)

- **W219 pgrust 0.4 source encrypted WAL archive + encrypted basebackup + PITR:**
  extended `scripts/ops/wal_archive_crypt.sh` `%f` allowlist to accept pgrust
  by-reference archived columnar parts `<24hex>.<8hex>.pgrc` (with
  `pgrust.pgrc_archive_parts=on`, pgrust passes these to
  `archive_command`/`restore_command`; push/fetch/verify/manifest handling is
  opaque encrypted object handling like `.backup` history files). Added
  pgrust-flavored nested `pgrcolumnar` basebackup fixture to
  `scripts/ops/test_basebackup_crypt.sh`; offline suites now 134 WAL cases and
  254 basebackup cases, bash -n/shellcheck 0.12.0 clean.
- **Live validation:** single disposable `postgres:18 --network none --user
  postgres` arm64 container on W199 pgrust 0.4-beta art (PG18.6-compatible
  build `f1f6ea6`, W199 `pg_checksums`; official PG18.7
  `pg_basebackup`/`pg_verifybackup`, OpenSSL 3.5.10). pgrust source with
  `wal_level=logical`, `archive_mode=on`, `archive_command` =
  `wal_archive_crypt.sh push --offsite-immutable`, and by-reference
  `pgrc_parts_in_wal=reference`/`pgrc_archive_parts=on`/`pgrc_ref_min_bytes=1`;
  markers + items(20) + `pgrcolumnar` events batches/pgrc_flush +
  CHECKPOINT/pg_switch_wal produced 27 encrypted local/offsite WAL entries
  (4 segments + 1 `.backup` history + 22 `.pgrc` parts; offsite 0444 +
  immutable manifest; verify PASS). `basebackup_crypt.sh backup
  --offsite-immutable --offsite-chattr` produced 24,852,512 B ciphertext
  (plaintext tar 24,852,480 B), local 600/offsite 444, honest chattr
  warning, no plaintext temp/tar/workdir, verify PASS; local and
  immutable-offsite-fallback `restore` passed explicit `pg_verifybackup
  --no-parse-wal`. pgrust target PITR with encrypted `restore_command` fetch
  recovered T1 (`before_backup,before_target`, items=20, events=4000, MD5
  `763376d...`, pgrust AM=1, promoted timeline 2, post-promote CHECKPOINT
  timeline 2) and T2 (`after_target,before_backup,before_target`, items=20,
  events=5000, MD5 `56e2fc9...`, timeline 2/CHECKPOINT timeline 2);
  `pgrust pg_checksums --check` rc=0 on both stopped restored targets.
- **Negatives:** 18 fail-closed PASS (wrong basebackup passphrase, corrupt/
  missing/tampered basebackup object/manifest, writable/tampered immutable
  offsite basebackup, wrong WAL passphrase fetch, corrupt/missing/tampered WAL
  archive verify/fetch, writable immutable offsite WAL verify, and real pgrust
  recovery startup with wrong WAL passphrase producing no promotion and
  exiting); every failed restore left target absent; secret sweep PASS.
  Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w219-pgrust-encrypted-pitr/`
  (`run_live.sh`, `env.txt`, `scripts/`, `scripts-sha256.txt`, `logs/`,
  manifests, `object-hashes.txt`, `offline/`, `restore*-result.txt`).
- **Remaining gaps:** small-scale arm64 single-container experimental evidence;
  `production_supported=false` and pgrust self-PITR cadence/drill gate unchanged
  (native PG18 remains production path); passphrase-only AES-256-CBC/PBKDF2
  (no AEAD/MAC/KMS/HSM/automatic key rotation); local 0444/append-only offsite
  is not cloud WORM/remote transport; no x86_64/hosted CI, scale/RTO/RPO SLA,
  scheduled cadence/timer firing, promoted-PITR-target `--wal-dir` checksum
  binding, or wiring into `pitr_drill.sh`/`pitr_cadence.sh`/
  `backup_cadence.sh`; no pgrust Rust change.

### Item 6 follow-up W178 (2026-12-23)

- **W178 live observability metrics/alert validation:** new reusable
  `deploy/monitoring/live_observability_drill.sh` + `live_observability_check.sh`
  (bash 3.2, `--help`/`--check`/`--dry-run`/`--artifact-dir`/`--evidence-dir`/
  `--observe-seconds`/`--allow-pull`/`--keep`, digest-pinned local images,
  `--network none`, shared private loopback netns, no host ports). Live run on
  W168 pgrust 0.4-beta arm64 artifact (commit `f1f6ea6c2e`, tarball SHA-256
  `97b6218d...825ae`) with `rust@sha256:a339861...`,
  `prom/prometheus@sha256:a6f2ddb4...` (3.17.0) and
  `prometheuscommunity/postgres-exporter@sha256:3b8e05a8...` (0.21.1):
  default `pgrust.instance_aux=off` + healthcheck healthy + port 9432 refused;
  opt-in mTLS `GET /metrics` 200 Prometheus text 0.0.4 with 26
  `pgrust_instance_aux_*` gauges/samples and `/v1/status` schema
  `pgrust.instance_aux.status/v1`; no/foreign client cert, wrong CA, plaintext
  HTTP all failed before HTTP 200; `POST /metrics` with admin cert 405 JSON;
  live workload (table/inserts, transaction rollback, division-by-zero/missing
  relation errors, CHECKPOINT, 12 selects, optional `pgrcolumnar` table/insert/
  select/CHECKPOINT PASS); `healthcheck.sh --json` exit 0 healthy and exit 2
  unhealthy after stop; watcher `--once` telemetry incl. admission queue/
  slow-query/TLS/disk gauges and `pgrust_healthcheck_exit_code 2` after stop;
  exporter `pg_up 1`/load_error 0/10 `pgrust_*` samples/8 names; real
  Prometheus API shows both targets up, all 26 native + 10 SQL contract metric
  names with expected values, 39 alert rules in 7 groups, 0 alerts, 10 s
  stability (6+6 scrapes, liveness_seq advanced), `honor_labels: true` keeps
  `identity_info{instance}`; promtool check config/rules/test-rules (39 firing
  + healthy baseline cases) PASS, `check metrics --lint=none --extended` 26
  metrics exit 0 (default lint only two known `_ms` naming warnings); after
  stop `up{job="pgrust"}=0`, `up{job="pgrust-aux"}=0`,
  `PgrustInstanceDown` pending (`for: 2m` firing in promtool unit test).
- **Fix/tests:** real `healthcheck.sh` process-fallback bug fixed (scan
  `pgrep` candidates for accessible non-zombie process whose comm matches
  `--process-name`; previously root-owned `su ... -D PGDATA` wrapper yielded
  EPERM/false critical under `postgres`); regression test added
  (`deploy/monitoring/tests`: 12 tests OK). New
  `scripts/ops/test_observability_live_drill.sh` (8 passed/0 failed) wired
  into `verify-all.sh --lane script-dry-runs`; `doc-paths` and
  `security-ratchet` pass. No pgrust Rust changes; no Rust bug found.
- **Evidence/docs:** `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/
  w178-observability/` (`README.md`, `env.txt`, `summary.txt`,
  `config/prometheus.yml`, `evidence/`, `logs/`); docs
  `docs/production/observability-live-results.md` W178,
  `docs/runbooks/observability.md`, `deploy/monitoring/README.md`, and
  `docs/production/{GOALS,README,verification-gaps}.md`.
- **Remaining gaps:** single disposable Linux primary (no real standby
  replication positive metrics/archiver failure values), watcher textfile not
  scraped through actual `node_exporter`, SQL/log/drill alert rules verified by
  promtool synthetic series rather than Alertmanager notification or 2m live
  firing wait, no dashboards, optional `queries.sql` ext sections not run,
  pre-existing `_ms` metric naming lints, local Docker only (no hosted/x86_64).

## W180 clean-host systemd/supervisor containment live drill (2026-12-23)

Local Linux **aarch64** Docker drill (`ubuntu:24.04` + apt-installed systemd
255.4-1ubuntu8.19, dbus, procps/psmisc, iproute2, util-linux, openssl,
python3; `--network none`, no host ports) on W168 pgrust 0.4-beta arm64
artifact (`f1f6ea6c2e`, tarball SHA-256
`97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`,
`main_main/full`, PostgreSQL 18.6 compatible). Official PostgreSQL 18.7 `psql`
(from `postgres:18` client+libs) used for SQL/TLS; pgrust bundled psql lacks
TLS client options.

- **Clean-host baseline:** root-owned read-only `/opt/pgrust` release tree +
  repo docs (unit `Documentation=` path), `/etc/pgrust/pgrust.env` 0640
  root:postgres, postgres account, PGDATA `/var/lib/pgrust` 0700
  postgres:postgres, `/run/pgrust` 0755, `/var/log/pgrust` 0750, hardening
  `deploy/security/postgresql.hardening.conf` + `pg_hba.conf.template` +
  self-signed cert/key (key 0600). Verified release/docs not writable by
  postgres, root execution refusal for `postgres` and `initdb` (exit 1, no
  leftovers), stack limit 67092480 bytes soft/hard, `RUST_MIN_STACK=33554432`,
  uid 997, GUC baseline (`io_method=sync`, `max_stack_depth=60000kB`,
  `ssl=on`, `password_encryption=scram-sha-256`, `listen_addresses=localhost`,
  `data_checksums=on`), TLSv1.3+SCRAM positive, plaintext TCP and wrong
  password rejected by HBA, `healthcheck.sh --json` healthy exit 0,
  loopback-only listeners/unix socket, supervisor clean stop (exit 0, no crash
  artifact).
- **Supervisor live drill:** new reusable
  `scripts/ops/supervisor_live_drill.sh` (`--help`/`--check`/`--dry-run`,
  `--bin-dir`, `--psql`, `--work-dir`, `--evidence-dir`, `--port`, `--keep`,
  non-root only, private temp cluster with TCP disabled) passed **37 passed,
  0 failed** on the artifact: normal start/current.log/run log/PID file,
  SQL baseline + `/proc` limits/env/non-root uid, healthcheck JSON healthy,
  SIGHUP reload forwarding alive, SIGTERM **and** SIGINT graceful exit 0 with
  no crash artifact/restart and committed row intact across restart; real
  process-tree SIGKILL crash loop with `--restart-base-delay 1
  --restart-max-delay 2 --max-restarts 3` produced 4 crash JSON + 4 ordered
  `crashes.jsonl` records (`exit_code=137`, `signal_number=9`,
  `signal_name=SIGKILL`, uptime/log/core fields, required command GUCs),
  delays 1s/2s/2s and counts 1/2/3, committed rows 2/3/4/5 recovered after each
  restart, fourth crash `will_restart=false` `restart_delay_seconds=0`
  `restart_reason="max_restarts_exceeded"` supervisor exit 1, fresh supervisor
  recovered all 5 committed rows; stale dead-PID recovery with warning, live
  duplicate supervisor refused exit 2 without changing PID file/log/child/DB,
  invalid PID refused exit 2; stop-timeout stub (ignores TERM/INT + forks
  child) SIGKILLed child+descendant with exit 0/no crash artifact; no orphan
  `sleep 47` timer helper; secret sentinel absent from all logs/artifacts.
- **Real fixes (no Rust changes):** `deploy/supervisor/pgrust-supervisor.sh`
  now atomically acquires PID file and refuses live duplicate/invalid PID
  files before touching logs/current.log/crash (previously a duplicate
  clobbered live PID file/current.log and wrote a crash artifact before bind
  failure), and stop-timeout SIGKILL now walks/kills the child descendant
  tree (previously top-level only could orphan forked generations) while
  stopping the timer kills its sleep helper (previously orphaned `sleep 90`).
  New 20-case offline `scripts/ops/test_supervisor_live_drill.sh` (bash 3.2 +
  shellcheck clean) wired into `verify-all.sh --lane script-dry-runs`.
- **Real systemd PID 1:** privileged `--network none` container booted
  systemd 255 (`is-system-running=running`, 0 failed units);
  `systemd-analyze verify` exit 0 no diagnostics; `systemd-analyze security
  --offline=yes` **4.1 OK**; `systemctl enable --now pgrust` active/running
  with journald; properties/kernel checks verified uid 997, stack
  67092480/67092480, NOFILE 131072, core soft 0/hard unlimited, NoNewPrivs=1,
  caps zero, Seccomp=2, UMask=0077, oom_score_adj=-500, TasksMax=65536,
  ProtectSystem=strict + only 3 writable paths (sandbox probes pass/fail as
  expected), Restart=on-failure/RestartSec=5s/StartLimitBurst=10/KillMode=mixed/
  KillSignal=SIGINT; TLSv1.3+SCRAM and negatives; `systemctl reload` SIGHUP
  MainPID unchanged; `kill -9` restart NRestarts=1 after 5s with row recovered;
  9 more SIGKILLs hit StartLimit (`failed`, NRestarts=10, `Start request
  repeated too quickly`), `reset-failed`+start recovered with row intact;
  `systemctl stop` inactive/dead/ExecMainStatus=0/MainPID=0, socket gone, no
  processes.
- **Evidence/docs:** `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/
  w180-supervisor/` (`README.md`, `env.txt`, `logs/`, `live-work/`,
  `clean-host-logs/`, validation scripts); `docs/runbooks/operations.md` §3–§8
  and §13; `docs/production/{GOALS,README,verification-gaps}.md`,
  `docs/production/{supervisor-live-results,systemd-live-results}.md`.
- **Remaining gaps:** single local arm64 container (not real host/VM/hardware
  boot or non-privileged systemd/AppArmor/SELinux), x86_64/hosted CI,
  OOM-killer/cgroup memory pressure (property verified, not an OOM kill),
  hardware power loss/torn writes/fsync matrix, core dump/systemd-coredump
  (W63 file-core only), multi-node HA/quorum/fencing, native C extension
  isolation (no C extension ABI), long soak, scheduled drills, and release
  tarball docs packaging (clean-host installed docs from repo). Supervisor PID
  guard covers a shared PID file; pgrust's own postmaster.pid protects data-dir
  bind conflicts.


### Item 6 follow-up W182 (2026-12-23)

- **W182 scheduled backup cadence verification + recorded restore RTO/RPO:**
  new reusable `scripts/ops/backup_cadence.sh` (`--help`/`--check`/`--dry-run`/
  `--verify-only`/`--no-restore`, `--backup-dir`/`--offsite-dir`,
  `--passphrase-file`/env, `--require-encryption`, `--max-age-seconds`/
  `--max-rpo-seconds` default 86400, `--min-keep`/`--max-keep`,
  `--report-json`/`--report-markdown`/`--output`, `--history-file`,
  `--work-dir`/`--keep-work`, restore `--pg-bin`/`--mode`/`--docker-image`/
  `--table`/`--expect-rows`/`--expect-checksum`/`--verify-sql`,
  `--max-rto-seconds`, `--now-epoch`) verifies newest local/offsite backup
  set discovery (including `_N` collision suffix), checksum sidecar format,
  mode/ownership, metadata consistency, offsite byte/SHA-256/sidecar equality
  and `offsite-manifest.tsv` `status=verified`, RPO age, retention counts,
  plaintext/encryption policy, and runs `scripts/ops/restore_drill.sh` from the
  offsite copy when configured to measure wall-clock RTO. Emits deterministic
  `pgrust-backup-cadence-report-v1` JSON, Markdown summary, and append-only
  `pgrust-backup-cadence-history-v1` JSONL (fsynced, no overwrite); never logs/
  reports/argv passphrases; fails closed with exit 1 on stale/missing/mismatch/
  wrong-key/assertion/temp-leftover/secret-leak conditions. New hardened
  `deploy/backup/` examples (`pgrust-backup.service` + `.timer` daily
  02:15 `OnCalendar=*-*-* 02:15:00`, `pgrust-restore-verify.service` + `.timer`
  weekly `Sun *-*-* 04:30:00`, both `Persistent=true`, `User=postgres`,
  `ProtectSystem=strict`/`ReadWritePaths`/`PrivateTmp`/`NoNewPrivileges`,
  non-secret env file/key pointer only), cron examples and report/RPO/RTO/
  retention/systemd/cadence docs in `docs/runbooks/backup-restore-pitr.md`
  §2/§4.5–§4.6/§6/§9. Offline `scripts/ops/test_backup_cadence.sh` **49 passed,
  0 failed** wired into `scripts/ci/verify-all.sh --lane script-dry-runs`.
- **Live validation:** disposable `postgres:18 --network none` non-root
  `postgres` arm64 run with official PG18.7 + OpenSSL 3.5.10 on a native PG18
  fixture (`public.items` 42 rows + `public.events` 5 rows/checksums): three
  encrypted gzip:6 backups with `--keep 2 --offsite-keep 2` (2->2 complete sets
  each, oldest pruned, newest/sidecars/manifest intact), `--verify-only` PASS
  schema `pgrust-backup-cadence-report-v1` (RPO age 0 s, retention 2/2, history
  line), full recorded restore from offsite copy PASS (explicit 2 tables/2
  checksums/1 SQL assertion; `restore_seconds=rto_seconds=4.518`, internal
  restore_drill 0 s tiny fixture; RPO `0 s`; history total 2 JSONL lines; temp
  cleaned; no secret/plaintext leak), 9/9 negatives fail closed with exit 1
  (stale max-age, tamper local, tamper offsite, missing checksum, missing
  meta, missing offsite, manifest unverified, wrong passphrase restore,
  restore row-count assertion failure). `systemd-analyze verify` PASS with no
  warnings in disposable Debian bookworm (systemd 252.39) container; units not
  installed/enabled/timer-fired. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w182-backup-cadence/`.
- **Remaining gaps:** external/versioned/immutable offsite transport
  (S3/object lock/air-gap sync/monitoring), PITR/WAL-archive cadence and
  RTO/RPO history (`pitr_drill.sh` remains manual), HSM/KMS/envelope + key
  rotation/AEAD, WAL archive/basebackup/globals encryption/offsite,
  production-scale restore timing, history shipping/alerting integration,
  hosted CI/systemd timer execution, x86_64; scripts/deploy/docs only, no
  pgrust Rust change needed.

### Item 6 follow-up W183 (2026-12-23)

- **Bundled psql TLS/sslmode compatibility:** added client TLS to
  `crates/bin/psql` behind the existing `Transport` trait without changing
  psql's wire protocol/query/COPY/pipeline/reconnect paths. New
  `crates/bin/psql/src/secure.rs` (safe rust-openssl `SslStream` with minimal
  openssl-sys cert callback, adapted from pgclient) implements SSLRequest/
  `N`/`S` and `sslnegotiation=direct` ALPN, all six `sslmode` values with
  libpq fallback/order semantics, CA file/`sslrootcert=system`, CRL/CRL dir,
  client cert/key with 0600 permission checks and `sslpassword` via
  conninfo/service file, SNI, TLS version bounds, and verify-full hostname/IP
  SAN checks with `hostaddr`. New `conninfo.rs` ports libpq keyword=value/URI,
  service-file and `PG*` defaults/validation; `auth.rs` adds
  SCRAM-SHA-256-PLUS (`tls-server-end-point`) and `channel_binding`/`sslcertmode`
  enforcement; `\c` preserves TLS options and accepts conninfo/URI;
  `\conninfo` reports SSL state. Unsupported security options
  (`require_auth`, `requirepeer`, SCRAM pass-through keys, multi-host lists,
  non-default load-balance/target-session-options) and invalid ports fail
  closed; wasm remains no-TLS and rejects SSL-requiring modes.
- **Validation:** 4 new TLS integration tests (`crates/bin/psql/tests/tls.rs`)
  cover the sslmode matrix/negatives, CA/hostname/cert/key permissions, full
  SCRAM-PLUS/channel binding, COPY and URI/env paths; psql passes 123 unit +
  109 integration tests, clippy reports only pre-existing warnings, security
  ratchet passes with psql unsafe decreased; pgclient unchanged (113/114 tests
  pass; the one failure is the pre-existing environment DNS resolution of
  `no-such-host.invalid`). Linux arm64 fast-profile bundled psql
  (SHA-256 `2d157d841ce3693d1fb27bf99052d23fc7caef07447e4441c758cc166dfa7a3f`)
  live-validated in disposable `postgres:18 --network none` containers against
  both the W168 pgrust 0.4-beta arm64 TLS server (`f1f6ea6c2e`) and official
  PostgreSQL 18.7: **45/45 checks pass on each**, covering verify-full/verify-ca/
  require/allow/prefer/disable, direct negotiation, TLSv1.3 bounds,
  CA/CRL/CRL-dir, cert auth/encrypted key service file/key permissions,
  SCRAM PLUS/channel binding, wrong CA/hostname/password fails, plaintext
  rejection/fail-closed modes, and a combined COPY+error+pipeline+describe+
  `\c` reconnect script. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w183-psql-tls/`.
- **Remaining gaps:** `.pgpass`/`passfile` lookup; interactive `-W` password
  and encrypted-key prompting (env/service-file only); GSSAPI/SSPI/OAuth and
  `require_auth`/`requirepeer` enforcement (explicit requests fail closed);
  multi-host lists/`connect_timeout`/keepalive/`target_session_attrs`
  behavior; CRL revocation live-negative and `sslkeylogfile` output not
  live-tested; `\conninfo` lacks libpq's extra TLS detail rows; no x86_64/
  release artifact build or hosted CI run for this branch (arm64 fast-profile
  psql only; server artifact reused from W168).

### Item 6 follow-up W186 (2026-12-24)

- **W186 SyncRep wait timeout/interrupt handling fix:** `WaitLatch` and
  `WaitLatchOrSocket` now drain pending timeout interrupts (then thread
  signals) at entry before parking, matching C's at-delivery SIGALRM handler;
  previously a timeout post landing before the caller's `ResetLatch` was
  swallowed and `SyncRepWaitForLSN` could park forever (reproduced on old W168
  artifact: 8000-savepoint `COMMIT PREPARED` with `statement_timeout=1ms`,
  sync standby down; 1/8 runs client timeout rc=124/2003ms, `waiters=1`,
  `prepared_left=1`, no warning). `SyncRepWaitForLSN` also best-effort
  `SyncRepCancelWait`-unlinks on `WaitLatch`/handler error so no queued PGPROC
  leaks. Native PG18.7 vs pgrust matrix in disposable
  `postgres:18 --network none`: normal commit ignores `statement_timeout`
  (disabled before commit, C semantics; blocks until release); cancel =>
  WARNING user request + local `INSERT 0 1` ~5-26ms; terminate => WARNING
  admin shutdown + connection lost, row local, backend gone ~5-10ms; client
  disconnect => stays waiting then commits on release; `COMMIT PREPARED`
  timeout=500ms => WARNING + local `COMMIT PREPARED` ~508-512ms; big
  `COMMIT PREPARED` timeout=1ms fixed 8/8 warns+commits ~5-10ms vs old 1/8
  hang; timeout=0 blocks until cancel. Fixed matrix rows 1..7 checksum
  `7:c7c1a24dd67927e4f4d201563fad0fb4` primary=standby, no waiters/prepared
  left, no silent sync ack. Fresh arm64 dist artifact built
  (`postgres` SHA-256 `c574af7f...d99e7`, tar `b12554f3...e97662`); Rust test
  `wait_latch_drains_timeout_delivered_before_reset_latch`; latch/syncrep
  tests 27+10 passed, `cargo check -p main_main --locked --offline`,
  security-ratchet/doc-paths/script-lint/script-dry-runs pass; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w186-syncrep-timeout/`;
  remaining: no production HA/fencing/quorum, single-host arm64 only, no
  x86_64/release/hosted CI, multi-host network partition/soak.

### Item 6 follow-up W185 (2026-12-24)

- **W185 PITR/WAL-archive cadence verification + recorded PITR RTO/RPO:**
  new `scripts/ops/pitr_cadence.sh` (`--help`/`--check`/`--dry-run`/
  `--verify-only`, `--backup-dir`, repeatable `--wal-archive-dir`/`--archive-dir`,
  `--max-age-seconds`/`--max-rpo-seconds` default 86400, optional
  `--max-rto-seconds`, `--max-wal-scan`/`--wal-segment-size`, `--target-time`/
  `--target-lsn`/`--recovery-target*`/`--target-timeline`/`--expect-timeline`,
  `--table`/`--expect-rows`/`--expect-checksum`/`--verify-sql`, `--pg-bin`,
  `--port`/`--timeout`/`--archive-wait`, `--work-dir`/`--keep-work`,
  `--report-json`/`--report-markdown`/`--output`/`--history-file`/`--history`,
  `--now-epoch`, `--mode native`) discovers the newest plain/tar basebackup
  set, verifies `backup_manifest` (official `pg_verifybackup -n`, or built-in
  JSON/Manifest-Checksum/CRC32C/SHA/missing/extra/symlink helper with
  `python3`), parses `backup_label` and `WAL-Ranges`, checks basebackup and
  archive age/RPO, validates WAL archives (exact 24-hex segments,
  `.history`/`<24hex>[.<8hex>].backup` allowed, `archive_status/` ignored,
  reject symlinks/`.partial`/temp/zero/unrecognized/conflicting duplicates,
  `pg_waldump` decode all or bounded sample, per-timeline continuity/gaps,
  manifest start/end segments, timeline history chain, archive stats and
  aggregate SHA-256), and in full mode invokes `pitr_drill.sh --offline`
  (new artifact-only native PG18 mode requiring `--basebackup`, skipping source
  connection, keeping source `max_*` from backup and using `pg_verifybackup
  -n` for `-X none` backups; rejects source-mutating/querying options) into a
  private disposable target to verify assertions, measure wall-clock RTO,
  check temp cleanup, and emit `pgrust-pitr-cadence-report-v1` JSON/Markdown +
  append-only fsynced `pgrust-pitr-cadence-history-v1` JSONL (0600, existing
  lines preserved, PASS/FAIL records, no secrets). New hardened
  `deploy/backup/pgrust-pitr-verify.service` + `.timer` (daily 03:40
  `OnCalendar=*-*-* 03:40:00`, `Persistent=true`, `User=postgres`,
  `ProtectSystem=strict`, `ReadWritePaths`, `PrivateTmp`, `NoNewPrivileges`,
  env file/pointers only) and non-secret `PITR_CADENCE_*` variables/args in
  `deploy/backup/pgrust-backup.env.example`; runbook §5.5 and related sections
  in `docs/runbooks/backup-restore-pitr.md`. Offline
  `scripts/ops/test_pitr_cadence.sh` **100 passed, 0 failed** wired into
  `scripts/ci/verify-all.sh --lane script-dry-runs`; existing
  `test_pitr_drill.sh` 79 cases still pass.
- **Live validation:** disposable `postgres:18 --network none` non-root
  `postgres` arm64 run with official PG18.7: fresh archive_mode=on source,
  `pg_basebackup -X none` (plain, 24.2 MB/978 files, manifest SHA-256
  `a65e1c5f...fbf3`, start segment `000000010000000000000002`/`0/2000028`),
  marker rows `before_backup`/`before_target`/`after_target`/post-switch rows
  with early and target timestamps between commits, 6-segment 96 MB contiguous
  archive plus `.backup` label, source stopped before cadence; verify-only PASS
  (RPO/archive age 1 s, `pg_waldump` 6/6, history line), full recorded drill
  PASS to target time (rows=2, before rows present, after/post-switch rows
  absent; RTO 2 s/recovery 2 s; temp clean), early-target drill PASS (rows=1;
  RTO 2 s/recovery 2 s), 15/15 negatives fail closed (stale RPO, tampered/
  missing basebackup file, missing manifest, WAL gap/zero/truncated/corrupt/
  partial/unrecognized, missing timeline history, missing archive dir,
  unreachable future target `recovery ended before configured recovery target
  was reached`, wrong early assertion, usage error rc=2), history preserved
  pre-existing line + PASS/FAIL records mode 0600, source artifacts unchanged.
  `systemd-analyze verify` PASS no warnings in disposable Debian bookworm
  (systemd 252.39) container for all six units (not installed/enabled/
  timer-fired). Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w185-pitr-cadence/`.
- **Remaining gaps:** external/versioned/immutable offsite transport and
  archive/basebackup encryption/HSM/KMS/key rotation; WAL archive retention
  automation/monitoring and off-host copy verification; production-scale/
  large-archive RTO/RPO SLA (live numbers are tiny-fixture observations);
  pgrust self-PITR cadence remains gated/experimental (`--mode pgrust`
  rejected); history shipping/alerting integration; hosted CI/systemd timer
  firing and x86_64; scripts/deploy/docs only, no pgrust Rust change.


### Item 6 follow-up W184 (2026-12-23)

- **W184 cgroup-v2 OOM containment + core capture live drill:** reusable
  `scripts/ops/oom_coredump_drill.sh` (disposable root/systemd only;
  `--check`/`--dry-run`, bounded `--memory-max`/optional `--memory-high`,
  `--alloc-mb`, `--evidence-dir`, stage skips) and 55-case offline
  `scripts/ops/test_oom_coredump_drill.sh` wired into
  `scripts/ci/verify-all.sh --lane script-dry-runs`. Live privileged Ubuntu
  24.04 arm64 systemd 255 container with `--cgroupns=private --network none`
  on W168 0.4-beta arm64 artifact (`f1f6ea6c2e`, tarball SHA-256
  `97b6218d...825ae`): **48 passed, 0 failed**. Delegated cgroup v2 memory
  controller writable; `MemoryMax=384M`/`MemorySwapMax=0`/`memory.high=max`
  (fresh-cluster peak ~250 MB; `MemoryHigh=300M<384M` throttled 1,490+ events
  and warned); default `pgrust.memory_cancel_threshold=90` cancelled a 512 MB
  query in 0.67 s without OOM; forced child-generation OOM
  (`memory_cancel_threshold=0` drill override) showed unit `oom 0->1`,
  `oom_kill 0->1`, peak 402,644,992/402,653,184 bytes and parent reinit in
  0.92 s with committed rows intact/uncommitted absent; fixed
  `deploy/systemd/pgrust.service` `OOMPolicy=continue` (default stop had
  caused 90 s `TimeoutStopSec` + 5 s restart ~95 s outage); forced
  `memory.oom.group=1` whole-unit OOM showed root `oom_kill 6->9`,
  `oom_group_kill 1->2`, systemd restart ready in 5.8 s (`NRestarts 0->1`,
  still `memory.max=402653184`, `oom.group=0`, WAL recovery, rows 1,2,3 intact,
  uncommitted id 998 absent). File core path: SIGSEGV -> `code=dumped,
  status=11/SEGV`/`core-dump`, `core.8413` ELF mode 0600 postgres:postgres
  99,483,385,856 logical bytes/12,120 KiB allocated (sparse), unreadable by
  nobody, removed after metadata; secret sentinel absent; offline
  `pg_checksums --check` rc 0 (958 files/2806 blocks/0 bad); healthcheck
  healthy; cleanup restored baseline unit (`memory.max=max`, core soft 0).
  Kernel `systemd-coredump` pipe capture was refused in container namespaces
  (`coredump: core_pattern handlers not supported in namespaces` /
  `format_corename failed, aborting core`; `coredumpctl list` empty) — exact
  blocker recorded, VM-global sysctls restored to `core`/1/0 and proved via
  fresh container. Supervisor note: `pgrust-supervisor.sh` cannot set cgroup
  memory limits; run under systemd drop-in or container cgroup. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w184-oom-coredump/`
  (`README.md`, `env.txt`, `live/`, `logs/`); details operations.md §14.
- **Remaining gaps:** single local arm64 container (not real host/VM/hardware
  boot or non-privileged systemd/AppArmor/SELinux); kernel pipe/
  `systemd-coredump` capture (file core verified); x86_64/hosted CI;
  multi-node HA/quorum/fencing; native C extension isolation;
  power-loss/torn-write/fsync matrix; long soak/scheduled drills. No Rust
  source changes needed.

### Item 6 follow-up W187 (2026-12-24)

- **Bundled psql client completeness:** new `crates/bin/psql/src/passfile.rs`
  implements libpq `.pgpass`/`passfile`/`PGPASSFILE` lookup (host/port/db/user
  wildcards, `\:`/`\\` escapes, first match, Unix 0600 permission warning and
  ignore, missing-file nonfatal, explicit/PGPASSWORD precedence, per-host
  lookup so `\c`/multi-host use it, wrong-password file mention without
  leaking secrets); new `crates/bin/psql/src/prompt.rs` ports
  `simple_prompt` (/dev/tty else stdin/stderr, termios echo off/restore, CRLF
  strip) and wires psql getPassword trivalue: `-W/--password` pre-connect
  prompt, server password-request prompt with `Password for user <user>:`
  retry, `-w` fail-closed, argv-order override, plus encrypted-key
  `Enter PEM pass phrase:` prompt when a tty is available and clear
  fail-closed error without tty/sslpassword. `main.rs`/`conninfo.rs` add
  comma-separated `host`/`hostaddr`/`port` lists with libpq arity/active
  target semantics, `connect_timeout` (bounded TCP/TLS/startup/target
  queries, `timeout expired`), keepalives/`tcp_user_timeout` validation and
  setsockopt application, `target_session_attrs=any|read-write|read-only|
  primary|standby|prefer-standby` enforcement via `SHOW
  transaction_read_only` / `SELECT pg_catalog.pg_is_in_recovery()` with
  libpq mismatch messages, and `load_balance_hosts` invalid/random
  fail-closed behavior. `secure.rs` enables CRL flags only when CRL
  file/dir loaded, creates `sslkeylogfile` with mode 0600 and warnings, and
  supports encrypted-key prompting; `describe.rs` adds `\conninfo` TLS
  library/protocol/key-bits/cipher/compression/ALPN rows and Host Address.
- **Validation:** psql passes **127 unit + 116 integration** tests
  (`cargo test --offline --locked -p psql`), including 4 new `passfile.rs`
  unit tests, 5 new `crates/bin/psql/tests/client.rs` integration tests
  (passfile escapes/perms/precedence/`\c`, prompts via pipe+pty echo-off,
  multi-host/target attrs/timeout stall/keepalive), 2 new TLS tests in
  `crates/bin/psql/tests/tls.rs` (CRL revocation/keylog/`\conninfo` TLS
  details, encrypted-key sslpassword/fail-closed), and updated `-W` argv
  expectations. `psql` clippy has no new warnings in added code beyond
  pre-existing ones; security ratchet passes (unsafe count 20 at baseline,
  psql unwrap/panic unchanged). Linux arm64 fast-profile bundled psql
  (SHA-256 `2c77fac921da143655ef4394f08cac1dd003ef3b561f27d61822402c986e0f15`)
  validated in disposable `postgres:18 --network none` containers as
  `postgres` against both the W168 pgrust 0.4-beta arm64 TLS server
  (`f1f6ea6c2e`) and official PostgreSQL 18.7: **61/61 checks pass on each**
  (`validate_in_container.sh`: passfile default/env/option/escaped/precedence/
  loose perms/missing/wrong/`\c`, -W/server/eof/-w prompts, CRL empty/revoked
  file+dir/missing, sslkeylogfile 0600/NSS/warning, conninfo TLS rows,
  encrypted-key fail-closed/sslpassword, multi-host failover/arity,
  read-write/read-only/primary/standby-negative target attrs, connect_timeout
  stall bounded 1s, keepalive valid/invalid), **4/4 pty prompt checks pass**
  across bundled+official psql on both servers (`validate_pty_in_container.sh`
  + host `host_pty_validate.py`, echo off and no secret in transcript for DB
  password and encrypted key), and the W183 **45/45 regression passes on
  each** server with the new binary (`validate_w183_compat.sh`).
- **Evidence:** `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w187-psql-client/`
  (`README.md`, `env.txt`, `validate_in_container.sh`,
  `validate_pty_in_container.sh`, `host_pty_validate.py`, `pty_driver.c`,
  `validate_w183_compat.sh`, `logs/`, `build/out/psql`,
  `build/out/pty_driver`); containers removed, no host `~/.cargo` mounted.
- **Remaining gaps:** `require_auth`/`requirepeer` (closed by W198 below),
  GSSAPI/SSPI/OAuth and pass-through SCRAM keys remain fail-closed
  unimplemented;
  `load_balance_hosts=random` rejected (implemented in W218 below); live
  two-server fixture is primary +
  read-only-session server (real streaming standby positive not live-started;
  standby positive in fake-server tests, standby rejection live);
  `connect_timeout` uses socket read/write timeouts rather than libpq async
  poll timer and does not bound DNS resolution; `sslpassword` prompt has a
  single attempt; Windows/macOS pty and Windows `pgpass.conf`/keepalive
  paths compiled but not live-tested; `-W` prompts after conninfo resolution;
  Linux arm64 fast-profile psql only (no x86_64/release artifact or hosted
  CI); `sslcompression=1` runtime behavior beyond NO_COMPRESSION unverified.

### W139 clean 24h soak final collect (2026-12-23)

- **Final collect (old worktree scripts):** `long-soak-meta.json status=completed`;
  `soak_long.sh --collect` rc=0, `summary.json`: rows=2089, duration_s=86465,
  steady RSS 5353.598 MB, `mb_per_conn=0.9834` (peak-delta 1.0089),
  slope +0.0697 MB/h (R² 0.0002), 0 errors/timeouts/sampler/server/query-cancel
  errors; old analyzer reports PASS on memory/slope/errors.
- **Gap caveat (must not be called clean PASS):** host Clamshell Sleep
  02:39:34Z-06:22:43Z (pmset evidence
  `w139-soak/pmset-sleep-wake-2026-12-23.log`) produced cadence
  `expected_interval_s=30 max_gap_s=13349 missed_intervals=799 gaps=4`.
  The W171 cadence-gated analyzer run on a read-only copy in `/tmp` exits 1
  with `[FAIL] sample_cadence actual=799 limit=0` (all other checks PASS);
  evidence: `w139-soak/collect-final-2026-12-23.txt`,
  `collect-gated-copy-2026-12-23.txt`, `status-final-2026-12-23.txt`.
  Thresholds unchanged. A clean 24h/72h rerun on a wake-safe host
  (lid open + AC, or owner-run `sudo pmset -a disablesleep 1`, or dedicated
  Linux host) with the W169 host wake guard is still required.

### Item 6 follow-up W190 (2026-12-24)

- **W190 gated pgrust self-PITR cadence:** `scripts/ops/pitr_cadence.sh`
  `--mode pgrust --experimental-pgrust-pitr --pgrust-bin DIR` (exit 3 without
  the gate; gate/artifact options are usage errors with `--mode native`;
  native mode unchanged) validates the pgrust artifact/share (optional
  `--require-library-extensions`), requires a plain basebackup with matching
  WALGEN/`manifest-*.pgrcm` stamps, structurally validates `.pgrc` archive
  parts, and in full mode runs `pitr_drill.sh --offline` experimental
  pgrust->pgrust self-restore (new: matching pgrust flavors accepted offline,
  mixed/source-mutating rejected, official `pg_verifybackup`/`psql` still
  required, no `pg_basebackup` needed offline). Reports/history record
  `experimental=true`/`production_supported=false`/`gate`/`pgrust.*`
  (WALGEN/`.pgrc` counts and hashes); never production PITR evidence.
  Offline `test_pitr_cadence.sh` **130 passed**, `test_pitr_drill.sh`
  **89 cases** (bash/shellcheck clean). Live `postgres:18 --network none`
  on the W168 arm64 full artifact: pgrust ordinary+`pgrcolumnar` source,
  official `pg_basebackup -X none` with WALGEN `2 756 / 3 756`, 5 segments;
  gated check/verify PASS (RPO 1 s), full + early drills PASS
  (marker/events before-target present, after-target absent; RTO 2 s/3 s,
  recovery 2 s), history preserved (0600, PASS+FAIL pgrust records),
  negatives PASS (missing gate exit 3, corrupt WAL, missing segment,
  WALGEN mismatch, wrong assertion). Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w190-self-pitr-cadence/`;
  details in `docs/production/pitr-pgrust-live-results.md` (W190) and
  runbook backup-restore-pitr.md §5.5. Still open: by-reference `.pgrc`
  live cadence fixture, production-scale RTO/RPO, offsite/immutable +
  encryption, x86_64/hosted CI/scheduled pgrust-mode timers.

### Item 6 follow-up W196 (2026-12-24)

- **W196 by-reference `.pgrc` live self-PITR cadence:** closes the W190
  by-reference live gap. `pitr_cadence.sh` `validate_pgrc_part` now validates
  real spool/archive entries structurally: `PGRC2FMT`/`PRC2` parts, `PRCB`
  bankstats (`version=1`, `meta_len` u64 bounds) and `PRCS` sidecars
  (`payload_len`, kind 1..8, version 1, exact length); byte-level CRC stays
  `pg_checksums`'/loader. New `--expect-pgrc-archive-parts N` (env
  `PITR_CADENCE_EXPECT_PGRC_ARCHIVE_PARTS`, `--mode pgrust` only) fails
  closed exit 1 on count mismatch in every mode and is recorded in
  JSON/Markdown/history/dry-run (`pgrc_archive_parts_expected`/
  `pgrc_archive_parts_ok`). Offline `test_pitr_cadence.sh` **141 passed**
  (was 130). Live `postgres:18 --network none` on the W168 arm64 full
  artifact, by-reference source (`pgrc_parts_in_wal=reference`,
  `pgrc_archive_parts=on`, `pgrc_ref_min_bytes=1`, 3000 pre-backup events,
  3 spool parts): official `pg_basebackup -X none`, WALGEN `2 756 / 3 756`,
  **26** archived `.pgrc` parts (26 `FILE_REF`, 22 `TABLE_DIR_GEN`), 7 WAL
  segments; **9 checks PASS / 8 negatives PASS** — verify-only with
  `--expect-pgrc-archive-parts 26` (RPO 1 s), full drill (RTO 2 s/recovery
  2 s, `marker=2`, `events=3`), direct offline drill, restored
  `pg_checksums --check --pgrc-archive --wal-dir` PASS, history 0600
  preserved; negatives: missing gate rc=3, corrupt archive part, removed
  part count mismatch, removed part typed `FILE_REF` drill failure, WALGEN
  mismatch, checksums corrupt/missing archive. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w196-pitr-byref/`; details
  in `docs/production/pitr-pgrust-live-results.md` (W196) and runbook
  backup-restore-pitr.md §5.5. Still gated experimental
  (`production_supported=false`), not production PITR: scale RTO/RPO,
  immutable offsite/encryption, retention cadence, x86_64/hosted CI and
  scheduled timer firing open.

### Item 6 follow-up W199 (2026-12-28)

- **W199 NBD power-cut rerun with W194-fixed `pg_checksums`:** rebuilt
  `pg_checksums` Linux arm64 in `w168-arm64-builder:rust1.96` (SHA-256
  `bd1ca3fdc7ef3d7e3641203c51e33f6612810eb95ef2d630b36c2cdcdba6a5b2`),
  recreated disposable `w199-nbd-lab:local` (python3 + nbd-client), and
  reran `powerloss_nbd_drill.sh` in fresh privileged OrbStack containers
  (`--only`) on the W168 arm64 artifact (tarball SHA-256 `97b6218d...825ae`).
  Drill updated: `pg_wal` is untouched, W192's delete-the-zero-segment
  workaround removed, all-zero trailing segments retained and required to be
  skipped/counted (`Columnar WAL zero segments skipped: N` + diagnostic),
  plus a read-only corrupt-WAL copy negative control (`invalid WAL page
  magic`). Offline `test_powerloss_nbd_drill.sh` **18 PASS / 0 FAIL**
  (shellcheck/bash -n/py_compile clean). Live: **drop** pending/dropped
  524288 B (flush 1495); **tear** pending 2086912 B / 3072 B torn / 2083840 B
  reversed; **reorder** 532480 B reversed, **141 acknowledged commits
  survived** (sum 10011) — all committed survive, uncommitted 9001 absent,
  WALGEN==CURRENT, retry publish OK, zero segment 2 retained
  (`080acf35...`) with skipped=1, corrupt-WAL negative rc=1, e2fsck -fn
  clean, `pg_checksums --check --wal-dir` rc=0 (0 bad checksums/columnar/
  WAL generations). Honest boundaries unchanged: `true_power_loss=false`,
  `production_supported=false`, userspace-NBD modelled volatile cache;
  crashed-NBD pid kernel limitation (`--only` fresh containers);
  VM-reset/dm-flakey/x86_64/hosted open. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w199-nbd-fixed/`; details
  `docs/production/fault-injection-pgrust-results.md` (W199) and
  `fault-injection-lab.md` §9.

### Item 6 follow-up W198 (2026-12-28)

- **W198 bundled psql `require_auth`/`requirepeer`:** `crates/bin/psql/src/auth.rs`
  adds `AuthPolicy` (libpq `connectOptions2` parsing/validation for
  `require_auth`: password, md5, gss, sspi, scram-sha-256, oauth, none,
  lists, negated `!method`, duplicate/mixed/invalid pre-dial errors; explicit
  empty arms empty allowed set) and enforces per-AuthRequest/SASL-mechanism/
  channel-binding checks with libpq messages, refusing before sending
  credentials. `main.rs` adds Unix-socket-only `requirepeer`
  via `pgclient::check_requirepeer_fd` (reusing pgclient's existing
  SO_PEERCRED/getpeereid + getpwuid_r implementation; zero new `unsafe`,
  security ratchet unchanged; TCP ignored as libpq does);
  `conninfo.rs` accepts the options; URI/env (`PGREQUIREAUTH`/`PGREQUIREPEER`)
  work. Tests: `cargo test -p psql` **135 unit + 117 integration** (8 new
  auth unit tests, 1 new integration test), fmt clean, no new clippy errors
  in added code. Live Linux arm64 bundled psql (SHA-256
  `a6715bd46fb23928734d4f3dc770da11b624aa5f49850acc541af213796374e1`) in
  disposable `postgres:18 --network none`: **37/37 cases identical**
  (rc/stdout/stderr) to official PG18.7 psql on both official PG18.7 and
  W168 pgrust 0.4-beta servers; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w198-psql-auth/`. Remaining:
  GSSAPI/SSPI/OAuth and SCRAM pass-through keys fail-closed; x86_64/release
  and hosted CI not run.

### Item 6 follow-up W200 (2026-12-28)

- **W200 real stopped hot-standby PGDATA `pg_checksums` validation:**
  `pg_checksums` read-only `--check` now accepts `DB_IN_ARCHIVE_RECOVERY`
  (state 5, i.e. an immediate/crash-stopped standby copy) with a loud
  `cluster is in archive recovery state` warning while still running every
  checksum/columnar/WALGEN/WAL check; mutating modes (`--enable`/`--disable`/
  `--repair-walgen`) still require `DB_SHUTDOWNED`/`DB_SHUTDOWNED_IN_RECOVERY`
  and refuse byte-identically. `XactStatusOracle` trusts explicit CLOG
  `COMMITTED`/`ABORTED` in archive-recovery state while `IN_PROGRESS` stays
  fail-closed. New `scripts/ops/standby_pgchecksums_drill.sh` + offline
  `scripts/ops/test_standby_pgchecksums_drill.sh` (**9 PASS**, wired into
  `verify-all.sh --lane script-dry-runs`). Tests: `pg_checksums_cli`
  **26 unit + 74 CLI** (2 new CLI tests), fmt/clippy `-D warnings` clean,
  security-ratchet OK. Live (disposable `postgres:18 --network none`,
  W199-fixed binary rebuilt from this branch, SHA-256
  `e5797c575526e39cb1ff6e6b2b4dea000c92cb2423b5049a7cc20e17a3853f3c`,
  W168 pgrust arm64 artifact, official PG18 pg_basebackup/psql): real
  primary -> physical hot standby with columnar `pgrcolumnar`/`pgrc_flush`
  and heap committed/rolled-back/open-txn workload; standby caught up to
  target LSN `0/40000F8`, rows equal, WALGEN/CURRENT `9` agree; **11 checks
  PASS / 7 negatives PASS** — fast-stop (SIGTERM, state 2) and
  immediate-stop (SIGQUIT)/crash-kill (SIGKILL) (state 5) copies all pass
  read-only `--check --wal-dir` and plain `--check` with identical
  before/after hashes, 0 bad checksums/columnar/WAL generations, state-5
  warning present, `--enable` refused; negatives: corrupt heap page,
  corrupt columnar part, corrupt WAL magic (`invalid WAL page magic`),
  truncated WAL, empty and missing `--wal-dir` all fail closed. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w200-standby-pgchecksums/`.
  Remaining: single-host small-scale experimental evidence
  (`production_supported=false`); multi-node/fencing/scale, x86_64/hosted
  CI and recovery-in-progress online checks remain open.

### Item 6 follow-up W201 (2026-12-28)

- **W201 pg_waldump live cross-verification:** new
  `scripts/ops/pgwaldump_crossverify_drill.sh` (live evidence generator in
  disposable `postgres:18 --network none` with W168 pgrust arm64 artifact),
  `scripts/ops/pgwaldump_crossverify.py` (structural comparator + JSON
  report) and offline `scripts/ops/test_pgwaldump_crossverify.sh`
  (**22 PASS**, wired into `verify-all.sh --lane script-dry-runs`).
  Candidate `pg_waldump` sha256 `72d9b064...b1fd53`. Live results:
  - native official PG18.7 workload (heap/index hash/brin/gin/gist/spgist,
    vacuum/full, DDL, savepoints, 2PC, logical messages, tablespace,
    reindex): **15/15 probes byte-identical** across official PG18.7,
    candidate and bundled W168 `pg_waldump`; **28,333 records**, 0 diffs.
  - pgrust pgrcolumnar workload (`pgrc_flush`/`pgrc_compact`/WALGEN/
    archive parts): **15/15 probes PASS**, **26,926 records**; candidate
    vs bundled byte-exact; official structural match normalized only for
    declared pgrust extensions: **21** diffs (pgrc rmid 150 18 = DIR_CREATE
    1, ROWID_RESERVE 2, ROWID_EXTENTS 2, PUBLISH 3, FILE_REF 4, ROW_UPDATE
    6; Storage TABLE_DIR_GEN 3); official unknowns 21 matched / 0
    unexpected; `-D`/`--pgdata`/`--path`/`--stats-only` equivalence PASS.
  - fresh-cluster clean zero tail for both native and pgrust: unbounded
    official rc=1 `invalid record length ... got 0`, candidate/bundled
    rc=0 empty stderr and byte-identical stdout; bounded `--limit=1` all
    identical (1 record).
  Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w201-pgwaldump-crossverify/final/`
  (`report.json`, `run.env`, `native/`, `pgrust/`). Limits: dump-level only
  (not WAL replay/recovery); official does not semantically decode pgrc/
  Storage extension payloads; not every RMGR/option; other PG minor
  versions, scale, x86_64/hosted remained open.


### Item 6 follow-up W202 (2026-12-28)

- **W202 semi-automatic migration replication plan apply:** new standalone
  `scripts/ops/apply_replication_plan.sh` + offline
  `scripts/ops/test_apply_replication_plan.sh` (**102 passed, 0 failed**;
  main agent wires into `verify-all.sh --lane script-dry-runs`). Consumes
  the W191 mode-0600 redacted plan
  (`format=pgrust-migration-replication-plan-v1`), strictly parses/validates plan + separate mode-0600/0400
  `--conninfo-file` (`subscription=<db>.<name><TAB><conninfo>`; conninfo
  never in argv/stdout/stderr/report/logs, plan conninfo must be
  `REDACTED`), preflights target connectivity/databases/owner roles/existing
  slots+subscriptions before mutation, applies slots first
  (`pg_create_physical_replication_slot`/`pg_create_logical_replication_slot`)
  then subscriptions (`CREATE SUBSCRIPTION` with slot_name/create_slot/
  enabled/binary/streaming + `ALTER SUBSCRIPTION ... OWNER TO`;
  `create_slot=false` when a plan slot matches slotname else true), skips
  compatible existing objects idempotently, fails closed on mismatches,
  refuses temporary slots, supports `--check`/`--dry-run` (no writes/masked
  SQL) and atomic mode-0600 `--report-json`. Live on disposable `postgres:18
  --network none` native PG18.7 publisher+target clusters (arm64, no pgrust
  artifact): dry-run/check exit 0; apply #1 created physical+logical
  (`test_decoding`) slots and enabled subscription `w202_sub` (owner
  `app_owner`, publication `w202_pub`, stream parallel), worker active,
  initial 3 rows synced + streamed row 4 replicated; rerun applied 0/skipped
  3; negatives (insecure conninfo, wrong plan format, existing slot plugin
  mismatch, missing owner) exit 1 no mutation; no secret leak. Real W191
  plan fixture accepted by `--check`. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w202-replication-plan/`;
  details `docs/production/upgrade-live-results.md` W202. Remaining:
  semi-automatic only (operator secrets file, publisher old
  subscription/slot cleanup + subscriber resync; LSN resets), target must
  already have `wal_level=logical`/roles/DBs/tables, apply does not wait for
  initial sync or worker health, native PG18.7 arm64 live only
  (pgrust-target live apply/x86_64/hosted CI open); not production cutover

### Item 6 follow-up W205 (2026-12-28)

- **W205 extension compatibility boundary + production cutover drill:**
  `docs/production/extension-support-boundary.md` states the product boundary
  (no native/C extension ABI or dlopen; bundled target
  `share/extension/*.control` only; unsupported PostGIS/TimescaleDB/Citus/
  pg_partman/PL/Python/etc.; no runtime `.so` promise). Both
  `scripts/ops/logical_upgrade.sh` and `scripts/ops/native_pg_migrate.sh`
  now run fail-closed `--extension-preflight` by default (explicit flag
  accepted; source `pg_extension` vs target control files; missing
  extension refused before dump/target including `--dry-run`; repeatable
  explicit-unsafe `--allow-missing-extension NAME`; malformed metadata
  refused; version/default mismatch warn + `--update-extensions`; counters
  `extensions_preflight_ok/missing/allowed_missing` in dry-run/OK lines).
  `scripts/ops/test_native_pg_migrate.sh` **97 passed** (was 86).
- New experimental `scripts/ops/cutover_drill.sh` wraps the migration
  scripts (no reimplementation): validates source/target flavors, runs
  fail-closed preflight (`--extension-preflight --require-quiesced`),
  verifies no active source writers, snapshots source/target tables row
  counts + MD5 checksums + sequences + extensions, proves source unchanged
  before/after, simulates application writes on target
  (`--switch-sql`/`--rollback-probe-sql`), and writes JSON/Markdown evidence
  with RTO/RPO/downtime (`production_supported=false`).
  `--simulate-verification-failure` exercises fail-closed rollback;
  `--dry-run` creates no target/work/evidence. New offline
  `scripts/ops/test_cutover_drill.sh` **20 passed**.
- Live in disposable `postgres:18 --network none` with W168/W199 pgrust
  arm64 artifact (48 share controls): native PG18.7 -> pgrust 0.4 **clean
  cutover PASS** (`LOGICAL_UPGRADE_OK`, preflight ok=3 missing=0, pgcrypto
  1.3->1.4/hstore 1.4->1.8, 4 tables/checksums, 1 sequence, 3 extension
  names; switch write visible on target, source unchanged and rollback
  probe OK; RTO/downtime 5s, migration 4s, total 6s, RPO rows=0 frozen
  drill); extension preflight supported both scripts PASS; synthetic
  unsupported `postgis` control refused by both `logical_upgrade.sh`
  (`extunsupported:postgis=3.4`, no target/dump) and `cutover_drill.sh
  --dry-run`; active-writer open-transaction cutover negative exit 1 with
  no target/dump; simulated verification-failure rollback exit 1 with
  source byte-identical/serviceable and switch SQL not executed. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w205-cutover-extension/`.
- Remaining: unsupported live extension is a synthetic SQL-only control
  fixture (stock native PG18 46 controls are all bundled by the pgrust
  artifact); small-scale single DB native->pgrust only (no live
  pgrust->native cutover_drill run in W205); whole-second timings; RPO=0
  only for frozen drill; check-time quiescence not fencing; no production
  config/TLS/DNS/service switch/large-scale/x86_64/hosted CI; cutover drill
  is procedural evidence (`production_supported=false`), not production
  certification.

### Item 6 follow-up W206 (2026-12-28)

- **W206 external fencing provider hook + failure-detector/RTO/RPO SLA reporting:**
  `scripts/replication/ha_multicontainer_drill.sh` gains optional
  `--fencing-command CMD` + `--fencing-timeout S` (1..120, default 10) used
  instead of built-in `docker stop` in positive fencing and negative-C
  injected failure. Contract: `bash -c CMD` with validated safe env
  `PGRUST_FENCE_NODE`, `PGRUST_FENCE_EPOCH`, `PGRUST_FENCE_TARGET`,
  `PGRUST_FENCE_TARGET_IP`, `PGRUST_FENCE_ROLE=old_primary`,
  `PGRUST_FENCE_REASON`; exit 0 within timeout = confirmed fence (still
  followed by bounded write probe), nonzero/timeout/missing/spawn failure =>
  fail-closed `FENCE_UNCONFIRMED`, no promotion. Raw command is never logged
  or placed in report; stdout/stderr is captured in own process group and
  emitted bounded (<=1024 B + truncation) and redacted. Report adds
  `fencing_provider` (`container_stop`|`external_command`),
  `fencing_command_configured`, `fencing_kind`/`fencing_scope`, fence
  `timeout_seconds/result/timed_out/evidence_captured/durations_ms/
  output_excerpt` and negative equivalents. Default container_stop unchanged.
  Adds bounded `--probe-interval-ms` (50..10000, default 200),
  `--failure-threshold` (1..10, default 1), `--promote-timeout-ms`
  (100..600000, default derived from `--timeout`); report timestamps
  failure-detected -> fence-start/confirm -> promote-start/complete ->
  client-success, `rto_rpo.rto_ms` (detected -> first successful client
  write/read row 904), legacy `failover_rto_ms`, and `rpo` (acked committed 2,
  lost 0, local-only 902 excluded, unacked 903 not committed,
  `rpo_rows_lost=0`). Optional `--sla-rto-ms N` / `--sla-rpo-rows N` yield
  PASS/FAIL/NOT_CONFIGURED SLA checks report-only by default;
  `--enforce-sla` requires a threshold and aborts fail-closed (exit 1, status
  FAIL). `experimental_report.py ha-multicontainer` validates new fields fail
  closed while keeping legacy W193/W181 reports valid. Tests 24 Python
  (+7) and 122 offline shell (+8), bash -n/shellcheck clean. Live on macOS
  arm64 OrbStack/Docker 29.8.2 + official postgres:18 + W186-fixed artifact
  tar `b12554f36e31eac7dc7e67a443adfb1ad89707520bd70f551c28e49e46e97662`:
  (1) external stub exit-1 negative PASS: positive fence confirmed before
  promote, timeline 1->2, `rto_ms=5711`, `failover_rto_ms=7708`,
  `rpo_rows_lost=0`, SLA 30000ms/0 rows PASS with enforce, redaction verified
  (`password=[REDACTED]`/`token=[REDACTED]`, fake secret absent from
  report/logs), negative C `FENCE_UNCONFIRMED` no promote/timeline bump;
  (2) external timeout negative (`--fencing-timeout 2`, rc=124 timed_out=true)
  `FENCE_UNCONFIRMED` PASS, `rto_ms=5774`; (3) default container_stop
  regression PASS with report-only SLA FAIL accepted (`rto_ms=5564`,
  `sla overall=FAIL report_only=true`); (4) `--enforce-sla` rto limit 1ms
  fail-closed exit 1 status FAIL/validator exit 1; cleanup 0/0/0 each run.
  Note `/w199-nbd-fixed/art` is the W168 artifact (postgres `f360a123...`)
  predating W186's SyncRep fix and timed out in existing syncrep_timeout
  iteration 5; preserved log in evidence; validation used W186-fixed artifact.
  Still single Docker host/local bridge; no built-in IPMI/cloud/power STONITH
  provider, no consensus implementation, no multi-host/high-load validation,
  no production HA or RTO/RPO SLA; external hook is operator-supplied
  integration seam only. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w206-ha-fencing-sla/`.

### Item 6 follow-up W220 (2026-12-28)

- **W220 external fencing hook + failure-detector/RTO/RPO/SLA parity for experimental auto-failover/quorum drills:**
  `scripts/replication/ha_auto_failover_drill.sh` and `ha_quorum_drill.sh` gain
  optional `--fencing-command CMD`/`--fencing-timeout S` (1..120, default 10)
  replacing local process-stop / manual SIGSTOP in positive fence and negative
  injection/refusal phases. Contract matches W206: `bash -c CMD` with safe
  validated env `PGRUST_FENCE_NODE`, `PGRUST_FENCE_EPOCH`,
  `PGRUST_FENCE_TARGET`, `PGRUST_FENCE_TARGET_IP`, `PGRUST_FENCE_ROLE`,
  `PGRUST_FENCE_REASON`; exit 0 within timeout confirmed (still followed by
  bounded write probe), nonzero/timeout/missing => fail-closed
  `FENCE_UNCONFIRMED` no promote; raw command never logged/reported; bounded
  redacted output excerpt. Defaults preserve local process-stop
  (`fencing_provider=local_process_stop`) and manual SIGSTOP
  (`fencing_provider=manual_sigstop`, `automatic_failover=false`,
  `automatic_fencing=false`); quorum adds explicit negative fence-unconfirmed
  refusal (`negative_fence_failure`). `--sla-rto-ms N`/`--sla-rpo-rows N` +
  `--enforce-sla` add failure-detector timestamps, `rto_rpo.rto_ms` (failure
  detected -> first successful client write/read row 904), RPO (acked 2/lost 0/
  local-only 902 excluded/unacked 0), and SLA PASS/FAIL/NOT_CONFIGURED
  report-only default or fail-closed enforce. Validators keep legacy reports
  valid and fail closed on tampering. Tests: Python quorum 20 (+7), auto 23
  (+6), multicontainer 24 unchanged; shell offline 136 (+14); bash -n/
  shellcheck/doc-paths/script-lint/security-ratchet clean. Live on macOS arm64
  OrbStack/Docker 29.8.2 + official postgres:18 --network none + W186-fixed
  arm64 artifact `b12554f3...e97662`: 8/8 runs PASS/expected — external exit-1
  and timeout (`--fencing-timeout 2`, rc=124) negatives => FENCE_UNCONFIRMED,
  default local process-stop/manual-SIGSTOP regressions with report-only SLA
  FAIL accepted (`rto_ms=1851` auto / `4423` quorum), enforce-SLA fail-closed
  exit 1 status FAIL/validator refuse; redaction verified (no
  `SUPERSECRET`/`abc123` in reports/logs). Still single-host experimental
  witness/process-stop simulation, not multi-host/STONITH/consensus/
  production HA/SLA; external hook is operator-supplied integration seam only.
  Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w220-ha-fencing-parity/`.

### Item 5 follow-up W204 (2026-12-28)

- **W204 continuous verification matrix tooling (code-completable):**
  `scripts/ci/workspace-tests-full.sh` deterministic offline-metadata
  enumeration + sorted round-robin `--shard N/M` + `fuzzgen` exclusion +
  `--kind check|test` + `--plan`/`--dry-run`/`--check` + timeout; wired as
  `verify-all.sh --lane workspace-tests-full` and an 8-shard nightly job pinned
  to Rust 1.96.0. `scripts/ci/sanitizers.sh` unified `--plan`/`--check` matrix
  over existing ASan/TSan/pagepool TSan/Miri gates with digest-pinned Docker
  image validation and explicit fail-closed UBSan GAP; wired into
  `quality-gates.yml` and `nightly.yml` sanitizer jobs. `scripts/ci/live-drill-matrix.sh`
  code-defined `linux/amd64`+`linux/arm64` x
  `build,smoke,sql,isolation,upgrade,backup,benchmark,soak,observability` plan
  with delegated offline dry-runs and exit-78 gaps for unwired
  upgrade/backup/soak live execution; wired into nightly offline plan and
  experimental `full-matrix-plan` / opt-in `full-matrix`. `scripts/ci/live-crash-fuzz-modes.sh`
  explicit live-mode GAP scaffold (exit 78) plus nightly `crash-fuzz-live-gap`
  job; offline crash-simulator/fuzzgen lanes remain wired. Offline tests:
  `test_workspace_tests_full.sh`, `test_sanitizers.sh`,
  `test_live_drill_matrix.sh`, `test_live_crash_fuzz_wiring.sh` (all wired
  into `verify-all.sh --lane script-dry-runs`) and `test_workflow_matrix.py`
  (workflow YAML/pinning/jobs/gaps guard, wired into `script-lint`). Docs:
  `docs/ci-matrix.md` plus README/GOALS/verification-gaps updates. Local
  validation: lanes `script-lint`, `script-dry-runs`, `doc-paths`,
  `security-ratchet`, new tests, local actionlint; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w204-ci-matrix/`. **Hosted
  Actions remain disabled (HTTP 422); hosted runs of all new jobs are pending
  and not claimed.** Not run locally: real full-workspace compile/test,
  sanitizer/Miri/live matrix execution; remaining gaps: hosted CI evidence,
  live crash/fuzz modes, live matrix upgrade/backup/soak orchestration, UBSan
  (unsupported rustc 1.96.0), full-workspace Miri/sanitizer coverage.


### Item 6 follow-up W208 (2026-12-28)

- **W208 SQL divergence ratification record + always-on hunk-level semantic
  gate:** recorded owner dispositions for all 13 remaining Linux SQL
  regression divergences in `scripts/regress/sql_divergence_register.json`
  (`pgrust-sql-divergence-register/v1`, 13 entries, 118 total hunk budget):
  4 tie/unordered baseline rows countersigned (`inet`, `geometry`,
  `create_index`, `updatable_views`), 7 result-neutral plan-shape entries
  accepted with re-open triggers (non-blocking planner-parity follow-ups), and
  architecture carves for `aggregates` (parallel/Gather + plan-dependent
  `balk`) and `sysviews` (`Caller tuples`) added as
  `docs/design/carve-ratifications.md` §12/§13. `analyze_sql_divergences.py`
  now loads/validates the register (status/labels/hunk budget/coverage) and
  reports register decisions/issues; `scripts/ci/linux-full-regress.sh` always
  enforces the hunk-level semantic gate after the raw policy summary (legacy
  `--semantic-report` no-op; raw 99 PASS / 13 FAIL remains separately
  visible). Offline analyzer tests **30 pass** (was 23); updated analyzer on
  the preserved W175 evidence (112 tests) exits 0 with
  `register_issue_count=0`, 118 hunks classified, 0 real mismatches. Not a new
  live `pg_regress` run; hosted CI remains disabled. Docs:
  `regression-divergence-policy.md`, `sql-regression-linux-full-results.md`,
  `carve-ratifications.md` §12/§13.

### Item 6 follow-up W209 (2026-12-28)

- **W209 workflow action SHA pinning + strict audit gate:** pinned all 155
  `uses:` references in `.github/workflows/*.yml` to full 40-hex commit SHAs
  (`actions/checkout`, `actions/upload-artifact`,
  `actions/download-artifact`, `actions/cache`,
  `dtolnay/rust-toolchain@1.96.0`/`@master`, `Swatinem/rust-cache@v2` with
  readable tag comments); wired `scripts/release/check_action_pins.sh --strict
  --check` into `scripts/ci/verify-all.sh --lane script-lint` (fails on any
  unpinned/digest-unpinned reference); updated `supply-chain.yml` comment,
  `docs/release/container-signing.md` and `docs/release/process.md`.
  `doc-paths`/`script-lint` (incl. actionlint + strict pin gate)/security
  ratchet pass; hosted Actions still disabled on the fork (owner action).

### Item 6 follow-up W213 (2026-12-28)

- **W213 owner-gated release container path + hosted action-pin check:**
  wired `container-release-plan` (fail-closed gate on
  `vars.ENABLE_CONTAINER_RELEASE == 'true'`, `CONTAINER_REGISTRY`,
  `CONTAINER_REPOSITORY`, `CONTAINER_SIGN_MODE`, registry/cosign secrets and
  tools; skips with notice when disabled), `container-build` (Linux x86_64
  + aarch64 matrix packaging validated release tarballs into
  digest-pinned-base reproducible OCI archives with
  `build_container_image.sh` and syft 1.58.0 container SBOMs with
  `generate_container_sbom.sh`), and `container-release` (immutable-tag
  refusal, per-arch `v<version>-amd64`/`-arm64` push via `--password-stdin`,
  digest resolution, pinned cosign 2.4.1 sign/attest/verify via
  `sign_container_image.sh`/`verify_container_image_signature.sh`, keyless
  OIDC or 0600 base64 key temp files, `container-release-evidence` report +
  SBOMs/logs, never `latest`, no combined index) into `release.yml`.
  Added offline `action-pins` job in `supply-chain.yml` running
  `scripts/release/check_action_pins.sh --strict --check`; all 164 workflow
  `uses:` refs remain full-SHA pinned. New
  `scripts/release/test_release_container_workflow.py` (54 assertions)
  invoked by `test_container_signing.sh` (29 cases, existing
  `script-dry-runs` wiring; no `verify-all.sh` edit). Docs updated
  (`container-signing.md`, `process.md`, `supply-chain.md`,
  GOALS/README/verification-gaps); evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w213-release-container-signing/`.
  **Hosted container push/sign/verify and hosted action-pins job not run**
  (owner registry credentials/secrets/approval + GitHub Actions disabled on
  fork); no hosted run or published image claim.

### Item 6 follow-up W225 (2026-12-28)

- **W225 extended SQL batch4 (final):** added `--profile batch4`, 7 batches /
  **14 additional upstream 18.6 tests** (`copy_io`: `copy copyselect copydml
  copyencoding`; `copy2_lobj`: `copy2 largeobject`; `plpgsql`; `psql` with
  `create_index,create_am`; `event_triggers`: `event_trigger
  event_trigger_login` with `create_index,create_am`; `pubsub`: `publication
  subscription`; `numa_tablespace`: `numa tablespace`), 4 baseline prerequisite
  runs / 18 requested, disjoint from the 112-test baseline and W212/W216/W221's
  87 (101 selected extended total). Added static `explicit_excluded_spec`
  table for the 5 remaining non-runnable tests with reasons
  (`collate.icu.utf8`, `collate.linux.utf8`, `collate.windows.win1252`,
  `opr_sanity`, `select_views`) and `--plan`/`--check` corpus accounting:
  **112 baseline + 101 extended + 15 built-in harness exclusions + 5 explicit
  exclusions = 233/233** (0 unaccounted). Bounds updated to 10..110 extended /
  130 total requested; offline `scripts/regress/test_extended_sql_regression.sh`
  **208 passed, 0 failed** (was 158; batch4 plans/checks/dry-run/live filtering,
  explicit-exclusion overlap/duplicate/accounting negatives, updated counts);
  bash -n/shellcheck clean. Live Linux aarch64 Docker `postgres:18` (same
  W199/W168 full artifact, pinned PG18.7 tools/libpq): profile all harness OK,
  23 batches, extended **81 PASS / 20 FAIL / 0 SKIP** (W212 29/6 + W216 24/8 +
  W221 16/4 + W225 12/2), prerequisites **14 PASS / 6 FAIL** (known baseline
  `create_index` x5 + `geometry` tie-order), total **95 PASS / 26 FAIL / 0
  SKIP**; profile batch4 alone: extended **12 PASS / 2 FAIL / 0 SKIP**,
  prerequisite **2 PASS / 2 FAIL** (`create_am` x2 pass; `create_index` x2
  known tie-order), total **14 PASS / 4 FAIL / 0 SKIP**. Batch4 failures:
  `copy2` (1 hunk; `widget` type fixture lives in C-`regress.so`
  harness-excluded `create_type`, prerequisite fixture gap) and `plpgsql`
  (1 EXPLAIN-only `Gather` vs `Result` plan-shape hunk); `psql` passed both
  final runs (a recon run with incomplete `create_am` prerequisite observed
  one timing-sensitive rows-before-error hunk). No new value/error bug, no
  Rust fix or SQL/expected/allowlist/register changes. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w225-sql-extended-batch4/`
  (profile all root + `profile-batch4/`; profile all JSON SHA-256
  `3881fb537a99b2f5261f33bbaa145c9d73414d8b4dc9f42b0f4d9f3274223cd8`). Docs
  updated (extended-results, verification-gaps, divergence policy, README,
  production README). Remaining gaps: non-gating/not wired into
  `verify-all.sh`/workflows, local arm64 Docker only, planner/parallel/
  ordering-fixture follow-ups, `copy2` C-fixture gap, `psql` timing-sensitive
  streaming case, and existing baseline `create_index`/`geometry` tie-order
  divergences.

### Item 6 follow-up W221 (2026-12-28)

- **W221 extended SQL batch3:** added `--profile batch3` and 6 batches / **20
  additional upstream 18.6 tests** disjoint from the 112-test baseline and
  W212/W216's 67 (87 extended total; default `all` includes all three
  profiles; 16 baseline prerequisite runs, 103 requested; bounds 15..100
  extended / 120 total, per-batch max 20; `numeric` prerequisite for
  `numeric_big`, `create_misc` for `with`/`select_parallel`, `create_index`
  for `alter_table`). Offline
  `scripts/regress/test_extended_sql_regression.sh` **158 passed, 0 failed**
  (was 130; batch3 profile/checks/dry-run/live filtering, duplicate
  prerequisite negative, updated bounds/counts). Live Linux aarch64 Docker
  `postgres:18` (same W199/W168 full artifact, pinned PG18.7 tools/libpq)
  profile all: harness OK, extended **69 PASS / 18 FAIL / 0 SKIP** (W212 29/6
  + W216 24/8 + W221 16/4), prerequisites **12 PASS / 4 FAIL** (known baseline
  `create_index` x3 + `geometry` tie-order), total **81 PASS / 22 FAIL / 0
  SKIP**; profile batch3 alone: extended **16 PASS / 4 FAIL / 0 SKIP**,
  prerequisite 3/1 (`create_index`), total **19 PASS / 5 FAIL / 0 SKIP**.
  Batch3 failures are plan-shape (`with`, `write_parallel`), unordered/tie
  fixture + plan-shape (`window`), or parallel/Gather carve + plan-shape/
  parallel stats/context (`select_parallel`), with 0 new `+ERROR:` lines, no
  value bug, and no Rust fix. `opr_sanity` was tried and excluded again because
  it needs the C `regress.so` `binary_coercible` helper from `test_setup` (14
  missing-function errors). No allowlist/register/SQL/expected changes; docs
  updated (extended-results, verification-gaps, divergence policy, README);
  doc-paths/script-lint/security-ratchet clean. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w221-sql-extended-batch3/`
  (profile all root + `profile-batch3/`). Remaining gaps: **19 of 233**
  upstream SQL tests unselected (ICU/Windows/Linux collation, copy*,
  event_trigger*, largeobject, numa, opr_sanity C helper, plpgsql, psql,
  publication/subscription, select_views, tablespace); extended lane remains
  non-gating/not wired into `verify-all.sh`/workflows; planner/parallel/
  ordering-fixture follow-ups; local arm64 Docker only (no x86_64 live run or
  hosted Actions).

### Item 6 follow-up W216 (2026-12-28)

- **W216 extended SQL batch2 + profiles:** extended
  `scripts/regress/run-extended-sql-regression.sh` with `--profile
  {all,batch1,batch2}` (default all), a second curated selection of 5 batches /
  **32 additional upstream 18.6 tests** disjoint from the 112-test baseline and
  W212's 35 (67 extended total), and reused baseline prerequisites across
  fresh-cluster batches (`create_index` in `brin` + `catalog_xml`; 12
  prerequisite runs, 79 requested; bounds 15..80 extended / 80 total,
  duplicate-within-batch rejected). `catalog_xml` groups baseline fixture
  prerequisites (`create_index line lseg box path polygon circle geometry
  hash_index create_index_spgist brin`) and runs `stats_ext` before `stats`
  (`check_estimated_rows()`); `amutils` now passes with full AM fixtures.
  Offline tests `scripts/regress/test_extended_sql_regression.sh` **130 passed,
  0 failed** (was 88; profiles/dry-run/live filtering, duplicate prerequisite
  negative, updated counts). Live Linux aarch64 Docker `postgres:18` (same
  W199/W168 full artifact, pinned PG18.7 tools/libpq, 186 hashed files) profile
  all: harness OK, extended **53 PASS / 14 FAIL / 0 SKIP** (W212 29/6 + W216
  batch2 24/8), prerequisites **9 PASS / 3 FAIL** (unchanged accepted baseline
  `create_index` x2 + `geometry` tie-order), total **62 PASS / 17 FAIL / 0
  SKIP**. New batch2 extended failures are plan/EXPLAIN shape
  (`partition_aggregate`, `partition_join`, `partition_prune`, `explain`,
  `memoize`, `rowtypes`), parallel/Gather carve + hash-batching stats
  (`join_hash`, no query value mismatch), or unordered MERGE trigger/RETURNING
  order + EXPLAIN instrumentation (`merge`); no new value/error/unsupported
  failure, no Rust fix, no allowlist/register/SQL/expected changes. Docs
  updated (extended-results, verification-gaps, divergence policy, README);
  doc-paths/script-lint/security-ratchet clean. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w216-sql-extended-batch2/`.
  Remaining gaps: 39 of 233 upstream SQL tests unselected; extended lane still
  non-gating/not wired into `verify-all.sh` or workflows; planner/parallel
  parity, EXPLAIN/hash-batching instrumentation follow-ups; local arm64 Docker
  only (no x86_64 live run/hosted Actions).

### Item 6 follow-up W212 (2026-12-28)

- **W212 extended upstream SQL regression coverage (non-gating lane):** added
  `scripts/regress/run-extended-sql-regression.sh` (`--plan`/`--check`/
  `--dry-run`/live, disposable digest-pinned `postgres:18`, reuse of existing
  `run-sql-regression.sh`, fail-closed harness/timeout/report validation,
  JSON+Markdown reports with hashes) and offline test
  `scripts/regress/test_extended_sql_regression.sh` (**88 passed, 0 failed**).
  Curated 5-batch selection of **35 additional upstream 18.6 tests disjoint
  from the 112-test policy baseline** plus baseline prerequisite
  `create_index` (36 requested; bounded 15-40; no C `regress.so`/`test_setup`;
  112 policy baseline and `sql_divergence_register.json` unchanged). Live
  Linux aarch64 Docker run against W199/W168 full artifact: harness OK,
  extended **29 PASS / 6 FAIL / 0 SKIP**, prerequisite 0/1 (known tie-order),
  total **29 PASS / 7 FAIL / 0 SKIP**; six extended failures are plan-shape
  (`generated_virtual`, `limit`, `incremental_sort` incl. parallel/Gather
  carve, `groupingsets`) or unspecified-order fixtures (`sqljson` window
  aggregate, `tsrf` `DISTINCT ON` without `ORDER BY`), with no new value bug,
  internal error, timeout, or C-extension failure. No fixes applied; expected
  outputs/SQL unmodified. Raw evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w212-sql-extended/`; results
  doc `docs/production/sql-regression-extended-results.md`. Remaining gaps:
  planner parity, 71 unselected upstream tests (heavy/extension/partition/
  ICU/stats etc.), no CI wiring for extended lane, no x86_64 live run/hosted
  Actions.

### Item 6 follow-up W211 (2026-12-28)

- **Upgrade completeness closure:** `scripts/ops/cutover_drill.sh` now
  forwards `--convert-columnar-to-heap` to `native_pg_migrate.sh` for native
  targets (report field `convert_columnar_to_heap`); extension-preflight
  refusals include `extensions_preflight_missing=<N>`; added clearly labelled
  SQL-only fixture `scripts/ops/fixtures/w211-test-share/extension/
  w211_fixture_ext.{control,--1.0.sql}` for missing-target-control drills.
- **Live (arm64 Docker `postgres:18 --network none`, pgrust 0.4 artifact
  `f1f6ea6`):** pgrust 0.4 -> native PG18.7 clean cutover drill PASS with a
  heap+`pgrcolumnar` fixture and `--convert-columnar-to-heap` (5
  tables/checksums, events converted to heap, sequence/extensions/roles,
  simulated switch write visible on target, source unchanged/serviceable,
  RTO 5s, RPO 0 frozen) plus columnar-without-convert, active-writer and
  simulated-verification-failure negatives; `apply_replication_plan.sh`
  against a pgrust 0.4 target with a native PG18.7 publisher (physical +
  logical slots, subscription options/owner, initial 3-row sync + streamed 4th
  row, idempotent skip 3, 4 negatives, no secret leak); extension preflight
  live: all 46 stock postgres:18 controls are present in pgrust (no real
  missing stock control; synthetic fixture used), `pgcrypto`/`hstore`/
  `uuid-ossp` supported preflight ok=4 and live logical upgrade passed, and
  missing fixture refused by `logical_upgrade.sh` / `cutover_drill.sh`
  (dry-run and live) with `extensions_preflight_missing=1`.
- Offline: `test_cutover_drill.sh` **23 passed** (was 20),
  `test_native_pg_migrate.sh` **97 passed**, `test_apply_replication_plan.sh`
  **102 passed**; docs/script-lint/security-ratchet clean. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w211-upgrade-completeness/`;
  details `docs/production/upgrade-live-results.md` W211. Remaining: large
  scale, TLS/SCRAM, DNS/service switching, production cutover certification,
  x86_64 and hosted CI; synthetic fixture is not PostGIS/plpython install
  evidence; pgrust-target apply uses a superuser owner fixture and does not
  validate worker health/lag.

### Item 6 follow-up W224 (2026-12-28)

- **Replication plan apply health/sync wait:** `scripts/ops/apply_replication_plan.sh`
  adds opt-in `--wait-sync-timeout SECONDS` (0 default preserves legacy),
  `--require-worker-healthy`, and `--max-lag-bytes N`: after creating or
  idempotently skipping enabled subscriptions, poll target
  `pg_stat_subscription` (leader pid active, relid IS NULL),
  `pg_subscription_rel` (all states `r`, empty publication accepted), and
  best-effort target-side lag; timeout/unsupported/malformed catalogs fail
  closed with FAIL report and `sync`/`subscription_sync` fields (`status`,
  `waited_ms`, worker, tables, lag bytes, pid/LSNs; never secrets). Disabled
  plan subscriptions report `status=disabled` and are not waited unless
  `--require-worker-healthy` rejects them before connect/mutation.
  pgrust 0.4 planner rejects one combined multi-subquery health SELECT
  (gravity lower D2129); apply now uses two simple stats queries compatible
  with both native PG18.7 and pgrust 0.4 and fails closed with a clear
  diagnostic on stats query errors.
- **Live (arm64 Docker `postgres:18 --network none`):** native PG18.7
  target+source apply with wait 30s/require-healthy/max-lag 100MiB synced
  before return (rows=3 immediately, worker active, rel `r`, lag bounded),
  streamed id=4, idempotent rerun synced; disabled plan reported disabled
  and strict flag rejected exit 1; target CHECK constraint negative timed out
  after 2s exit 1 FAIL report (`status=timeout`, pending=1), then rerun after
  removing constraint skipped existing sub and waited to synced (rows copied).
  pgrust 0.4 target with native PG18.7 publisher: apply with wait/require/
  max-lag passed (synced waited_ms~1.1s, worker active, rel `r`, rows=3
  immediately, lag bounded), streamed id=4, idempotent rerun synced; no
  secret leak.
- Offline: `scripts/ops/test_apply_replication_plan.sh` **148 passed, 0
  failed** (was 102; option validation, dry-run/check no-IO, active/synced
  success, empty publication, inactive/tables/lag timeouts, disabled
  behavior, strict enabled=false rejection before connect, unsupported/
  malformed health catalogs, lag threshold/unavailable, idempotent rerun
  wait, legacy timeout=0, report fields/secret sweep); `bash -n`/`shellcheck`
  clean; doc-paths/script-lint/security-ratchet clean. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w224-apply-plan-health/`;
  details `docs/production/upgrade-live-results.md` W224. Remaining:
  publisher-side old subscription/slot cleanup/resync, TLS/DNS/production
  cutover, best-effort lag metric only (not publisher-side retained WAL,
  no long-running load/stress or continuous monitoring), large scale,
  x86_64/hosted CI; pgrust target fixture uses superuser subscription owner.

### W217 monitoring dashboards (2026-12-28)

- **W217 observability dashboard artifacts + static validator:** added
  `deploy/monitoring/dashboards/pgrust-overview.json` (Grafana
  `uid=pgrust-overview`, `schemaVersion` 39, 53 panel entries = 5 rows + 48
  stat/timeseries panels, 78 PromQL targets, 8 variables incl.
  `datasource`/`job`/`instance`/`node_job`/`node_instance`/`aux_job`/
  `aux_instance`/`mountpoint`; no secrets or hardcoded datasource uid),
  `deploy/monitoring/dashboards/dashboards-provisioning.yaml` (no
  credentials), and `deploy/monitoring/dashboards/README.md` (job-label
  assumptions, variables, metric/panel/alert mapping, provisioning/import
  steps, limits). Covers all 10 SQL contract metrics, all 29 native
  `pgrust_instance_aux_*` gauges, all 26 watcher textfile metrics, 2
  bridge-only timestamps, host `node_*`/`up`, and alert-matching thresholds.
  New stdlib validator `scripts/ops/test_monitoring_dashboards.py`
  (JSON/schema/layout/datasource/template/secret checks; parsed metric
  contracts from `alerts.yml`, `postgres_exporter.yml`/
  `metrics_queries.sql`, `instaux/src/metrics.rs`, `pgrust_aux_bridge.py`,
  `pgrust_metrics_watcher.py`; required coverage; optional `promtool check
  rules` with explicit SKIP when absent; `--self-test` 9/9 mutation rejects)
  plus `deploy/monitoring/tests/test_dashboards.py` (3 unittest cases;
  existing `deploy/monitoring/tests` discovery covers it). Validator run:
  PASS (`sql=10 native_aux=29 bridge_only=2 watcher=26 alert_exprs=39
  allowed=75`, `panels=53 targets=78 metrics=75`, `promtool: SKIP` —
  not installed locally; optional digest-pinned container `promtool check
  rules` SUCCESS: 78 rules found). Docs updated
  (`docs/runbooks/observability.md`, `deploy/monitoring/README.md`,
  `docs/production/observability-live-results.md`,
  `docs/production/{GOALS,README,verification-gaps}.md`); doc-paths,
  script-lint, security-ratchet pass; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w217-monitoring-dashboards/`.
  **Static validation only**: live Grafana server/datasource provisioning/
  render/screenshot, recording rules, optional `queries.sql` extension/
  memory-broker panels, multi-host/clean-host deployment, x86_64/hosted CI
  remain open. Main agent should wire
  `python3 scripts/ops/test_monitoring_dashboards.py` into
  `script-dry-runs` in `verify-all.sh` (not edited here).

### Item 6 follow-up W218 (2026-12-28)

- **W218 bundled psql `load_balance_hosts=random`:** `conninfo.rs` accepts
  libpq values `disable` (compiled default) and `random`, rejects invalid
  (including wrong case/explicit empty) with `invalid load_balance_hosts
  value: "<v>"`, and works via conninfo/URI/service/`PGLOADBALANCEHOSTS`
  (`disable`/`random` only). `main.rs` follows `connectOptions2`: seeds
  `pg_prng` from `pg_strong_random` (libpq-style time/PID/address fallback),
  shuffles whole host/hostaddr/port `HostTarget` slots once per connection
  attempt with libpq's inside-out Fisher-Yates shuffle, reuses that order for
  the `prefer-standby` second pass and password-prompt retries, preserves
  target_session_attrs failover, also shuffles resolved TCP address order,
  and reports actual active host/port in `\conninfo`/errors; zero new unsafe
  and only existing workspace crates `pg_prng`/`pg_strong_random` added.
- **Tests:** `cargo test --offline --locked -p psql` **137 unit + 118
  integration** pass (2 new unit tests seeded shuffle bijection/tuple
  pairing/determinism + disable host/hostaddr/port identity; conninfo
  validation/parse/URI/env-default assertions; 1 new integration test
  `load_balance_hosts_random_permutes_hosts_and_forms` covering disable
  identity, explicit/env/URI random distributions over 32 attempts each,
  hostaddr+host pairing, random+prefer-standby two-pass with/without standby,
  unreachable-host failover, and invalid/empty conninfo/env/URI pre-dial
  errors). fmt clean; clippy no new warnings in added code; security ratchet
  clean. Live Linux arm64 fast-profile bundled psql (SHA-256
  `4ba214976d71f0df502f06de9a45ae02323ae27ecb5ba46bbc3f748f20b619e3`) built
  in `w168-arm64-builder:rust1.96` in disposable `postgres:18 --network none`
  against two real PG18.7 clusters (read-write + read-only) compared with
  official psql: **24/24 PASS** (disable first-port 5 each; random
  conninfo 60/env 40/URI 40/hostaddr-list 30 each reaching both ports with
  no errors/stderr; target_session_attrs read-only/read-write 24 each always
  matching port; down-port failover 12 each; invalid bogus/case/empty
  conninfo+URI/env rc/stdout/stderr identical). Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w218-psql-load-random/`.
  Remaining: GSSAPI/SSPI/OAuth and pass-through SCRAM keys fail-closed; real
  streaming-standby live fixture, separate multi-A DNS live fixture,
  x86_64/release artifact and hosted CI not run.

## W223 Hearth memory observability (2026-12-28)

Added the safe read-only Hearth page-pool accounting surface and wired it into
`pgrust: memctx` and SQL: `pagepool::accounting()` / `PoolAccounting` (allocator
choice/env/hearth_default/pool_allocates/pool_on, `Stats`, present-sweep
resident bytes/age, idle-tail default/switch/active/counters/times, bounded
formatting); `pgrust: memctx` appends four bounded `memctx: pool ...` lines
(claimed/warm_free split/lazy_committed/in_use_total + all 16 tag rows/resident
+ idle-tail; pool off reports zeros/off) without changing existing lines;
`pgrust_memory_settings` adds `pool_idle_tail` (`PGRUST_POOL_IDLE_TAIL`) and
`pool_peak_release` (`PGRUST_POOL_PEAK_RELEASE`) rows; and
`scripts/memory-broker-views.sql` adds the optional read-only
`pgrust_memory_pool` view/function (OID 9082, kind/name/value/source/note rows)
also queried from `deploy/monitoring/queries.sql` §11. No `postgres_exporter`
metric or dashboard panel was added. Rust/SQL tests: `pagepool` lib accounting
format off/on + tag/env tests; `gravity_hosts` `c11_memory_settings` pool rows
and settings rows; `scripts/ops/test_memory_views.py` static SQL/view/Rust
contract checks. Docs updated (`connection-memory-analysis.md` recommendation 4
+ W223 follow-up, `docs/runbooks/observability.md`,
`deploy/monitoring/README.md`, `deploy/monitoring/queries.sql`,
`docs/production/{GOALS,README,verification-gaps}.md`); evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w223-hearth-memory-observability/`.
**Honest gaps:** ≤1 MB/conn target still unmet (~1.08–1.26 MB/conn W123/W128);
no per-connection live/stack reduction; `memctx` stack high-water and broker
`thread_stacks`/`allocator_retained` gaps remain; mimalloc fields remain
mimalloc-specific; no live Linux server run / live SQL view execution in W223.

### Item 6 follow-up W222 (2026-12-28)

- **W222 encrypted PITR cadence verification:** added
  `scripts/ops/pitr_encrypted_cadence.sh` wrapping W210 `wal_archive_crypt.sh`
  and W214 `basebackup_crypt.sh` (W219 `.pgrc` entries accepted in
  verify-only mode and counted as `wal_archive.pgrc_part_count`):
  `basebackup_crypt.sh verify` + `wal_archive_crypt.sh verify` fail closed;
  manifest `recorded_at_utc`/newest WAL `received_at_utc` age checks enforce
  `--max-age-seconds`/`--max-rpo-seconds`; separate `--offsite-dir`
  (basebackup) and `--wal-offsite-dir` offsites (layouts cannot share a root)
  support `--offsite-immutable`; full drill decrypts via
  `basebackup_crypt.sh restore` into a disposable native PostgreSQL 18 target
  whose `restore_command` script invokes `wal_archive_crypt.sh fetch`,
  verifies table/row/checksum/SQL and `--expect-timeline`, measures wall-clock
  RTO/recovery seconds, enforces `--max-rto-seconds`, cleans up auto work
  dirs/servers, and writes atomic mode-0600 JSON/Markdown reports
  (`pgrust-encrypted-pitr-cadence-report-v1`) plus append-only fsynced JSONL
  history (`pgrust-encrypted-pitr-cadence-history-v1`, preexisting lines
  preserved). `--check`/`--dry-run`/`--verify-only` avoid restore/writes as
  documented; passphrase value never enters argv/logs/reports/history.
  Added `deploy/backup/pgrust-pitr-encrypted-verify.service` + `.timer`
  (`OnCalendar=*-*-* 04:10:00`, `Persistent=true`, hardened unit) and
  `PITR_ENCRYPTED_*` env knobs in `deploy/backup/pgrust-backup.env.example`;
  docs in `docs/runbooks/backup-restore-pitr.md` §5.1.3,
  `docs/production/pitr-pgrust-live-results.md` W222,
  `docs/production/{GOALS,README,verification-gaps}.md`.
- **Tests/live:** `scripts/ops/test_pitr_encrypted_cadence.sh` **209 passed,
  0 failed** (bash 3.2/bash -n + shellcheck 0.12.0 clean; stub
  basebackup/wal/psql/postgres, static unit/env markers, secret sweep).
  Disposable `postgres:18 --network none` non-root arm64 live run (PostgreSQL
  18.7, OpenSSL 3.5.10): native PG18 source with encrypted WAL archive +
  immutable WAL offsite + encrypted basebackup (24,657,952 B local/offsite
  0444) + immutable basebackup offsite; 5 encrypted WAL entries (4 segments +
  `.backup`); verify-only PASS (age 8s/RPO 3s); full T1/T2 PITR PASS (timeline
  2, markers `before_backup`/`before_target` at T1; `after_target` added at
  T2; `post_target`/`post_switch` excluded; items=20; RTO 2s each, recovery
  1s each); history 6 lines (3 PASS/3 FAIL); 10 fail-closed negative invocations
  (wrong passphrase, corrupt/missing/tampered basebackup and WAL
  objects/manifests, missing marker, stale age/RPO, timeout recovery via
  fetch-hang shim), disposable work dirs/servers cleaned, secret sweep PASS;
  `systemd-analyze verify --man=false` PASS in container (units not
  installed/enabled/fired). Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w222-encrypted-pitr-cadence/`.
- **Remaining gaps:** native PostgreSQL 18 encrypted path only; full
  pgrust-source encrypted PITR cadence remains gated/experimental (pgrust
  beta, `.pgrc` verify-only compatibility only); passphrase-only
  AES-256-CBC/PBKDF2 (no AEAD/MAC, KMS/HSM hook or automatic key rotation),
  separate local 0444/append-only offsites are not cloud WORM/remote transport;
  reports/history local files; timer firing not exercised on a systemd host;
  no x86_64/hosted CI/scale RTO-RPO SLA; existing
  `pitr_drill.sh`/`pitr_cadence.sh`/`backup_cadence.sh` unchanged.

## W229 Hearth memory-pool metrics + dashboard (2026-12-28)

Added production observability for the W223 Hearth page-pool SQL accounting
without Rust behavior changes: `deploy/monitoring/postgres_exporter.yml` and
`metrics_queries.sql` now export 26 diagnostic `pgrust_memory_pool_*` gauges
from the optional `pgrust_memory_pool` view (pool bytes/flags, warm split by
`part`, in-use bytes by `tag`, idle-tail active/counters/times, resident
bytes/age via non-NULL-guarded query, allocator info label; 10 existing
alert-contract SQL metrics preserved, no new alert rule/threshold);
`deploy/monitoring/dashboards/pgrust-overview.json` adds a Hearth memory-pool
row (10 panels, ids 55-64; dashboard now 64 entries / 6 rows / 58 panels / 105
targets / 101 metrics) with interpretation notes; `scripts/ops/test_monitoring_dashboards.py` covers 36 SQL (10 alert + 26 diagnostic),
requires `pgrust_memory_pool` in queries.sql/exporter YAML, and has a 10th
self-test mutation; `deploy/monitoring/tests/test_dashboards.py` asserts the new
counts/coverage/mirror; `deploy/monitoring/queries.sql`/READMEs,
`docs/runbooks/observability.md`, connection-memory-analysis, and W229 live
results updated. Validation: dashboard validator PASS (`contract sql=36
allowed=101`, `panels=64 targets=105 metrics=101`), self-test 10/0, unittest
discovery 16 OK, offline live-drill self-test 13/13, `test_memory_views.py`
89 checks OK, cached digest-pinned `promtool check rules` on 105 generated
dashboard expressions `SUCCESS: 105 rules found`, native PostgreSQL 18
disposable SQL smoke over the five extracted queries with a mock W223-shaped
table (pool-on/off fixtures, resident NULL absence) `SQL_SMOKE_ON_OK`/
`SQL_SMOKE_OFF_OK`, doc-paths/script-lint/security-ratchet PASS. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w229-memory-pool-metrics/`.
**Honest gaps:** static validation only (no live `postgres_exporter`/
Prometheus/Grafana scrape or render, no live SQL view execution); view is
optional and must be applied by superuser; pool metrics are diagnostic (no
alert rule); no ≤1 MB/conn reduction (~1.08–1.26 MB/conn W123/W128 unchanged),
no per-connection live/stack reduction; mimalloc-specific fields remain
limited (Hearth fields zero/off under mimalloc); multi-host/clean-host/x86_64/
hosted CI remain open.

### Item 6 follow-up W226 (2026-12-28)

- **W226 encrypt-then-MAC authentication for passphrase/KMS-envelope backups,
  WAL archive, and basebackups:** added shared streaming helper
  `scripts/ops/hmac_sha256_file.pl` (Perl core `Digest::SHA`, key read from
  file only, 1 MiB chunks, constant-time `--check`). Construction:
  `mac_key = HMAC-SHA256(key=passphrase first line or raw 32-byte KMS-envelope
  DEK, msg="pgrust-encrypt-then-mac-v1")`; tag =
  `HMAC-SHA256(mac_key, "pgrust-etm-v2" || NUL || uint64_be(len(context)) ||
  context || ciphertext_bytes)`, where `context` is all canonical metadata/
  manifest content except `mac_alg`/`ciphertext_mac` fields. Thus ciphertext,
  sha256/bytes, encryption/KDF fields, key_id, wrapped_dek, and other
  authenticated metadata are covered together. `backup_logical.sh` writes
  `mac_alg=hmac-sha256`/`ciphertext_mac` into `.meta` and
  `pgrust-immutable-offsite-manifest-v2`; `restore_drill.sh`,
  `backup_cadence.sh`, `--offsite-verify-immutable` (now requiring
  `--passphrase-file` or `--kms-unwrap-command`) and
  `rekey_backup_envelope.sh` (recomputes MAC after rewrap) verify it.
  `wal_archive_crypt.sh` upgrades manifests to
  `pgrust-wal-archive-manifest-v2`/`pgrust-wal-archive-immutable-manifest-v2`
  (12/10 fields including MAC); `basebackup_crypt.sh` upgrades to
  `pgrust-basebackup-manifest-v2`/`pgrust-basebackup-immutable-manifest-v2`
  (13/10 fields including MAC); push/backup compute MAC before publication,
  fetch/restore/verify/offsite checks recompute constant-time with
  `--passphrase-file`, and tampered MAC/metadata/ciphertext fails closed.
  `pitr_encrypted_cadence.sh` passes `--passphrase-file` to W210/W214 verify
  and reports `encryption.mac_alg=hmac-sha256`, `authenticated=true`,
  `mac_scope`, and JSONL `mac`. Legacy encrypted `.meta` without MAC and v1
  manifests are refused (no silent unauthenticated path). Passphrase/key value
  never appears in argv/logs/meta/report.
- **Offline tests:** `test_backup_encryption.sh` 45, `test_backup_immutable_kms.sh`
  73, `test_wal_archive_crypt.sh` 146, `test_basebackup_crypt.sh` 267,
  `test_pitr_encrypted_cadence.sh` 209, `test_backup_cadence.sh` 50 — all 0
  failed; added ciphertext-flip-with-updated-sha, stored-MAC, manifest
  sha256/key_id/encryption/metadata, legacy-v1/missing-MAC, wrong-passphrase
  and KMS immutable verify tamper negatives.
- **Live validation:** disposable `postgres:18 --network none --user postgres`
  arm64 run (PostgreSQL 18.7, OpenSSL 3.5.10, Perl 5.40.1 with core
  `Digest::SHA`): encrypted logical backup + immutable 0444 offsite +
  `--offsite-verify-immutable` + `restore_drill.sh` (`RESTORE_DRILL_OK`) PASS;
  encrypted WAL archive 6 entries (5 segments + `.backup`) local/offsite
  immutable verify PASS and fetch SHA-256 match; encrypted basebackup
  (32,604,192 B ciphertext) verify + restore + explicit `pg_verifybackup` PASS;
  encrypted PITR via W210 fetch recovered T1 markers
  `before_backup,before_target` (excluded `after_target`), promoted timeline 2;
  `pitr_encrypted_cadence.sh --verify-only` PASS with MAC report/history and
  tampered-MAC FAIL; 24 fail-closed negatives (logical 7, WAL 8, basebackup 8,
  cadence 1) all rc1 with target/partial paths absent; secret sweep PASS
  (evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w226-authenticated-encryption/`).
- **Honest limits:** still AES-256-CBC + PBKDF2-HMAC-SHA256 with
  encrypt-then-MAC HMAC-SHA256 atop it, not AEAD/GCM; MAC key derives from the
  same passphrase file (or KMS-envelope DEK), no separate KMS/HSM MAC key,
  no automatic key rotation; local 0444/append-only offsite is not cloud
  WORM/remote transport; W203/W210/W214 gaps (globals, tablespace symlink
  layouts, retention/scheduling/transport/monitoring operator-managed,
  native-PG18-only cadence) unchanged; pre-W226 encrypted artifacts/v1
  manifests fail closed and need re-creation or explicit external handling;
  scripts/docs only, no pgrust Rust change.


### Item 6 follow-up W227 (2026-12-28)

- **W227 gated experimental pgrust-source encrypted PITR cadence:** extended
  `scripts/ops/pitr_encrypted_cadence.sh` (`--mode native|pgrust`, default
  native unchanged; explicit `--mode native` allowed). `--mode pgrust` is
  explicitly gated: exits **3** without `--experimental-pgrust-pitr`, requires
  `--pgrust-bin DIR` (pgrust `postgres`/`psql` report pgrust + PG18-compatible,
  share `postgres.bki`/`timezone` or `--pgrust-sharedir`/`PGRUST_PGSHAREDIR`,
  pgrust/official PG18 `pg_checksums`) while official PG18 `pg_verifybackup`
  remains required for `basebackup_crypt.sh`; gate/pgrust flags rejected with
  native mode. W219/W210 `.pgrc` archive parts are structurally validated and
  counted (`wal_archive.pgrc_part_count`/`pgrc_part_bytes`/`pgrc_part_files`,
  `pgrust.pgrc_archive_parts`/bytes/expected/ok, malformed names fail closed,
  optional `--expect-pgrc-archive-parts N`). Full drill restores via
  `basebackup_crypt.sh restore`, recovers through a disposable pgrust target
  (`restore_command` invoking `wal_archive_crypt.sh fetch`,
  `PGRUST_PGSHAREDIR`/`PGRUST_TZDIR`, time/LSN targets), checks pgrust
  identity/`pgrcolumnar`/markers/rows/table checksums/`--verify-sql`/timeline,
  then runs stopped `pg_checksums -D <pgdata> --check` before cleanup. Reports
  and append-only history carry `experimental=true`,
  `production_supported=false`, `scope=experimental-pgrust-source-encrypted-pitr-cadence`,
  `source_flavor=pgrust`, `target_flavor=pgrust`, `gate` and `pgrust` objects;
  native fields stay `experimental=false`/`production_supported=true` with
  additive fields only. `--verify-only`/`--check` work for gated pgrust inputs.
  Updated deploy service/timer/env comments (explicit `PITR_ENCRYPTED_ARGS`
  opt-in; experimental/gated note), `docs/runbooks/backup-restore-pitr.md`
  §5.1.3/tool table, `docs/production/pitr-pgrust-live-results.md` W227,
  `docs/production/{GOALS,README,verification-gaps}.md`.
- **Tests/live:** `scripts/ops/test_pitr_encrypted_cadence.sh` **300 passed,
  0 failed** after merging W226/W228 (209 native cases preserved + W226 MAC and
  W228 TLS-env cases + gate/artifact/dry-run/verify-only/
  report/history/`.pgrc`/full pgrust stub drill/checksum/LSN/negative/static
  cases; bash -n + shellcheck 0.12.0 clean). Disposable
  `postgres:18 --network none --user postgres` arm64 (W199 pgrust 0.4-beta
  artifact, official PG18.7 tools, OpenSSL 3.5.10) pgrust source live:
  by-reference columnar settings, shared passphrase, encrypted
  `archive_command` + encrypted basebackup (24,852,512 B local/offsite 0444),
  27 encrypted WAL entries (4 segments + 1 `.backup` + 22 `.pgrc`); verify-only
  PASS (age 12s/RPO 4s); T1/T2 pgrust-target PITR PASS (markers
  before_backup/before_target at T1; after_target added at T2; pgrcolumnar
  events 4000/5000 checksum match; items=20; timeline 2; stopped pgrust
  `pg_checksums --check` PASS; RTO 2s/2s); reports/markdown/history 0600,
  history 10 lines (3 PASS/7 FAIL); no-gate exit 3 + wrong passphrase/
  corrupt/missing/tampered basebackup/tampered WAL manifest/missing marker/
  timeout negatives fail closed with cleanup; secret sweep PASS; no plaintext
  basebackup/workdir. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w227-pgrust-encrypted-cadence/`; merged W226+W227 live rerun on arm64 `postgres:18 --network none` (scripts mounted from merged main, W199 artifact, 24,852,512 B encrypted basebackup, 27 encrypted WAL entries incl. 22 `.pgrc`, verify-only PASS, T1/T2 PASS, 7 fail-closed negatives incl. wrong-passphrase MAC refusal, secret sweep) at `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w227-pgrust-encrypted-cadence/merged-w226-mac/`.
- **Remaining gaps:** small-scale arm64 single-container experimental evidence
  only (`production_supported=false`, pgrust remains beta; native PostgreSQL
  18 remains the production PITR path); passphrase-only AES-256-CBC/PBKDF2
  with W226 encrypt-then-MAC HMAC-SHA256 over ciphertext + authenticated
  manifest fields (no AEAD/GCM, no separate KMS/HSM MAC key/hook, no automatic
  key rotation; shared basebackup+WAL passphrase); local 0444/append-only
  offsites are not cloud
  WORM/remote transport; reports/history local files; timer not installed/
  fired on a systemd host; no x86_64/hosted CI/large-scale RTO-RPO SLA or
  promoted-target `--wal-dir` checksum binding; existing
  `pitr_drill.sh`/`pitr_cadence.sh`/`backup_cadence.sh` unchanged; no pgrust
  Rust change.

## W231 Hearth memory observability + W229 metrics: live validation (2026-12-28)

Closed the W223/W229 live-validation gap with a fresh Linux arm64 fast-profile
artifact built from current main `adece599da` in `w168-arm64-builder:rust1.96`
(`postgres` SHA-256 `d92fb1bb...`; isolated cloned caches, no host `~/.cargo`;
build 113 s). Disposable `postgres:18 --network none --user postgres` live run:
superuser-applied `scripts/memory-broker-views.sql`; `pgrust: memctx` preserves
existing lines and adds four bounded `memctx: pool ...` lines (hearth, pool on,
coherent claimed/warm/in-use/resident/idle-tail; non-superuser rejected);
`pgrust_memory_pool` view/function returns 50 rows across 6 kinds and
`pgrust_memory_settings` 163 rows including `pool_idle_tail`/`pool_peak_release`;
view/function grant-execute semantics verified; pool stats moved coherently
under small workload plus concurrent sessions; all five W229 queries from
`deploy/monitoring/metrics_queries.sql` ran with expected shapes as superuser
and least-privilege role; real cached `postgres_exporter` 0.21.1 scraped
`pg_up 1`, load-error 0 and all 26 `pgrust_memory_pool_*` names / 48 series
(plus existing SQL alert metrics); `PGRUST_ALLOCATOR=mimalloc` leg confirmed
zeros/off and SQL NULL resident -> 0 rows. Validation 716/716 checks PASS.
Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w231-live-memory-observability/`.
**Remaining gaps:** single local arm64 Docker host/fast-profile instance, no
live Prometheus/Grafana render in W231, no x86_64/clean-host/multi-host/hosted
CI; optional view requires superuser apply; pool metrics diagnostic (no alert
rule); mimalloc Hearth fields zero/off; exporter default `wal` collector
`pg_ls_waldir` permission denial and promtool naming-style lints remain
(pre-existing/unrelated); observability only — **≤1 MB/conn still unmet**
(W123/W128 ~1.08–1.26 MB/conn), no per-connection live/stack reduction.

### Item 6 follow-up W233 (2026-12-28)

- **Post-cutover replication plan cleanup:** new standalone
  `scripts/ops/cleanup_replication_plan.sh` consumes the W191/W202/W224
  `pgrust-migration-replication-plan-v1` plan; explicit `--drop-slots`,
  `--drop-subscriptions`, or `--mode slots|subscriptions|all` plus `--apply`
  and `--confirm-cutover` required for destructive behavior (no-`--apply`
  default and `--dry-run` only print SQL; `--check` validates only; no
  connection/mutation/files). Preflights all selected objects before the first
  mutation: target subscriptions must match plan owner/slotname/publications/
  binary/stream (enabled may be true/false; enabled idle disabled before DROP;
  missing target DB fails closed), source slot candidates = plan slots plus
  subscription `slotname`s deduped, missing objects skip idempotently. Refuses
  active subscription workers, active DB transactions, active publisher slots/
  wal senders (no termination); `--wait-timeout 0-86400` polls bounded at 0.2s
  and fails closed on timeout with last state; runtime temporary or
  metadata-mismatched slots refused. `--mode all` drops subscriptions first,
  rechecks/re-skips publisher slots auto-dropped by `DROP SUBSCRIPTION`,
  verifies selected objects are gone. `--report-json` atomic mode 0600 with
  status/counts/per-object outcomes/redacted errors (no secrets/conninfo);
  `psql -w`, passwords rejected in argv, libpq env/`PGPASSFILE`/
  `PGSSLMODE=verify-full`/`PGSSLROOTCERT` TLS passed through for source and
  target. Does not resync subscribers or drop publications/target slots/WAL
  archives/old dirs or perform cutover.
- **Live (arm64 Docker `postgres:18 --network none`, native PG18.7 TLS/SCRAM
  source+target):** apply via `apply_replication_plan.sh --wait-sync-timeout
  30 --require-worker-healthy` (target slots+subscription synced rows=3,
  streamed id=4, server TLSv1.3+SCRAM); cleanup check/dry-run PASS no
  mutation/secret; no-confirm, active subscription, active publisher slot,
  bounded `--wait-timeout 1` (elapsed=1s), wrong CA/wrong password/
  `PGSSLMODE=disable`/source wrong CA all exit 1 FAIL reports no mutation/
  no termination; simulated cutover (`ALTER SUBSCRIPTION ... DISABLE`, worker
  pids=0, slot inactive); cleanup `--mode all --apply --confirm-cutover
  --wait-timeout 30` PASS (subscription dropped and auto-dropped its publisher
  slot, 2 plan slots dropped, derived slot recheck skipped, target
  subscriptions=0/source slots=0/rows=4 retained); idempotent rerun PASS
  dropped=0 skipped=4; secret sweep clean. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w233-replication-plan-cleanup/`;
  details `docs/production/upgrade-live-results.md` W233.
- **Tests/gates:** `scripts/ops/test_cleanup_replication_plan.sh` **134 passed,
  0 failed** (help/usage, destructive guards, strict plan validation/injection,
  check/dry-run no connection/files, stateful stub subscription/slot cleanup,
  idempotency, auto-drop recheck, active/timeout/mismatch/query/failure paths
  with redacted reports, report path mode 0600, source/target psql argv and
  TLS env pass-through, secret sweep); `bash -n`/`shellcheck`, doc-paths/
  script-lint/security-ratchet clean. `verify-all.sh` was not edited, so the
  new test is not wired into `script-dry-runs` in this worktree.
- **Remaining:** small single-container loopback fixture only; explicit
  operator cutover guard required (no promotion verification); no automatic
  resync, publication/target-slot/WAL retention/archive cleanup or backend
  termination; pgrust-target cleanup not separately live-run; DROP
  SUBSCRIPTION relies on target catalog conninfo reaching old publisher for
  auto slot drop (followed by source slot cleanup/recheck); no multi-host/DNS/
  service switch/production certification, large scale, x86_64 or hosted CI.

### Item 6 follow-up W240 (2026-12-28)

- **Closed W233 follow-up (pgrust-target cleanup live validation; no cleanup
  script change):** `cleanup_replication_plan.sh` validated against a pgrust
  0.4 TLS/SCRAM target + native PG18.7 TLS/SCRAM publisher in one disposable
  arm64 `postgres:18 --network none --user postgres` container: pgrust
  supports all required `pg_subscription`/`pg_stat_subscription`/
  `pg_stat_activity` queries and `ALTER SUBSCRIPTION DISABLE`/`DROP
  SUBSCRIPTION` auto-slot drop (no script bug exposed). Flow: apply
  `--wait-sync-timeout 90 --require-worker-healthy --max-lag-bytes
  104857600` PASS synced/healthy rows=3 + streamed id=4 + idempotent apply
  rerun; cleanup check/dry-run no mutation/secret; no-confirm, active pgrust
  subscription worker, active publisher slot, bounded 1s wait timeout, wrong
  CA, wrong password, `sslmode=disable`, source wrong CA all exit 1 FAIL
  reports no mutation/termination; simulated cutover (publisher writes frozen
  + pgrust subscription disabled, worker pids=0/slot inactive); cleanup
  `--mode all --apply --confirm-cutover --wait-timeout 30` PASS (subscription
  dropped, publisher slot auto-dropped and recheck skipped, 2 plan slots
  dropped, target subscriptions=0/publisher slots=0/rows=4 retained);
  idempotent rerun dropped=0 skipped=4 PASS; secret sweep clean. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w240-pgrust-target-cleanup/`;
  details `docs/production/upgrade-live-results.md` W240.
- **Tests/gates:** added 2 offline regression cases (PG18/pgrust
  `substream` char `'p'`; disabled post-cutover pgrust target auto-drop + TLS
  env/argv both sides) -> `scripts/ops/test_cleanup_replication_plan.sh`
  **136 passed, 0 failed** host+container; `bash -n`/`shellcheck`,
  doc-paths/script-lint/security-ratchet clean; `verify-all.sh` not edited
  (not wired into `script-dry-runs` in this worktree).
- **Remaining:** single-container loopback small fixture only; explicit
  operator `--confirm-cutover` guard required; no automatic resync/new
  subscriptions, publication/target-side slot/WAL retention/archive/old data
  dir cleanup or backend termination; pgrust beta; no multi-host/DNS/
  production cutover/large scale/x86_64/hosted CI; W199 bundled pgrust `psql`
  lacks client TLS so official PG18 `psql` used over TLS.

### Item 6 follow-up W232 (2026-12-28)

- **W232 pgrust TLS/SCRAM follow-ups:** closed the W228 follow-up gaps with
  live loopback validation and no script behavior changes: `apply_replication_plan.sh`
  targeting a pgrust 0.4 TLS/SCRAM target with the pgrust subscription/outbound
  apply worker connecting over TLSv1.3 + SCRAM to a native PG18.7 TLS/SCRAM
  publisher (2 slots + subscription synced with wait/health/lag, streamed row,
  idempotent rerun, 6 fail-closed TLS negatives, no mutation/secret, pgrust
  target server log redacted caveat), and pgrust 0.4 TLS/SCRAM source encrypted
  basebackup/WAL + gated experimental PITR cadence (`pitr_encrypted_cadence.sh
  --mode pgrust --experimental-pgrust-pitr`: no-gate rc3, verify-only + T1/T2
  PASS with inherited libpq TLS env, W226 MAC manifests, 27 encrypted WAL
  entries incl. 22 `.pgrc`, wrong-CA/wrong-password/`sslmode=disable` and
  wrong-passphrase fail-closed, reports/history 0600 `experimental=true`/
  `production_supported=false`). Offline tests updated: `test_apply_replication_plan.sh`
  **151**, `test_basebackup_crypt.sh` **278**, `test_pitr_encrypted_cadence.sh`
  **304**, `test_wal_archive_crypt.sh` 146 unchanged; bash -n/shellcheck/
  doc-paths/script-lint/security-ratchet PASS. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w232-pgrust-tls-followup/`;
  docs `upgrade.md`, `upgrade-live-results.md`, `backup-restore-pitr.md`,
  `pitr-pgrust-live-results.md`, `{GOALS,README,verification-gaps}.md`.
  Remaining: single-container loopback small fixtures only; temporary
  migration/cutover/restore targets remain private Unix-socket trust auth;
  pgrust beta/gated PITR `production_supported=false`; no multi-host/DNS/
  service switch/cutover certification/large scale/x86_64/hosted CI/external
  PKI/CRL/mTLS/cert rotation; passphrase-only AES-CBC/PBKDF2 + W226
  HMAC-SHA256 (no AEAD/KMS/cloud WORM); timer not fired.


### Item 6 follow-up W230 (2026-12-28)

- **W230 independent MAC key separation / KMS MAC-key hook:** added shared
  `scripts/ops/mac_key_lib.sh` and extended `scripts/ops/hmac_sha256_file.pl`
  with `--mac-key-file` raw key validation (regular non-symlink, >=32 bytes
  <=1 MiB, owner-only mode; 0644/empty/short/symlink refused) and a
  domain-separated v3 construction (`mac_key = HMAC-SHA256(independent key,
  "pgrust-encrypt-then-mac-key-v2")`, tag over `"pgrust-etm-v3" || NUL ||
  uint64_be(len(context)) || context || ciphertext`); derived W226 v2 path is
  unchanged when no separate key is configured. CLI/env: `--mac-key-file FILE`,
  `--mac-kms-unwrap-command CMD` (+ optional `--mac-kms-envelope-file FILE`,
  env `MAC_KEY_ID`, optional envelope on stdin, raw key on stdout captured only
  to a private 0600 temp file, stderr suppressed), `--mac-key-id ID` (or
  non-secret `sha256:<16hex>` fingerprint) threaded through
  `backup_logical.sh`, `restore_drill.sh`, `rekey_backup_envelope.sh` (preserve/
  recompute MAC; `--new-mac-key-file`/`--new-mac-key-id` rotation for existing
  independent keys, derived->independent conversion refused), `backup_cadence.sh`,
  `wal_archive_crypt.sh`, `basebackup_crypt.sh`, and
  `pitr_encrypted_cadence.sh`; key material never enters argv/logs/meta/report.
- **Schema/compatibility:** logical `.meta` records authenticated
  `mac_key_source=derived|independent`, `mac_key_id=none|<id>` (historical W226
  meta without fields interpreted as derived/none); independent WAL/basebackup/
  logical immutable manifests use explicit v3 formats with appended key
  source/id columns and v3 MAC context includes them, while derived v2 manifests
  stay byte/field-compatible. Missing/wrong key, tampered key_source/key_id,
  tampered ciphertext/metadata/MAC, and v2/v3 key-source mismatch fail closed;
  v2 manifest directories refuse independent appends. `pitr_encrypted_cadence.sh`
  parses v2/v3 and reports `encryption.mac_key_source`/`mac_key_id`/
  `authenticated`/`mac_alg` and JSONL fields; deploy env example documents
  `PITR_ENCRYPTED_MAC_*` pointers.
- **Tests/live:** offline suites `test_backup_encryption.sh` 70,
  `test_backup_immutable_kms.sh` 89, `test_wal_archive_crypt.sh` 175,
  `test_basebackup_crypt.sh` 308 merged, `test_pitr_encrypted_cadence.sh` 323 merged,
  `test_backup_cadence.sh` 61 — all 0 failed (`perl -c`, `bash -n`,
  `shellcheck` clean). Disposable `postgres:18 --network none --user postgres`
  arm64 live (PostgreSQL 18.7, OpenSSL 3.5.10, Perl 5.40.1) validated logical
  backup/restore/immutable verify + KMS MAC-unwrap hook, WAL push/fetch/verify
  + immutable v3 offsite, basebackup verify/restore + `pg_verifybackup`,
  `pitr_encrypted_cadence.sh --verify-only` report/Markdown/history MAC fields,
  20 fail-closed negatives (missing/wrong MAC key, tampered source/id/
  ciphertext/metadata/manifest/MAC, target absent on failed restore, cadence
  wrong-key FAIL report), and secret sweep PASS; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w230-separate-mac-key/`.
- **Honest limits:** still AES-256-CBC/PBKDF2-HMAC-SHA256 with
  encrypt-then-MAC HMAC-SHA256 (no AEAD/GCM); independent MAC key/KMS hook is
  operator-supplied (no built-in external KMS/HSM/cloud client); no automatic
  key rotation (manual key-file swap / rekey rotation only); local 0444/
  append-only offsite is not cloud object-lock/WORM or remote transport;
  W203/W210/W214/W222/W226/W227 gaps (globals, tablespace layouts, native-PG18
  cadence, timer firing, retention/transport scheduling) unchanged; no pgrust
  Rust change.

## W234 live Prometheus scrape, PromQL + Grafana validation (2026-12-28)

Closed the W229/W231 live observability gap on one local arm64 Docker host
using the fresh W231 pgrust artifact (`postgres` SHA-256 `d92fb1bb...`) in a
disposable private bridge: real `postgres_exporter` 0.21.1 with the repo
`deploy/monitoring/postgres_exporter.yml` emitted `pg_up 1`, load-error 0,
all 26 `pgrust_memory_pool_*` names / 48 series with nonzero pool values and
the 8 present alert SQL metrics; real Prometheus 3.17.0 scraped `pgrust`+`node`
targets, loaded all 39 repo alert rules (names match YAML, 0 firing on healthy
baseline, Alertmanager active); all 105 dashboard target expressions (101
metric tokens) and 39 alert expressions validated via Prometheus API with 0
parse/type errors (41 dashboard targets non-empty, 64 legitimately empty:
aux/watcher not deployed, no standby, no systemd, no TLS/backup reports);
freshly pulled Grafana 13.4.1 provisioned Prometheus datasource +
`pgrust-overview` (64 panels, 105 targets matching repo), 7/7 live datasource
queries passed; image render SKIP (no renderer plugin). No defect found/no
code changes. Offline gates self-test 10/0, validator PASS, unittest 16,
memory-views 89, drill 13/13, doc-paths/script-lint/security-ratchet PASS.
Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w234-live-prometheus-metrics/`.
**Remaining gaps:** single local arm64 Docker host/one server; no Grafana
image render/browser UI (API/query only); no Alertmanager notification
delivery retest; node_exporter container has no systemd; aux/watcher and
standby fixtures not deployed; optional view requires superuser apply; pool
gauges diagnostic (no alert rule); no multi-host/clean-host/x86_64/hosted CI;
exporter default `wal` collector denial and promtool style lints remain;
observability only — **≤1 MB/conn still unmet** (W123/W128 ~1.08–1.26
MB/conn), no per-connection live/stack reduction.

### Item 6 follow-up W236 (2026-12-28)

- **W236 local encrypted backup/store retention:** added
  `scripts/ops/prune_backup_stores.sh` and
  `scripts/ops/test_prune_backup_stores.sh` for local mutable encrypted
  basebackup (`basebackup_crypt.sh` v2/v3) and WAL archive
  (`wal_archive_crypt.sh` v2/v3) stores. Report-only default/`--check`/
  `--dry-run`; destructive `--apply` requires `--confirm-retention`; strict
  manifest/schema/field parsing and ciphertext SHA-256/byte integrity for all
  entries before any mutation; basebackup `--keep-last`/`--max-age-seconds`/
  protected labels; WAL restore-window boundary from oldest retained
  basebackup minus safety margin (default 3600) with `--wal-protect-since-time`
  expansion, `*.history` + newest `*.backup` + kept-segment `*.pgrc`
  protection, and fail-closed refusal to prune all WAL; quarantine-rename
  apply under the same store root with atomic WAL manifest rewrite and
  rollback before commit; immutable/offsite (`immutable-manifest.tsv`,
  0444/read-only, `--offsite-dir`) refused/untouched; atomic 0600 JSON report
  (`pgrust-backup-store-prune-report-v1`). Offline tests **121 passed, 0
  failed** (host + disposable container; `bash -n`/shellcheck clean);
  arm64 `postgres:18 --network none` live validated 3 real encrypted
  basebackups + 10 real encrypted WAL entries + immutable offsite copies
  (prune b1 + 4 old WAL, retained verify, retained b2 restore + PITR via
  pruned archive timeline 2, kept-WAL fetch hash, offsite immutable hash
  unchanged, tampered basebackup/WAL object/manifest + offsite/WAL-only
  negatives fail closed, secret sweep PASS; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w236-backup-retention/`).
  Limits: local mutable stores only; immutable offsite/WORM/remote transport
  and cloud lifecycle remain operator-managed; no MAC HMAC verification
  without key material (structural + ciphertext check only; run crypt verify
  tools separately); no automatic schedule/timer firing; no logical dump
  pruning; single-host arm64 live; prior gaps unchanged.

### Item 6 follow-up W235 (2026-12-28)

- **W235 real systemd PID1 encrypted PITR timer live-fire:** fixed a noexec-`/tmp` `restore_command` bug (`pitr_encrypted_cadence.sh` now invokes `restore_wal.sh` via `/bin/sh`; `test_pitr_encrypted_cadence.sh` 325/325) and fired the installed repo service/timer under real systemd 257 PID1 in a disposable privileged arm64 `postgres:18` container (native PG18.7 fixture with encrypted WAL/basebackup + local immutable 0444 offsites, ephemeral passphrase never logged; container-only rapid-fire timer drop-in, static `OnCalendar=*-*-* 04:10:00`/`Persistent=true` unchanged): timer-triggered PASS #1 (report/history 0600, full drill, timeline 2, RTO 1s/recovery 1s, age 11s/RPO 3s) + auto rerun PASS #2 + manual start PASS #3; wrong-passphrase and corrupt-basebackup timer runs failed closed exit 1 with FAIL report/history, timer stayed active/rescheduled (auto retry #5), no fixture mutation/secret leak; gated pgrust-source env (`--mode pgrust --experimental-pgrust-pitr --pgrust-bin ...`, W199 pgrust 0.4, 22 `.pgrc` parts, events=4000) also fired PASS #1/#2 (`experimental=true`, `production_supported=false`, RTO 4s/recovery 2s); evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w235-systemd-pitr-timer/`; limits: disposable privileged container/systemd not real host/VM, rapid-fire drop-in only in container, single-host arm64, no x86_64/hosted CI; passphrase-only AES-CBC/PBKDF2+W226 MAC no AEAD/KMS/cloud WORM; pgrust beta/gated experimental `production_supported=false`, native PG18 remains production.
  Details `docs/production/pitr-pgrust-live-results.md` W235; runbook §5.1.3.

## W237 memory accounting gaps: stacks + allocator retained (2026-12-28)

- **Closed (code + live small-container evidence):** `memctx` stack census
  fixed (typed `Vec<u8>` mincore tag vector — pre-existing `i32` inference bug
  — and isolated pinned low page excluded from `high_water_kb`, reporting
  `pin_excluded_kb`; live `region_kb=368188 resident_kb=192 high_water_kb=192
  pin_excluded_kb=4`, was `high_water_kb=368188`); process-wide
  `thread_stacks` measured from Linux `/proc/self/smaps`
  (`pagegive::thread_stacks()`: main+pthread mapped/resident/main/largest/
  locked) in `memctx: stacks`, `pgrust_memory_pool` kind `stack` (8 rows) and
  `pgrust_memory_reconcile` term `thread_stacks` (now resident Rss, was NULL;
  + mapped/info rows); `allocator_retained` defined as
  `max(0, allocator_resident - live + not_resident_heap)` with
  `live_source=allocator_count|accounts_door1`, Hearth
  `pool_present_free` lower bound, mimalloc `allocarena` committed-slice
  fallback when VMA naming unavailable, and full inputs/source in
  `memctx: allocator_retained` and `pgrust_memory_pool` kind `retained`
  (14 rows; `pgrust_memory_pool` 50→72 rows/6→8 kinds; no OUT-column change,
  no exporter/dashboard change; W229 SQL queries unchanged). Rust tests
  updated/added; memory-views contract 103 checks; security-ratchet clean.
- **Live:** fresh Linux aarch64 fast-profile artifact `postgres` SHA-256
  `a7010bd7...` (isolated caches, W231 method) in disposable `postgres:18
  --network none --user postgres`, three legs (default Hearth,
  `PGRUST_ALLOCATOR=mimalloc`, `PGRUST_ALLOC_COUNT=1`): views applied, both
  memctx captures, grants/non-superuser rejection, 72-row view invariants,
  snapshots coherent under workload/concurrent sessions/idle (3 stacks added
  during sessions), reconcile/accounts fields, all five W229 SQL queries and
  full `metrics_queries.sql` rc 0/no ERROR, no panic/assert/crash; validation
  **723/723 PASS**. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w237-memory-accounting-gaps/`;
  docs `connection-memory-analysis.md` W237, `observability-live-results.md`
  W237, `observability.md`, `queries.sql` §11.
- **Honest limits:** accounting only — **≤1 MB/conn target still unmet**
  (~1.08–1.26 MB/conn W123/W128), no per-connection live/stack reduction;
  single local arm64 Docker/fast-profile host (three separate disposable
  servers), no x86_64/clean-host/multi-host/hosted CI; optional views require
  superuser apply; `thread_stacks` Linux smaps estimate only (not macOS);
  `allocator_retained` remains an accounting composition (Hearth has no
  allocator-internal retained stat; mimalloc committed-slice fallback excludes
  `allocarena::own` and `PGRUST_ALLOC_ARENAS=0` OS arenas and reports
  unavailable); no live Prometheus/Grafana/exporter scrape in W237.

## W238 scheduled encrypted backup/WAL prune systemd timer (2026-12-28)

- **Closed (units/wrapper/tests + live container/systemd fire):** added
  `deploy/backup/pgrust-backup-prune.service` + `.timer` and
  `scripts/ops/prune_backup_stores_systemd.sh` wrapping W236
  `prune_backup_stores.sh` with fixed `--apply --confirm-retention`; env
  contract (`PRUNE_BASEBACKUP_DIR`/`PRUNE_WAL_ARCHIVE_DIR`/`PRUNE_KEEP_LAST`/
  `PRUNE_MAX_AGE_SECONDS`/`PRUNE_WAL_SAFETY_MARGIN_SECONDS`/
  `PRUNE_PROTECT_LABEL(S)`/`PRUNE_REPORT_JSON`; base/keep/report required,
  WAL dir optional empty=basebackup-only; no eval/shell splitting/secrets;
  `PRUNE_EXTRA_ARGS`/`PRUNE_NOW_EPOCH`/`PRUNE_*OFFSITE*` fail closed).
  Hardened `User/Group=postgres`, `ProtectSystem=strict`, `PrivateTmp`/
  `PrivateDevices`/`NoNewPrivileges`, empty caps, `RestrictAddressFamilies=AF_UNIX`,
  `ReadWritePaths` only local store dirs + report dir, weekly
  `OnCalendar=Sun *-*-* 05:15:00`/`RandomizedDelaySec=15m`/`Persistent=true`.
  New offline `scripts/ops/test_prune_backup_systemd_units.sh` **206 passed**
  host / **205 passed** container (no shellcheck), W236 suite still 121; live
  real systemd 257 PID1 disposable privileged arm64 `postgres:18` container
  (0 failed units, repo units verbatim, env example with only container
  fixture policy overrides keep 2/max-age 0/margin 5, container-only
  rapid-fire drop-in): timer-triggered unset base dir, invalid keep-last, and
  immutable offsite target failed closed (rc2/rc2/rc1, service failed, timer
  `active/waiting`, no mutation, error report 0600); valid pass #1 pruned b1 +
  4 old WAL (report 0600 applied) and auto rerun #2 idempotent `pruned=0`;
  retained verify, offsite immutable hashes unchanged, restore b2 + PITR
  timeline 2 all markers, kept-WAL fetch hash, secret sweep PASS. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w238-systemd-prune-timer/`;
  docs `docs/runbooks/backup-restore-pitr.md` §3.4/§5.1.4/§5.5/§9,
  `deploy/backup/pgrust-backup.env.example`, `README.md`,
  `docs/production/{README,GOALS,verification-gaps}.md`.
- **Honest limits:** disposable privileged container/systemd 257 only, not a
  real host/VM or non-privileged systemd/AppArmor/SELinux host; rapid-fire
  timer drop-in only in container; local mutable stores only (no cloud
  WORM/remote transport/immutable offsite retention/automatic key rotation);
  timer still requires separate MAC verification with operator key material;
  single-host arm64 small fixture; no x86_64/hosted/multi-host CI; no
  Rust/Cargo change.

### Item 6 follow-up W241 (2026-12-28)

- **W241 independent MAC + pgrust TLS/SCRAM integration:** live-validated
  W230 independent MAC key/KMS hook + W226 auth + W228/W232 TLS/SCRAM + W227
  gated pgrust PITR in one disposable arm64 `postgres:18 --network none
  --user postgres` loopback container (official PG18.7, OpenSSL 3.5.10, W199
  pgrust 0.4-beta): pgrust 0.4 TLS/SCRAM source (`ssl=on`, `hostssl ... scram-sha-256`,
  `hostnossl reject`, by-reference columnar) with 64-byte raw independent MAC
  key file (`--mac-key-file`/`--mac-key-id`, W230 v3 manifests) + KMS MAC
  unwrap hook (envelope stdin/`MAC_KEY_ID`, key only stdout/private temp);
  encrypted basebackup 32,778,272 B (local 0600/offsite immutable 0444, v3
  manifests) and 27 WAL entries at quiescence / 30 final (6 segments + 2
  `.backup` + 22 `.pgrc` after KMS basebackup leg, v3 local/immutable)
  verified/fetched/restored via CLI and
  `BASEBACKUP_MAC_*`/`PITR_ENCRYPTED_MAC_*` env; KMS hook worked for basebackup
  backup/verify/restore and cadence verify-only (`mac_kms_hook=true`); gated
  `pitr_encrypted_cadence.sh --mode pgrust --experimental-pgrust-pitr` no-gate
  rc3 + verify-only PASS + T1/T2 PASS (events 4000/5000 checksums,
  timeline 2, pgrust target/`pg_checksums --check`, RTO 3s/4s, reports/history
  0600 `mac_key_source=independent`/`mac_key_id`/`authenticated=true`/
  `mac_alg=hmac-sha256`/`pgrc_archive_parts=22`, experimental/production_supported
  fields); 58 fail-closed negatives (missing/wrong/short/0644 MAC key,
  tampered source/id/ciphertext/metadata/v3 header/v3 immutable manifest,
  wrong CA/password/`sslmode=disable`, wrong passphrase restore/fetch/full
  drill, KMS hook failures, cadence tamper/wrong key) with no target/partial
  publish; secret sweep PASS (MAC key/passphrase never argv/logs/reports);
  evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w241-independent-mac-tls-pgrust/`.
  No production script bug exposed; offline regression tests added
  (`test_basebackup_crypt.sh` 317, `test_wal_archive_crypt.sh` 182,
  `test_pitr_encrypted_cadence.sh` 341), `bash -n`/shellcheck clean. Limits:
  single-container arm64 experimental gated pgrust (`production_supported=false`,
  native PG18 remains production PITR path); passphrase-only AES-256-CBC/PBKDF2
  + W230 independent MAC/KMS operator hook (no AEAD/GCM, built-in external
  KMS/HSM/cloud WORM, or automatic rotation); temporary restore target private
  Unix-socket trust; independent-MAC verify-only authenticates ciphertext
  without decrypting so wrong passphrase fails at restore/fetch/full drill; no
  multi-host/DNS/x86_64/hosted CI/scale SLA.

### Item 6 follow-up W243 (2026-12-29)

- **W243 offsite/WORM provider contract + manager/local reference/fake stub:**
  added `docs/production/offsite-worm-provider-contract.md`,
  `scripts/ops/offsite_worm.sh`, `scripts/ops/offsite_worm_local_provider.sh`,
  `scripts/ops/test_offsite_worm_fixture_provider.sh`,
  `scripts/ops/offsite_worm_lib.sh`, `scripts/ops/offsite_worm_json.pl`,
  `scripts/ops/test_offsite_worm.sh`, and docs updates. Contract fixes
  provider CLI/JSON result fields (`pgrust-offsite-worm-provider-result-v1`),
  config/credential handling (mode-0600 non-symlink config, credential
  references/env chains never argv/logs), explicit argv list or executable path
  without eval, timeout/bounded output, write-once/idempotent/conflict
  semantics, stable version IDs, retention/WORM proof rules, journal/report/
  status schemas, and revocation/delete/rotation boundaries. Local reference
  and fake WORM fixture both explicitly report/act as non-cloud; local always
  `worm_proven=false`/`mode:none`/`retain:null` (0444/append-only is NOT WORM),
  fixture is a local test stub only. Offline suite **300 passed** host +
  container; live disposable arm64 `postgres:18 --network none --user postgres`
  generated real W203/W210/W214/W230 encrypted immutable offsite dirs
  (basebackup 24,606,752 B, WAL 5 objects, logical 1,616 B) and validated
  dry-run, local-reference ship/verify, fixture COMPLIANCE `--require-worm`
  ship/verify, tampered/missing/mode-none/expired/short/false-proof/malformed/
  overwrite-conflict/partial-failure negatives, modes 0600, secret sweep
  (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w243-offsite-worm-contract/`).
  docs `docs/runbooks/backup-restore-pitr.md` §3.4, root `README.md`,
  `docs/production/{README,GOALS,verification-gaps}.md`.
- **Honest limits:** contract + local reference + local fake/stub WORM fixture
  only; no real AWS S3 Object Lock adapter/owner credentials/live cloud run/
  cloud WORM certification (W244 not merged); backup generators still have no
  remote transport; no deletes/retention expiry/automatic re-upload/rotation
  automation; no `verify-all.sh` edit or new test wiring in this worker; prior
  gaps unchanged.

## W239 per-connection memory reduction (2026-12-28)

- **Delivered:** four bounded changes on current main — `mcx::session_root`
  starts with the 1 KiB small first block (new `new_start_small_wholesale`
  for GravityPointRun), lazy init-file relcache L1 shells (L2 cores still
  published/adopted; only 22 nailed entries eager, non-nailed adopt via
  `miss_via_l2`; entries 139→28, estimated heap 122,320→24,640 B/conn),
  idle zero-stack/TLS trim at release/passivation (stack resident 192→180
  KiB/conn), and smaller per-session contexts (MessageContext 16→8 KiB,
  PqComm 16→12 KiB, ErrorContext/TransactionAbort/RecordTransactionCommit/
  GravityPointRun small starts). Context forest 330,624→262,016 B/conn at 500.
- **Live (fresh Linux arm64 fast-profile artifact `postgres` SHA-256
  `cd9de5b7...`, isolated W231/W237 builder caches, disposable `postgres:18
  --network none --user postgres`):** paired W237-baseline vs W239 default
  idle RSS/PSS MB/conn at **100 / 500 / 1,000 / 5,000** connections:
  **0.721→0.590 / 1.007→0.902 / 1.062→0.922 / 1.150→0.887** (saving
  0.105–0.263 MB/conn), all 0 errors/timeouts/cancels, threads/fds unchanged
  (+1/+5 per connection). The measured idle floor is therefore **≤1 MB/conn at
  all four measured scales**; CRUD/DDL/SQL (joins/aggregates/views/sequences/
  temp/savepoints/prepared/catalog), cross-connection DDL invalidation,
  optional views snapshots, and official `pg_checksums --check` (950 files /
  2,904 blocks / 0 bad) passed; Rust tests mcx 231, relcache 55, pqcomm 28,
  postgres 80, xact 26/1 ignored, backend_startup 23, gravity_exec 299;
  clippy/fmt/security-ratchet/doc-paths/script-lint pass. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w239-memory-reduction/`; docs
  `connection-memory-analysis.md` W239.
- **Honest limits:** short local arm64 Docker fast-profile idle legs only;
  **not** a 24–72 h soak, 5k+64 active validation, isolated-host p99, or
  x86_64/clean-host/multi-host/hosted CI; lazy init-file shells still need
  full cold-planning/EXPLAIN(BUFFERS) + reactivation-latency regression gates;
  residual ~0.40–0.45 MB/conn Hearth-pool/allocator geometry plus ~0.25–0.29
  MB/conn live contexts/24 KiB heap/~180 KiB stack/TLS remains.

## W244 AWS S3 Object Lock WORM provider adapter (2026-12-28)

- **Delivered:** new `scripts/ops/offsite_worm_s3_provider.sh` reference
  provider adapter for the W243 offsite/WORM contract (`put`/`stat`/`get`/
  `list`, single-line JSON schema `pgrust-offsite-worm-provider-result-v1`,
  provider `aws-s3-object-lock`), with `scripts/ops/fixtures/fake_aws_s3api.pl`
  and `scripts/ops/test_offsite_worm_s3_provider.sh` (**272 passed, 0 failed**
  on macOS host and disposable arm64 `postgres:18 --network none --user
  postgres`; `bash -n`, `shellcheck`, `perl -c` clean). Uses bash 3.2+ and
  Perl core `JSON::PP`/`Time::Local`/`IO::Handle` because official
  `postgres:18` has no `python3`/`jq`/`aws`. Config: owner-only mode-0600
  non-symlink JSON or key=value (bucket/retention_days required; prefix/region/
  endpoint_url/object_lock_mode/kms_key_id/aws_cli/storage_class optional,
  strict validation). Credentials are only inherited by the `aws` CLI; the
  provider never reads/copies/logs AWS secret/session env or puts secrets in
  argv. Write-once `put` validates local regular non-symlink file SHA-256/bytes
  before AWS, `head-object` first (identical metadata/mode/adequate future
  retention -> `exists`; any difference/expired/shorter retention -> fail
  closed without overwrite), then conditional `put-object --if-none-match '*'`
  with Object Lock mode/retain-until, `--checksum-algorithm SHA256`,
  `pgrust-sha256`/`pgrust-bytes`/`pgrust-schema` metadata, optional SSE-KMS and
  storage class, and proves via post-put `head-object` (mode/VersionId/future
  requested retention/ContentLength/metadata; otherwise fail closed/no
  `worm_proven`). `stat` reports actual mode (`none` if absent), retain/null
  and `worm_proven` only with valid lock/future/VersionId/sha+bytes metadata;
  missing nonzero. `get` pins VersionId, downloads to private 0600 temp in
  output parent, verifies expected sha/bytes + metadata, fsyncs and publishes
  via no-overwrite hardlink (`present`, diff/symlink refused, temp
  cleanup). `list` paginates list-objects-v2 with bounded 100 pages/repeated
  token refusal. Docs: new `docs/production/offsite-worm-s3-provider.md`,
  runbook table/limits, root README, production README/GOALS/verification-gaps.
- **Live stub (fake AWS only, no real cloud):** disposable arm64 `postgres:18
  --network none --user postgres` (PostgreSQL 18.7, OpenSSL 3.5.10, Perl
  5.40, no python3/aws CLI) with repo fake `aws` CLI/store and a real
  131104-byte OpenSSL AES-256-CBC/PBKDF2 encrypted artifact: put stored
  (version retained), idempotent put exists without new put, stat
  worm_proven true, get downloaded + decrypted plaintext SHA-256 matched,
  repeated get exists, list/pagination returned objects, negatives refused
  without mutation (overwrite differing, missing lock put fails + stat
  worm_proven false/mode none, expired retain worm_proven false, expected sha
  mismatch no publish, differing existing target unchanged, missing object
  nonzero), secret canary sweep clean. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w244-offsite-s3-provider/`.
- **Honest limits:** **no real AWS S3/Object Lock bucket, IAM/KMS, network, or
  cloud WORM validation** (fake CLI/store only; operator real-bucket drill in
  docs required); W243 manager + W244 fake-AWS integration live PASS (test wired into `script-dry-runs`); no real cloud S3/Object Lock yet (`verify-all.sh` wired)
  edited; main wires test into script-dry-runs); no credential provisioning/
  rotation/CRL, no lifecycle/deletion/retention monitoring, no bucket/Object
  Lock creation, no multipart upload (single PUT 5 GiB limit), no retries/
  conditional fallback, no clock override (NTP + 60s tolerance), list reports
  head-only fields null/false, no SSE-C/DSSE-KMS/legal hold/ACL/tagging/
  replication checks.

## W242 KMS/HSM key rotation lifecycle for encrypted backup stores (2026-12-29)

- **Delivered:** new `scripts/ops/backup_keyring.sh` + `scripts/ops/test_backup_keyring.sh` (**145 offline cases PASS**, bash -n/shellcheck clean), docs `docs/production/kms-hsm-key-rotation.md` and updates to `docs/runbooks/backup-restore-pitr.md`, `docs/production/{GOALS,README,verification-gaps}.md`, root `README.md`. Contract: non-secret references-only owner-only 0600 TSV keyring `pgrust-backup-keyring-v1` (fields `key_id role provider_type file wrap_command unwrap_command envelope_file status created_at_utc retire_after_utc notes`; roles `encryption-passphrase`/`kms-envelope`/`mac-key`/`mac-kms`; statuses `active`/`retiring`/`retired`; provider file path or operator wrap/unwrap command + optional mac-kms envelope; rejects secret-looking fields, wrong field counts, traversal, symlinks, loose permissions/owners, invalid/duplicate key ids; no commands executed in `check`/`status`/dry-run). Subcommands: `check`; read-only `status` (classify by recorded kms/mac key ids/source/v2-v3, list unknown/retired refs, active/retiring counts, immutable/offsite counts, atomic 0600 `pgrust-backup-keyring-status-v1`); fail-closed `verify-all` (mixed epochs: tries active/retiring passphrase entries for unrecorded v2 keys, exact id match for kms-envelope/independent MAC, invokes `basebackup_crypt.sh verify` per label, `wal_archive_crypt.sh verify` per archive, `backup_logical.sh --offsite-verify-immutable` where uniform plus read-only local logical verification, read-only decrypt-to-`/dev/null` key checks, rejects missing/unknown/retired/wrong-role/ambiguous/tampered/v2-v3 mismatch/mixed WAL MAC configs/immutable-manifest errors; atomic 0600 `pgrust-backup-keyring-verify-v1`); batch local logical `kms-envelope` `rekey-logical` via `rekey_backup_envelope.sh` (dry-run default no commands/no mutation; `--apply --confirm-rotation`; keyring KMS old-unwrap/new-wrap + optional independent MAC file/KMS-hook rotation; immutable/offsite refused; already-new idempotent; ciphertext/.sha256 unchanged; post-verify + atomic batch `.meta` rollback on failure; `pgrust-backup-keyring-rekey-v1`); safe `retire` (requires stores, read-only verification/ref scan, refuses if any artifact refs/needs/verifies/decrypts with key or any verification fails, dry-run default, `--apply --confirm-retire` atomically rewrites keyring status to retired mode 0600 fsync preserving comments/order, never deletes key files/commands, idempotent already-retired; `pgrust-backup-keyring-retire-v1`). All reports atomic mode 0600 with no secrets.
- **Live validation:** one disposable arm64 `postgres:18 --network none --user postgres` container (PG18.7, OpenSSL 3.5.10, Perl 5.40.1, no python3; worktree scripts mounted read-only; container removed): real encrypted logical KMS-envelope backup, real WAL archive via PostgreSQL `archive_command` + basebackup with epoch1 passphrase+independent MAC key `mac-1` (v3 manifests, immutable offsites), rotated keyring epoch2 active (`pass-2`/`kms-2`/`mac-2`/`mac-hook-2`) vs epoch1 retiring, created epoch2 logical/basebackup/WAL+immutable offsite under new keys (basebackup mixed labels one store; WAL separate epoch archive dir; KMS/MAC hook commands). Results: `status` mixed 0 unknown/retired refs; `rekey-logical` dry-run PLANNED no commands/mutation, apply PASS kms-1->kms-2 + mac-1->mac-2 (ciphertext/.sha256 unchanged, wrapped_dek replaced, meta 0600), idempotent already_new PASS, immutable logical offsite rekey refused with 0444/hashes unchanged; `verify-all` mixed epochs **21/21 artifacts verified PASS** (per-artifact old `kms-1`/`pass-1`/`mac-1` and new `kms-2`/`pass-2`/`mac-2`/`mac-hook-2`, immutable offsite base/WAL/logical all validated); `retire` refused for `kms-1`/`pass-1`/`mac-1` refs (keyring hash unchanged), separate safe-retire fixture plan+apply PASS (keyring mode 0600, `kms-1` retired, key file retained, retired-key verify-all fail closed); wrong/missing key verify-all FAIL reports mode 0600 verified=false; 7 fail-closed negatives; secret sweep PASS over evidence/work; JSON reports validated by Perl JSON::PP; sanitized keyring sample. Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w242-keyring-rotation/`.
- **Honest limits:** manual operator-managed keyring/rotation only (no automatic scheduler/timer, no `retire_after_utc` expiry enforcement, no automatic rewrap-on-write); no built-in external KMS/HSM/cloud client (operator hook commands/key files only; hook correctness/key custody/dual control/audit are operator responsibility; keyring file integrity is OS-permission based, not authenticated); encryption remains OpenSSL AES-256-CBC + PBKDF2-HMAC-SHA256 (200000) with W226/W230 HMAC-SHA256 encrypt-then-MAC (no AEAD/GCM); immutable/offsite WORM-style artifacts cannot be rekeyed in place (forward rotation with new epoch stores; retain old keys until retention expires); basebackup/WAL remain passphrase-based with separate WAL epoch directories per MAC key id; no cloud WORM/object-lock/remote transport or real HSM validation; single arm64 small-fixture container run, no x86_64/hosted CI; prior W203/W210/W214/W226/W230/W236/W241 gaps unchanged.

## W246 clean 24 h 3,000-connection Linux x86_64 VPS soak (2026-12-30)

- **Delivered/evidence:** a fresh x86_64 `dist`/`main_main/full` artifact built
  locally from `2e28f540c6` (`postgres` SHA-256 `826de9ed...`, `initdb`
  `c383ba03...`, `psql` `31845c64...`, rustc 1.96.0) ran the default
  `scripts/soak/soak_long.sh` workload on a dedicated Ubuntu 24.04.3 VPS
  (2 vCPU, ~3.8 GiB RAM, 1 GiB swap) as unprivileged `pgrustlab`: fresh
  data-checksum-enabled `initdb`, loopback port 55432, `max_connections=6000`,
  `shared_buffers=2048` 8kB blocks, default `PGRUST_POOL_IDLE_TAIL`, official
  PG18.7 `pgbench`, 3,000 idle connections, 0 active, 10×30s ramp, 24h hold,
  30s samples, 300s checkpoints, thresholds unchanged (`max_mb_per_conn 1.0`,
  `max_slope_mb_per_hour 1.0`, 0 errors/timeouts, 0 missed intervals).
- **Result:** `long-soak-meta.status=completed`, `driver_rc=0`, analyzer PASS
  all 7 checks; 86,676 s analyzed, 2,892 rows, 2,891 elapsed rows, 289
  checkpoints, cadence `max_gap_s=31.0 gap_count=0 missed_intervals=0`;
  3,000 connections/3,035 threads peak, server alive, graceful stop
  (`cleanup_rc=0`); 0 errors/timeouts/cancels/sampler/server errors. RSS
  baseline 387.121 MB, peak 3,154.344 MB, steady 2,566.438 MB, end 2,187.988
  MB; PSS baseline 367.366 MB, peak 3,145.363 MB; **0.7264 MB/conn**
  (peak-delta 0.9224, limit 1.0); hold slope **−3.428 MB/h** (R² 0.0860,
  2,881 points, limit 1.0). Local `soak_report.py` re-analysis from collected
  `samples.csv` matches `summary.json` on all keys except `generated_at`.
  Evidence:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w246-vps-clean-soak/`
  (`README.md`, `evidence/soak-run-24h/*`, `reanalysis-summary.json`,
  `SHA256SUMS`); doc `docs/production/soak-linux-results.md` W246 section,
  `soak-and-connection-testing.md` status, `docs/production/README.md`.
  Host `tcp_max_syn_backlog=256` warning recorded/not tuned; all connections
  succeeded. VPS4 temporary run data/artifact and temporary authorized key
  were removed after collection.
- **Honest limits:** single clean 24h 3,000-idle run on one 2-vCPU/4-GiB cloud
  VPS over loopback; not the 72h G3 exit gate, not 5k connections, not
  active/OLTP (no p99 latency), no passivated-floor/reconnect-storm, no native
  PG18 comparison, no multi-run variance, no HA/power-loss component, no
  hosted CI run; artifact is a local dist/full build not a signed release
  tarball. Prior W133/W139 gap-tainted/incomplete history remains documented;
  thresholds unchanged.
