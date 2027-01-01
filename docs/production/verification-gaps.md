# Verification gaps inventory (W1 baseline)

Status: inventory of the checkout at `dde30f9049` (branch `swarm/w1-ci-gates`
base). This document records what is actually runnable, what is referenced
but absent, and what the nightly workflow deliberately does **not** claim to
verify. It is not a verification pass.

- Local entry point: `scripts/ci/verify-all.sh` (`--list`, `--lane <name>`).
- Nightly workflow: `.github/workflows/nightly.yml` (Ubuntu, nightly +
  `workflow_dispatch`).
- W15 update: nightly also runs a `script-gates` job (Ubuntu 24.04, 30 min)
  covering `script-lint` and `script-dry-runs`; see §(d). Live pgrust drills
  are still not wired into nightly; W134 later wires the offline PITR and
  replication self-tests into `script-dry-runs` and the experimental gated
  live drills into a separate opt-in workflow.
- W18 update: the conventional top-level `scripts/check.sh` entry point is
  restored as a thin bash 3.2-safe shim over `scripts/ci/verify-all.sh`
  (delegating `--help`, `--list`, and `--lane <name>`; no duplicate lane
  logic). A new `doc-paths` lane runs
  `python3 scripts/ci/check_doc_paths.py --root .` to gate repo-relative
  markdown path citations; intentional documented-absent and pre-existing
  stale references are tracked with reasons in
  `scripts/ci/doc_path_allowlist.txt`. See §(d).
- W92 update: fixed the remaining `gravity_lint` suite failures
  (`t_alloc_sites::allocation_sites_carry_lifetime_tags` and
  `t_deps_thread::the_code_generator_runs_catalog_free`) by correcting the
  test scanner expectations: the 729 flagged sites across the eight
  `NO_ALLOC_CRATES` were pre-existing `// alloc:` tags moved by rustfmt onto
  enclosing closing delimiters, method-chain/statement tails, or standalone
  lines after `for ... {` headers, not unannotated allocations; the generator
  and other crates were unchanged. Details in
  `docs/production/unsafe-audit-pilot.md`.
- W189 update: added a bounded reproducible benchmark gate
  `scripts/bench/bench_gate.sh` (+ `bench_runner.sh`,
  `bench_gate_report.py`, `test_bench_gate_fixtures.py`) with `--help`,
  `--check`, `--dry-run`, `--from-raw`, digest-pinned `postgres:18` image
  validation (rejects unpinned refs), `--user postgres`, `--network none`, no
  published ports, bounded `--duration`/`--iterations`/`--warmup`/
  `--transactions`, artifact/tarball SHA-256 verification, fail-closed golden
  checksum/row/fixture/timed-output/raw-times/pgbench-failed-transaction
  validation, deterministic `pgrust-bench-gate-report-v1` JSON + Markdown +
  raw logs, peak RSS/cgroup capture, optional baseline comparison with
  noise-CV (`inconclusive-noisy`) and incomparable-hardware
  (`skipped-incomparable`) skipping and absolute floors (p50/avg 1 ms,
  p95/p99 2 ms, OLTP TPS 100 tps), report-only default vs
  `--enforce-regression`, `--require-baseline`, append-only `--history`, and
  `--keep`. Added golden expected outputs/checksums
  (`benchmarks/queries/expected-results/`,
  `benchmarks/queries/expected-checksums.json`), local Observed reference
  baseline `benchmarks/baselines/linux-arm64-smoke.json` (explicitly not a
  universal SLA), 76 offline fixture/stub self-tests wired into
  `verify-all.sh --lane script-dry-runs`, and gated/manual
  `.github/workflows/performance-bench.yml` (actionlint/YAML validated
  locally; **not dispatched** on hosted GitHub Actions, Actions disabled
  HTTP 422). Fixed/extended `reproducible_bench.sh` v1.1: p99 stats,
  per-query rows, timed-output repetition verification, `oltp_storage=heap`
  metadata. Local Docker evidence on shared macOS/OrbStack arm64 host with W168
  full artifact (`f1f6ea6c2e`, tarball `97b6218d...`): Run 1 PASS (8 s wall;
  deterministic fixture 200000/2000; all 8 query digests match golden across
  columnar/heap; pgbench 0 failed tx; OLTP TPS p50 2089), Run 2 PASS
  report-only with baseline compare (12 s; 35 noisy skips + 8 report-only heap
  regressions due shared-host variance, 0 enforced), and offline enforce replay
  of Run 2 raw exits 1 with 8 enforced failures; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w189-bench/`. Remaining gaps:
  ClickBench/ClickHouse/PGO/TPC-H/TPC-DS/TPC-C claims still **unverified**;
  local tiny smoke baseline not production SLA; no dedicated pinned runner/
  calibrated rolling baseline/x86_64 baseline/hosted workflow run; no
  perf/instructions/CPU-time/on-disk-size/cold-cache capture; no same-host
  PG18 comparison gate in W189; offline tests do not run Docker/PostgreSQL.
- W96 update: hardened the pgrust fatal/PANIC path (panic-hook silence for
  designed exit payloads and panic-free query/stderr writes, postmaster main
  top-boundary SIGABRT, runtime-executor / postmaster-lifetime thread
  crash boundaries, and checkpointer/bgwriter/walwriter critical-section PANIC
  escalation) with offline unit tests; no new live fault drill was run. See
  `docs/production/fault-injection-pgrust-results.md` ("W96 follow-up") and
  `docs/production/fault-injection-matrix.md` §4/§6. Live pgrust
  `wal_truncate`/`eio` re-validation remains open.
- W134 update: added weekly/manual experimental live-drill workflow
  `.github/workflows/experimental-live-drills.yml` (Sunday 04:37 UTC +
  `workflow_dispatch` inputs `self_pitr`/`replication`/`split_brain` (W142 adds
  `sync_rep`), default true) that builds a fast-profile artifact once
  (`pgrust-fast-profile-experimental`, including `pg_controldata`/
  `pg_checksums`/`pg_waldump`; W153 switches the build to `--features
  main_main/full` and verifies `pgcrypto`/`hstore`/`uuid-ossp`/`intagg`
  controls) and runs gated `self-pitr` (offline 79-case
  `test_pitr_drill.sh`, default gate SKIP/exit-3 check, experimental
  `--modes self-pitr --experimental-pgrust-pitr --require-library-extensions`;
  W153 report validation fails closed if library-extension coverage was
  skipped), replication (offline 13-case
  `test_replication_drills.sh`, default pgrust promotion gate exit-3 check,
  experimental `--replica-flavor pgrust --experimental-pgrust-promote
  --tls-scram`), and HA split-brain (`--experimental-split-brain`) drills in
  disposable `postgres:18` as non-root `postgres` with `--network none`.
  `scripts/ci/experimental_report.py` validates report statuses/SKIP counts/
  experimental flags and appends explicit "EXPERIMENTAL — not production
  evidence" summaries; unexpected SKIP/status fails the job. Reports/logs are
  uploaded as `experimental-self-pitr-report`,
  `experimental-replication-report`, and `experimental-split-brain-report`
  (worker run dirs/TLS secrets removed inside the container). The offline
  `test_pitr_drill.sh` and `test_replication_drills.sh` are now also executed
  by `scripts/ci/verify-all.sh --lane script-dry-runs` (nightly `script-gates`).
  Local W134 validation: workflow drill-job run blocks executed against the
  existing Linux arm64 `w125-repl` artifact + Docker `postgres:18` — all steps
  exit 0 (self-PITR gate PASS_WITH_SKIPS + experimental PASS 4/0/0 26 s;
  replication 13/13 + gate exit 3 + TLS/SCRAM promotion PASS timeline 1->2;
  split-brain PASS 24 s); `actionlint` all 10 workflows, `script-lint`,
  `script-dry-runs` passed. **Hosted execution pending**: dispatch after merge
  and record run ID/artifacts; no hosted result is claimed here. Still not
  production evidence and `live-smoke`/PR gates are unchanged.
- W103 update: added the read-only `pg_controldata` workspace binary
  (`crates/bin/pg_controldata`, package `pg_controldata_cli`) with PG18
  control-file field output, CRC/WAL-segment warnings, and read-only
  `PGRUST_FORMAT` marker reporting; offline unit/integration tests cover
  synthetic fixtures, and stdout/stderr/help were diffed byte-for-byte against
  official PostgreSQL 18.7 on an `initdb` datadir and a zeroed control file.
  It is not packaged in the release tarball (W108 later stages
  `bin/pg_controldata`; the workspace `pg_checksums`/`pg_waldump` CLIs from
  W112/W118 remain unpackaged), no live pgrust datadir run or preflight rerun
  was performed at W103, and `pg_checksums`/`pg_waldump` were absent then;
  see `docs/architecture/format-and-upgrade-policy.md` §6 item 10 for the
  current delivered tool set and remaining packaging gaps.
- W118 update: added the read-only workspace `pg_waldump` CLI
  (`crates/bin/pg_waldump`, package `pg_waldump_cli`) and moved `waldesc`'s
  record formatting/frontend timestamp rendering into a shared `waldesc`
  library (the `waldesc` oracle binary is preserved). It implements PG18
  options (`--path`, positional STARTSEG/ENDSEG, `--start`, `--end`,
  `--limit`, `--rmgr` including `list`/`custom###`/pgrust `pgrc`, `--xid`,
  `--relation`/`--block`/`--fork`, `--fullpage`, `--bkp-details`, `--quiet`,
  `--timeline`, `--follow`, `--stats[=record|rmgr]`, `--save-fullpage`,
  `--version`, `--help`) plus pgrust `-D/--pgdata` and `--stats-only`
  aliases. Offline tests cover synthetic 1 MB-segment WAL fixtures and direct
  output comparison against official PostgreSQL 18.7 `pg_waldump` on synthetic
  and stock-cluster WAL matched record lines, statistics, and common help
  except distinct version strings, Linux/GNU getopt quote style, the declared
  pgrust options, and the `pgrc` entry in `--rmgr=list`. Not yet staged in
  release tarballs, not run against a pgrust data directory/server WAL, and no
  WAL consistency-verification/replay drill exists; see
  `docs/architecture/format-and-upgrade-policy.md` §6 item 10.
- W102 update: made postmaster.pid EROFS/EIO failures fail fast during
  startup/crash-restart/readiness (`AddToDataDirLockFileStrict` -> FATAL before
  announcing ready, so the supervisor exits 1 instead of staying
  live-but-unqueryable), kept shutdown `stopping` updates best-effort
  (C LOG+continue), and made `RecheckDataDirLockFile` treat open/read EROFS/EIO
  as invalid (ServerLoop immediate shutdown). Covered by offline
  `miscinit`/`postmaster` unit tests and existing postmaster integration tests;
  no live fault drill was run. See
  `docs/production/fault-injection-pgrust-results.md` ("W102 follow-up") and
  `docs/production/fault-injection-lab.md` §3.3. Live pgrust `eio` rerun on a
  fresh Linux fast-profile artifact remains open.
- W109 update: fixed the privileged `eio` harness restore/remount path and
  post-EIO crash-restart timing in `scripts/ops/fault_injection_drill.sh`
  (retry/lazy unmount only after `/proc` holder drain, `dmsetup suspend
  --nolockfs --noflush`, mount retry + offline `e2fsck` last resort, preserved
  `helper.log`, bounded settle window before declaring a server alive, pgrust
  assertion for nonzero supervisor exit + typed `postmaster.pid` EROFS/EIO
  FATAL). Built a fresh Linux arm64 fast-profile artifact of `7b966c5883`
  outside the repo (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/`)
  and live-reran in privileged Docker: native PG18.7 `eio` **PASS** (rc=134,
  rows 1,3); pgrust `eio` **PASS** (backend signal 6, supervisor crash-restart
  -> `FATAL: could not remove old lock file "postmaster.pid": Read-only file
  system`, supervisor rc=1, restored + recovered rows 1,3); pgrust
  `wal_truncate` **PASS** (PANIC + controlled signal 6, no Rust panic text,
  rc=1); helper lazy-unmount fallback self-test PASS. Honest caveat: the live
  EIO FATAL is the pre-existing `CreateDataDirLockFile` stale-lock removal path
  (fires before W102's strict readiness/status writes; old W101 artifact gives
  the same result with the settle harness), so W102
  `AddToDataDirLockFileStrict` remains unit-tested rather than separately
  live-hit. Still open at W109: `fsync`/power loss, pgrust
  `checkpoint_interrupt` hook (W129 later added the test-only hold hook and
  experimental PASS), release/x86_64 live runs, crash artifacts
  (W114 later added a syscall fsync error-return lane whose live result was
  explicit SKIP after failed-row WAL replay; true power loss/torn writes remain
  open). See the W109 sections in
  `docs/production/fault-injection-pgrust-results.md` and
  `docs/production/fault-injection-lab.md`.
- W114 update: added a deterministic one-shot LD_PRELOAD WAL
  `fsync`/`fdatasync` EIO error-return lane (`scripts/ops/fsync_fault_shim.c`,
  `scripts/ops/test_fsync_fault_shim.sh`, `mode_fsync` in
  `scripts/ops/fault_injection_drill.sh`) with explicit SKIP on unsupported
  environments and no fake PASS. Offline shim self-test PASS; live Linux
  aarch64 execution on native PG18.7 and the experimental pgrust `w109-current`
  artifact (`7b966c5883`, `postgres` SHA-256 `5cf8d182...`) returned explicit
  **SKIP** (0 PASS, 0 FAIL, 1 SKIP each; not counted as PASS): injected WAL
  `fdatasync` EIO fired, COMMIT rc=2 `PANIC: could not fdatasync file
  "000000010000000000000001": Input/output error`, backend signal 6, crash
  restart/recovery (pgrust no Rust panic text), committed row 1 survived, but
  already-written failed row 2 was replayed/visible after restart and
  post-recovery row 3 committed (final rows 1,2,3); unprivileged `postgres:18
  --user postgres --network none` also explicit SKIP (no C compiler). Honest
  caveat: row 2 replay is real fsync-error-return ambiguity after the WAL
  write, not silent success and not a power-cut test; because the required
  failed-transaction-not-committed invariant is not met, `fsync` remains
  explicit SKIP. True power loss/lost unsynced pages/torn writes remain open
  hardware/VM lab work, as do pgrust `checkpoint_interrupt` (W129 later added
  the test-only hold hook and experimental PASS), release/x86_64 live runs,
  and crash artifacts. Evidence outside repo under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w114-fsync/`; details in
  `docs/production/fault-injection-lab.md` §4.1,
  `docs/production/fault-injection-pgrust-results.md` ("W114 follow-up"), and
  `docs/production/fault-injection-matrix.md` §4/§7.
- W101 update: re-ran live Linux aarch64 validation on a fresh fast-profile
  artifact of `4fc1e7f8a9`. Closed: W96 `wal_truncate`/`wal_corruption` replay
  (no Rust panic/double-panic text; controlled signal 6 on PANIC; plus
  `kill9`/`page_corruption`/`enospc` PASS), W97 live `initdb` marker +
  `preflight_upgrade.sh` + malformed/newer marker startup refusal, and W100
  live mTLS `GET /metrics` over TCP/aux socket (26 Prometheus families,
  `/v1/status` unchanged, 405 POST, cert-failure negatives). Still open: W96
  privileged `eio` restore/remount (failed at harness ext4 emergency-ro
  restore on this Docker kernel; pgrust EIO PANIC path itself logged controlled
  signal 6 with no Rust panic text), `fsync`/power-loss,
  `checkpoint_interrupt` hook (W129 later added the test-only hold hook and
  experimental PASS), native PG18 EIO rerun, and release/x86_64 live runs. See the W101 sections in
  `docs/production/fault-injection-pgrust-results.md`,
  `docs/production/upgrade-live-results.md`, and
  `docs/production/observability-live-results.md`.
- W111 update: extended `scripts/ops/pitr_drill.sh` with an explicit pgrust
  restore target (`--target-flavor pgrust --target-pg-bin DIR`, gated behind
  `--experimental-pgrust`, native default preserved) and added offline
  `scripts/ops/test_pitr_drill.sh` (12 cases). One live Linux arm64 Docker
  `postgres:18` drill on the W101 current artifact (`4fc1e7f8a9`) passed
  experimental pgrust-source -> pgrust-target PITR self-restore to
  `--target-time now` and `--target-lsn` (small heap table; fresh and reused
  base backup), the native default regression, and corrupted-archive/early-
  target negative behavior; no Rust source change was required. Still not
  production PITR evidence: scale, concurrent writes, columnar/PITR, archive
  failure/offsite/encryption, follow-up cadence, and CI wiring remain open; see
  `docs/production/pitr-pgrust-live-results.md` and
  `docs/runbooks/backup-restore-pitr.md`.
- W116 update: added gated `self-pitr` mode to
  `scripts/ci/live-pgrust-drills.sh` (default gate exit 3 -> explicit SKIP;
  `--experimental-pgrust-pitr` opt-in; SKIP with exact reason if official PG18
  `pg_basebackup`/`pg_verifybackup`/`psql` are absent) and extended
  `scripts/ops/test_pitr_drill.sh` to 29 offline cases (archive missing/not-dir/
  no-segment, bad basebackup manifest, unsupported flags/combinations, stub
  `pg_basebackup` failure). One live Linux arm64 Docker `postgres:18` run on
  the W109 artifact (`7b966c5883`) passed the experimental
  mode (fresh `--target-time now`, reused-basebackup `--target-lsn`) and
  expected-exit-1 missing-segment, target-before-backup, and failing
  `archive_command` negatives; gate and missing-tools runs reported
  `PASS_WITH_SKIPS` (never drill PASS). Mode was intentionally not wired into
  `.github/workflows/live-smoke.yml` or PR gates; still experimental tiny-table
  evidence, not production PITR: scale, concurrent writes, columnar/PITR,
  fsync/power loss, archive retention/backlog/offsite/encryption, x86_64/
  release, and scheduled CI remain open; see
  `docs/production/pitr-pgrust-live-results.md`.
- W119 update: extended `scripts/ops/pitr_drill.sh` with experimental
  `--concurrent-writer-sql`/`--concurrent-writer-interval`/`--concurrent-writer-max`
  and `--after-target-sql` options (gated behind `--experimental-pgrust`;
  concurrent loop during fresh `pg_basebackup`, fails if it errors or commits
  no rows during backup), and extended `scripts/ci/live-pgrust-drills.sh --modes
  self-pitr` with a concurrent-writer-during-basebackup scenario and a small
  `pgrcolumnar` insert/update/delete/`pgrc_flush`/`pgrc_compact('concat')` PITR
  scenario; `scripts/ops/test_pitr_drill.sh` now has 38 offline cases (was 29).
  One live Linux arm64 Docker `postgres:18` run on the W109 artifact
  (`7b966c5883`) passed the new scenarios (35 writer commits during basebackup,
  recovered 39 pre-target rows and excluded post-target row; columnar recovered
  5 rows/sum 42.0, deleted row absent, post-target row excluded, `pgrcolumnar`
  AM present), existing time/LSN/negatives, gate/dry-run checks, and 38/38
  offline cases; no pgrust Rust change was needed. Still experimental
  small-scale evidence, not production PITR: larger scale, multiple databases/
  schemas/tablespaces/extensions/large objects/DDL/long transactions, columnar
  by-reference/`pgrc_archive_parts`, high-volume/concurrent columnar DML/
  compaction, fsync/power loss, archive retention/backlog/offsite/encryption,
  x86_64/release, and scheduled CI remain open; see
  `docs/production/pitr-pgrust-live-results.md`.
- W135 update: extended `pg_checksums --check` to validate pgrust `pgrcolumnar`
  per-table directories read-only instead of skipping them: completed
  CURRENT/manifest/part (header/footer/section-table/section/StreamDir extent
  CRCs)/sections/sidecar/bankstats/stats-run/runrev/rowid/segext files are
  checked through `pgrc_format` decoders/CRCs; recognized staging and
  unrecognized auxiliary files with no completed CRC are counted/skipped
  (verbose reasons); summary adds `Columnar files scanned`, `Columnar files
  skipped`, `Bad columnar files` when columnar content is present; v0.3
  columnar segment main-fork files are detected by actual `V1_MAGIC` and
  refused with a clear dump/restore error (also refused by `--enable` without
  control update); `--enable`/`--disable` never mutate columnar files. Live
  validation on the W128 Linux arm64 artifact with current pg_checksums:
  fresh `--check` PASS (950 files/2875 blocks/0 bad); heap+index+`pgrcolumnar`
  table with inserts/update/delete/flush x2/`pgrc_compact('concat')` plus a
  by-reference archive table and clean shutdown PASS (982 files/2903 blocks,
  34 columnar files scanned, 0 skipped, 0 bad pages, 0 bad columnar; verbose
  34 verified, progress 22/22 MB); corrupt part byte and corrupt manifest byte
  copies exited 1 with clear path/error and `Bad columnar files: 1`; v0.3
  `V1_MAGIC` copy exited 1 with explicit v0.3 message; disable/enable copy
  round-trip rewrote 0 blocks and left all 34 `pgrc_*` files SHA-256-identical
  (7 archived `.pgrc` parts created in the WAL archive, outside PGDATA scan).
  Synthetic tests cover valid minimal fixtures for all validated file classes
  plus staging/unrecognized skips, temporary/tablespace dirs, corrupt part and
  manifest, v0.3 magic in check/enable, read-only snapshots, and enable
  preservation. Remaining columnar checksum limits: no repair; archived
  `.pgrc` parts outside PGDATA and `pg_pgrc_spool` are not scanned; derived
  sidecar payloads are CRC/envelope-validated (stats/rowmap/DV also structural,
  other derived kinds envelope-only); stats-run whole-file CRCs bind to the
  manifest `EXT_STATS` root ref when present and each run's sections/parse are
  still checked; no full column-space decode; each columnar file is read whole
  into memory (no streaming validation).
- W144 update: closed the `pg_checksums` archived-part/spool gap with
  read-only `--pgrc-archive=DIR` and `--pgrc-spool=DIR` (both repeatable,
  `--check` only) plus automatic `PGDATA/pg_pgrc_spool` scanning when that
  directory exists. `--pgrc-archive` recursively scans valid
  `<24-hex-segment>.<8-hex-offset>.pgrc` archive-part names and ignores
  non-columnar archive files (WAL segments/history/backup/arbitrary files);
  `--pgrc-spool` validates final `<16-hex-LSN>` and
  `pending-<spc>-<db>-<rel>-<file>` entries, skips `.recv` staging and
  unrecognized auxiliary files. Archived/spooled bytes are recognized from
  format headers (part/manifest/sidecar/bankstats/sections/stats-run/runrev/
  rowid/segext/commit-pointer, including pre-publish `part_no=0` parts) and
  validated through the same `pgrc_format` decoders/CRC chains; corrupt,
  truncated, or unrecognized referenced bytes report file path + typed error
  and exit 1; summary adds `Columnar archive files scanned/skipped` and `Bad
  columnar archive files`; `--enable`/`--disable` reject archive/spool
  options and never mutate columnar/archive/spool files. Synthetic tests
  cover clean archived files of every format class, non-columnar skips,
  corrupt/truncated/garbage archive parts, corrupt runrev, default/explicit
  spool entries (final/pending/`.recv`/aux), option validation/help, missing
  directories, read-only snapshots, and enable/disable preservation. Live
  validation on the W128 Linux arm64 artifact (current branch, release
  `pg_checksums`, script/evidence in
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w144-pgchecksums/`): cluster
  with heap+index, `pgrcolumnar` DML/flush/concat compaction, by-reference
  `pgrc_archive_parts` (`reference`/`on`/`min_bytes=1`), and a
  `sorted_by`/`sort_runs=on` table (16 full parts + `pgrc_compact(...,
  'runpass')`, `PGRUST_PGRC_TEST_RUN=target=100`) produced 91 columnar files
  including `srun-47-0.pgrcr`, `runrev-49.pgrcv`, and stats sidecars (no
  `sections-*.pgrcx` emitted live; covered synthetically), 7 archived `.pgrc`
  parts and 7 live spool entries (cleaned by shutdown checkpoint); default
  `--check` PASS (994 files/2915 blocks/91 columnar/0 bad/0 archive),
  `--verbose --pgrc-archive` PASS (7 archive files verified; 91 columnar
  including stats run/run reverse), `--progress --pgrc-archive` PASS
  (22/22 MB), live spool entries replayed into a copy verified 7/7; corrupt
  archive part, truncated archive part, and corrupt live spool entry each
  exited 1 with path + error (`Bad columnar archive files: 1`);
  `--enable`/`--disable` with `--pgrc-archive` exited 1; disable/enable copy
  round-trip rewrote 0 blocks and left all 91 `pgrc_*` files and archive
  files SHA-256-identical. Remaining limits: no repair; no full column-space
  decode; derived sidecar payloads are CRC/envelope-validated (stats/rowmap/DV
  also structural, other derived kinds envelope-only); archived/spooled files
  are validated standalone (archive names carry no table/part identity, so no
  manifest/table-dir binding); missing archive/spool entries cannot be inferred
  without a WAL scan; each columnar file is read whole into memory (no
  streaming validation).
- W147 update: added optional WAL-assisted archive/spool binding to
  `pg_checksums --check` via repeatable `--wal-dir=DIR` (`--check` only;
  `--enable`/`--disable` reject it, read-only). It scans exact `<24-hex>` WAL
  segment files directly in the given directories (ignoring `.history`,
  `.backup`, `.partial`, `archive_status` and arbitrary files), groups by
  timeline and contiguous segment runs, handles clean zeroed tails, and
  decodes only `pgrc` `FILE_REF` records (`RM_PGRC_ID`, masked info `0xA0`)
  via `pgrc_format::wal::FileRefRec::decode`; all other PostgreSQL/`pgrc`
  records are skipped. For every reference the expected archive part name is
  derived from `(timeline, lsn, seg_size)` and the spool name from the
  16-hex LSN; matching archive parts (recursive basename lookup) and
  final/pending spool entries are verified by `(spc, db, relnumber, file)`
  via exact length and masked CRC with the record's publish-time patch
  masks (`checked_masked_crc`). With `--pgrc-archive`, each referenced
  archive part must exist and match there (present spool entries are also
  verified but optional; spool entries are cleaned by checkpoint/shutdown);
  without `--pgrc-archive`, each reference must have a matching final or
  pending spool entry. Any present candidate that fails identity fails the
  check; unreferenced extra archive/spool files remain standalone-validated
  and ignored by binding. Summary adds `Columnar WAL references`, `bound`,
  `missing`, and `Bad columnar WAL references`; errors include LSN, timeline,
  table locator/file, length, masked CRC, and expected archive/spool names.
  Synthetic tests cover clean archive+WAL, clean spool final/pending, missing
  archive part (including when a spare spool entry exists), missing spool
  entry, wrong valid archive identity/masked CRC, corrupted part byte,
  unreferenced extra archive file, non-columnar/other-pgrc WAL records,
  multi-segment/gap/multi-timeline/duplicate `--wal-dir`, read-only snapshots,
  and option validation/help. Live validation on the W128 Linux arm64
  artifact (release `pg_checksums`, script/evidence in
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w147-pgchecksums-wal/`):
  by-reference `pgrc_archive_parts` cluster (`reference`/`on`/`min_bytes=1`)
  produced 7 archived `.pgrc` parts (all referenced by 7 `FILE_REF` records
  in archived WAL segment `000000010000000000000001`) and 7 live spool
  entries; clean `--check --pgrc-archive --wal-dir` PASS (966 files/2886
  blocks/14 columnar files/7 archive files, `Columnar WAL references: 7`,
  `bound: 7`, `missing: 0`, `Bad columnar WAL references: 0`, verbose logged
  all 7 bindings), shutdown `pg_wal` scan exited 0 with 0 references
  (zeroed tail handled), unreferenced extra valid `.pgrc` standalone-validated
  without failing, missing referenced part exited 1 (`missing: 1`, bad WAL
  refs 1), swapped valid archive files exited 1 with length mismatch, corrupt
  archived part byte exited 1 with standalone+WAL failures, live spool+WAL
  without archive bound 7/7, and `--enable`/`--disable` with `--wal-dir`
  exited 1 with archive SHA-256 unchanged. Remaining limits: WAL-assisted
  binding verifies file identity/availability, not full WAL replay, semantic
  WAL record validation, `.partial` segment scanning, inference of references
  from absent WAL segments, repair, or full column decode/streaming.
- W151 update: closed the W147 live table-manifest binding gap with read-only
  manifest/generation binding in `pg_checksums --check` (no new options; active
  when a PGDATA pgrcolumnar table dir is scanned with `--pgrc-archive` or
  `--wal-dir`, preserving W144/W147 standalone behavior otherwise). Table
  binding requires `CURRENT` to exist/decode and name the newest
  `manifest-<gen>.pgrcm` present (missing, stale or corrupt commit pointer/
  manifest errors), validates every manifest present against live
  `part-<n>.pgrc` files (filename, length, footer offset, rows, granule/band
  geometry, grain, schema fingerprint, `(spc, db, relfilenumber)`), checks DV
  `(dv_gen, dv_len, dv_crc)` payload binding, requires every live part to be
  referenced, and ties bankstats/sections/stats runs/run reverses to manifests
  and extension references. Every validated archived/spooled columnar file
  must bind to a live table file and manifest chain (parts by identity/
  geometry plus publish-patch-aware header/footer comparison allowing
  pre-publish `part_no = 0`; other files exact content + filename/manifest
  reference; unreferenced extra columnar archive parts fail while non-columnar
  archive files stay ignored and duplicate copies of referenced live content
  bind as redundant); WAL `FILE_REF`s are additionally bound to a live file in
  the referenced table directory using the record masks and must be
  referenced by the manifest chain. Summary adds `Columnar table manifest
  bindings`, `Columnar archive manifest bindings`, and `Bad columnar manifest
  bindings`; errors are per-table/per-file and exit 1. Synthetic tests cover
  clean archive+WAL and spool+WAL binding, missing/corrupt/stale CURRENT,
  missing/corrupt manifest, swapped manifest/part, unreferenced extra archive
  part, WAL reference table-dir mismatch, and pre-publish part patch
  consistency. Live validation on the W128 Linux arm64 artifact (release
  `pg_checksums`, script/evidence in
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w151-pgchecksums-manifest/`):
  clean reference-table cluster with 7 archived `.pgrc` files and 7 `FILE_REF`
  records PASSed (966 files/2886 blocks/14 columnar files/7 archive files,
  table manifest bindings 1, archive manifest bindings 7, WAL references 7
  bound 7 missing 0, bad manifest/WAL refs 0, verbose logged all 7 archive and
  7 WAL bindings), live spool+WAL without archive PASSed (7/7), ignored
  `.partial`/`.history`/`.backup` files did not affect the clean pass, missing
  CURRENT, corrupt CURRENT, stale CURRENT (manifest-7 present), missing
  manifest-6, swapped manifest-5/6, swapped live part-0/part-1, and a valid
  unreferenced extra archive part for nonexistent rel 999999 each exited 1
  with clear binding errors (`Bad columnar manifest bindings`/`Bad columnar
  WAL references`), and `--enable`/`--disable` with `--wal-dir` exited 1 with
  archive SHA-256 unchanged. Remaining limits: no repair, no full column
  decode, no streaming validation, no WAL replay; archived `.partial` WAL
  segments remain ignored by `--wal-dir` (a directory with only `.partial`
  files is cleanly rejected as having no WAL segment); archive/spool entries
  for dropped/retired tables or no-longer-held generations fail the strict
  live manifest binding by design; WAL segments not provided are not inferred.
- W154 update: extended WAL-assisted manifest/generation binding to WAL
  `XLOG_SMGR_TABLE_DIR_GEN` records (`RM_SMGR_ID` masked info `0x80`, 12-byte
  native-endian locator + 32-byte `WalGen`; other RMs/info skipped) and live
  `dir/WALGEN` stamps in `pg_checksums --check --wal-dir`. Decoded records
  are validated structurally (malformed length/shape/publisher/base records
  error), grouped per live table locator, and checked as a base/publisher
  chain (conflicting duplicates, base-publisher disagreement, missing
  intermediate base inside observed WAL range error; base older than provided
  WAL allowed; absent-locator records ignored for dropped tables). The newest
  WAL generation must equal the live effective CURRENT manifest generation
  (ahead = missing files, behind = WAL does not cover newest publish), agree
  with manifest publisher/`prev_gen` and `MANIFEST_RESERVED_WALGEN`, and the
  live `WALGEN` entries (also standalone-validated in `columnar.rs`) must
  match held manifests, effective generation/stamp base and the newest WAL
  record exactly; missing stamped WALGEN is `missing_generation`, stamp above
  effective is `missing_generation`, stamp below effective is stale, and
  corrupt/tampered stamps error. Legacy unstamped directories with no WALGEN
  and no generation records stay legal. Summary adds `Columnar WAL generation
  records`, `Columnar WAL generations bound`, `Columnar WAL generations
  missing`, and `Bad columnar WAL generations`; errors exit 1. The WAL
  scanner's clean zero-tail handling now accepts untouched recycled stale
  pages after a zero record boundary (valid old WAL page header with another
  pageaddr) and resumes at later initialized contiguous segments after a zero
  tail, while still rejecting nonzero bytes in the current page. Synthetic
  tests cover clean 3-generation binding, missing stamped WALGEN with/without
  WAL records, stale/tampered/corrupt WALGEN, WAL ahead/behind/base-publisher
  mismatch, missing intermediate generation, legacy unstamped + ignored other
  RM/info records, malformed payloads, recycled stale tail page resume, and
  corrupt current-page tail rejection. W194 update: whole trailing all-zero
  (future/uninitialized) WAL segments are now skipped/counted during
  discovery instead of failing `invalid WAL page magic 0x0000` (e.g. W192
  segment `...0002`); an all-zero segment followed by an initialized segment
  on the same timeline is a fatal `missing_records` gap (no checkpoint-end
  LSN in `pg_control` proves preallocation), and partially zero/bad-magic
  segments keep typed failures; shared by FILE_REF/XACT/WALGEN scan and
  `--repair-walgen` (72 CLI + 25 unit tests; Docker `postgres:18` live
  normal-PGDATA and synthetic trailing-zero checks PASS, see
  `pitr-pgrust-live-results.md` W194 addendum). Live validation on the W149 Linux
  arm64 artifact (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w154-pgchecksums-walgen/`):
  clean final PGDATA + archived/`pg_wal` WAL set PASS with 14 `TABLE_DIR_GEN`
  records (gen 1..14) bound 14, missing 0, 0 bad, PGDATA hash-unchanged,
  verbose bound note; missing WALGEN, stale genA WALGEN, tampered publisher,
  corrupt WALGEN text, WAL generations ahead of live PGDATA, and WAL
  generations behind live PGDATA each exited 1 with clear errors and nonzero
  counters; `--enable`/`--disable --wal-dir` rejected with files unchanged.
  Remaining limits: no WAL replay, commit-status inference across all
  publishers, repair, full column decode, streaming validation, or `.partial`
  segment scanning; base links older than provided WAL and absent-locator
  records are ignored; summary counts are WAL generation records, not tables.
- W155 update: added explicit offline `pg_checksums --repair-walgen` and
  deterministic one-shot `LD_PRELOAD` WALGEN publish fault injection
  (`scripts/ops/walgen_fault_shim.c`, offline test
  `scripts/ops/test_walgen_fault_shim.sh`, live drill
  `scripts/ops/walgen_fault_repair_drill.sh` + 19-case offline test
  `scripts/ops/test_walgen_fault_repair_drill.sh`). `--repair-walgen` requires
  a shut-down cluster and at least one `--wal-dir`; it plans all tables before
  writing, validates CURRENT/manifests/parts through the existing binding,
  validates the complete candidate stamp through `walgen::check_candidate_stamp`,
  requires the effective stamped manifest's publisher/prev_gen and a provable
  base-generation publisher (from held manifests and/or matching WAL
  `TABLE_DIR_GEN` records), refuses WAL ahead/behind/conflicts/missing
  intermediate chains and malformed or legacy-with-records directories without
  changing files, skips legacy unstamped directories, and writes only WALGEN
  via tmp+fsync+rename+dir-fsync. Live Linux arm64 (W149 artifact +
  freshly built `pg_checksums` `c4dddc2e...` + shim `a637e64b...`): fault
  cases fsync_tmp EIO/ENOSPC, rename EIO, fsync_dir EIO, open_tmp EACCES each
  fired one-shot -> SQL rc 2 PANIC, failed row absent, previous committed
  state safe, auto-recovery + retry publish + clean restart aligned; fsync_dir
  failure left a structurally valid uncommitted-gen stamp above CURRENT that
  the loader safely treats as uncommitted and retry replaces; final offline
  `--check --wal-dir` read-only PASS (18 WAL gens bound, 0 bad). Repair live
  cases missing/corrupt/stale/tampered WALGEN were refused typed by loader
  first, then `--repair-walgen` restored exact `(8 758, 9 758)` stamp only,
  `--check` + reload rows=5 passed; WAL ahead/behind, broken CURRENT, broken
  manifest all refused exit 1 with zero files changed. `pg_checksums_cli`
  51 CLI + 13 unit tests, clippy/fmt/metadata/workspace-deps/security-ratchet
  pass; W152 lifecycle regression PASS (16 stages, `--no-promote`).
  Remaining limits: error-return shim only (no true power-loss/torn-sector/
  reordered-write/filesystem ENOSPC/dm-error lab), no multi-node partition/
  fencing/quorum/auto-failover, no scale soak/x86_64/release, no automatic
  repair, and repair cannot infer commit status or reconstruct missing
  manifests/parts. (W158 later wired the offline tests/drill into CI below.)
- W158 update: hardened offline `pg_checksums --repair-walgen` write failures
  (`crates/bin/pg_checksums/src/{repair,main}.rs`): `WALGEN.tmp` created with
  `create_new`, pre-rename failures preserve old `WALGEN` and remove tmp (or
  report cleanup failure loud), post-rename directory-fsync failure reports the
  replaced stamp and reruns idempotently, pre-existing `WALGEN.tmp` is refused
  at planning with zero writes, and `RepairError` separates planning refusal
  from write failure (headline no longer claims "no files changed" after a
  write failure). Also fixed `walgen.rs` WAL-generation binding to select the
  canonical chain from newest record downward and ignore off-chain duplicate
  `TABLE_DIR_GEN` records from abandoned/aborted publish attempts (real
  false-positive conflict exposed when the live fault drill retried a failed
  publish with a new publisher fxid; bound count now reflects chain gens and
  verbose notes report ignored records). The shim adds one-shot `write_tmp`
  partial-write injection (`test_walgen_fault_shim.sh` Linux PASS), CLI tests
  add stale-tmp/running-cluster/multi-table-plan-abort/permission failures,
  abandoned-duplicate chain binding, and Linux LD_PRELOAD repair write faults
  (`open_tmp` EACCES, `write_tmp` EIO, `fsync_tmp` ENOSPC, `rename` EIO,
  `fsync_dir` EIO), and the live repair drill adds the same six
  repair-fault/stale-tmp stages + `--json-report` validated fail-closed by
  `scripts/ci/experimental_report.py walgen-fault-repair` (22 PASS stages;
  offline drill tests 23). `scripts/ci/verify-all.sh --lane script-dry-runs`
  runs `test_walgen_fault_repair_drill.sh` (23) and
  `test_walgen_fault_shim.sh` (explicit SKIP on macOS without `/proc/self/fd`);
  `.github/workflows/experimental-live-drills.yml` adds gated `walgen` job
  (`walgen_fault_repair` input) with staged shim, offline self-tests, live
  drill + JSON validation, and W152 lifecycle regression (--no-promote).
  `pg_checksums_cli` 56 CLI + 13 unit tests on Linux (55 CLI + 13 unit on
  macOS, Linux shim test cfg-excluded). Local Linux arm64 Docker equivalent
  (`postgres:18 --network none`): live drill 22 PASS stages (three consecutive
  runs), W152 16 PASS stages, JSON report PASS; evidence under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w158-walgen-ci/`. Hosted CI
  Actions remain disabled (HTTP 422); no hosted run claimed.
- W165 update: added conservative offline commit-status awareness to
  `pg_checksums --check --wal-dir` and `--repair-walgen` (new
  `crates/bin/pg_checksums/src/xact.rs`; `walgen.rs`/`repair.rs`/`main.rs`):
  publisher fxids are classified from the stopped PGDATA's `pg_xact` CLOG
  (2-bit SLRU layout, full `BLCKSZ` page required; missing/truncated is
  unknown) plus shutdown `pg_control` `checkPointCopy.nextXid` (fxid must be
  below `nextXid` and match `FullTransactionIdFromAllowableAt(nextXid, xid)`;
  recycled/older-epoch slots unknown). CLOG `ABORTED` is aborted, `COMMITTED`
  committed, `SUB_COMMITTED` unknown; `IN_PROGRESS` is a crash-implicit abort
  only for clean primary `DB_SHUTDOWNED` shutdown in-window with no
  `pg_twophase/<epoch:08X><xid:08X>` file (recovery/standby state or prepared
  state stays in-progress and fails closed). Ahead-of-effective
  `TABLE_DIR_GEN` records from provably aborted publishers are ignored and
  counted (`Columnar WAL aborted generation records ignored`; repair
  `WALGEN aborted WAL generation records ignored`; verbose per-table note);
  committed/in-progress/prepared/unknown ahead still fail typed
  `missing_generation` with status reason, malformed/conflicting duplicates
  still fail, and `WALGEN`/CURRENT stamp binding is unchanged. Repair plans
  from the active chain after ignored aborted ahead records (valid stamp
  no-op, missing/corrupt rebuilt from effective chain) and refuses unproven
  ahead records without writes. Tests: `pg_checksums_cli` **60 CLI + 17 unit**
  on macOS (**61 CLI + 17 unit** on Linux including the cfg-gated shim test;
  was 55/56 + 13), fmt/clippy/security-ratchet pass; new CLI tests cover
  explicit/crash-implicit abort pass + diagnostics, committed/recovery-
  in-progress/prepared/unknown/truncated/epoch-aliased refusal, aborted
  non-masking of committed/malformed/conflicting duplicates, and repair
  safe/refusal paths. Live Linux arm64 (`postgres:18 --network none`, W161
  pgrust artifact + fresh `pg_checksums` SHA-256
  `805e491af772d01ea86edba79c8647466d394a5361ce31674dc636ba679a8a6e`): real
  crash-killed uncommitted publish (committed gen 3, uncommitted gen 4..6
  publisher 758, `pg_xact` status 0 in-progress) after recovery; offline
  check exited 0 read-only with 3 aborted records ignored/3 bound/0 missing/
  0 bad, repair no-op exited 0 with ignored 3 and zero file changes; CLOG
  committed flip, prepared file, and missing `pg_xact` copies exited 1 typed
  with ignored 0; committed retry gen 6 check PASS; `W165_LIVE_RESULT: PASS`,
  evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w165-walgen-offline/`.
  Remaining limits: relies on cleanly stopped primary PGDATA `pg_xact` +
  `pg_control` (no WAL commit/abort epoch correlation), standby/PITR
  `DB_SHUTDOWNED_IN_RECOVERY` in-progress and prepared/subcommitted publishers
  stay conservative refusals, no true power-loss/torn-write lab (dm-flakey
  absent), multi-node fencing/scale soak/x86_64/archive-offsite-encryption
  and hosted workflow dispatch remain open.
- W188 update: extended offline publisher commit-status classification in
  `crates/bin/pg_checksums/src/{xact,wal,walgen,repair,main}.rs` (Cargo deps
  unchanged): (1) `DB_SHUTDOWNED_IN_RECOVERY` now trusts explicit complete
  `pg_xact` `COMMITTED`/`ABORTED` statuses while keeping in-progress recovery
  publishers `in-progress` fail-closed; (2) `wal.rs` validates and decodes
  standard PG18 `RM_XACT_ID` `COMMIT`/`ABORT`/`PREPARE`/`COMMIT_PREPARED`/
  `ABORT_PREPARED` records (payload layouts/subxacts/prepared header), fails
  check/refuses repair on malformed records (`Bad WAL transaction records`),
  and correlates bare 32-bit WAL xids only inside the full-xid `nextXid`/
  `oldestXid` window, after the latest `TABLE_DIR_GEN` LSN for that publisher
  fxid and (clean primary) at/before the shutdown checkpoint; terminal WAL
  records supplement missing/truncated CLOG and resolve prepared files, while
  CLOG-vs-WAL or WAL self-conflicts become explicit `unknown` failures;
  (3) complete `pg_subtrans` pages resolve `SUB_COMMITTED` parent chains
  (bounded/cycle-checked, committed/aborted/crash-abort; missing/truncated/
  invalid/unknown fail closed); (4) `prepared-file`-only missing-CLOG status is
  `in-progress`; all verdicts/errors/verbose ignored notes now include
  `[evidence: CLOG|WAL|CLOG+WAL|prepared-file|none]`. Committed/in-progress/
  prepared/unknown refusals, malformed/conflicting `TABLE_DIR_GEN` handling,
  `WALGEN`/CURRENT binding and zero-write repair refusal semantics are
  unchanged. Tests: `pg_checksums_cli` **68 CLI + 25 unit** on macOS
  (**69 CLI + 25 unit** on Linux incl. cfg shim test; was 60/61 + 17), fmt/
  clippy/security-ratchet pass; new CLI tests cover recovery state,
  WAL/prepared/subxact resolution, conflicts, missing/truncated CLOG with WAL,
  pg_subtrans resolved/missing, oldest/future fxids, malformed XACT check+
  repair refusal, and WAL/recovery-proven repair rebuilds. Live Linux arm64
  (`postgres:18 --network none`, W161 pgrust artifact + fresh `pg_checksums`
  SHA-256 `45fbd59e491351fe2d59407f185735bf7b2797a3833f9bcd3dcede40510186f5`):
  crash fixture (publisher 757, oldest 745/next 758, CLOG 0) check PASS
  read-only 3 ignored `[evidence: CLOG]` + repair no-op; recovery-state copies
  in-progress refusal, aborted ignored+repair no-op, committed refusal+zero-
  write repair; synthetic prepared fail-closed (check+repair zero writes);
  synthetic pg_subtrans committed refusal/aborted ignored/missing unknown;
  fresh explicit-rollback fixture real WAL `RM_XACT ABORT` record proved
  aborted with removed and truncated `pg_xact` (`[evidence: WAL]`), CLOG
  committed vs WAL abort conflict failed closed, and WAL-only repair restored
  the byte-identical effective `WALGEN`; `W188_LIVE_RESULT: PASS`, evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w188-pgchecksums-xact/`.
  Remaining limits: recovery/standby used `DB_SHUTDOWNED_IN_RECOVERY`
  state-patched copies of a real stopped PGDATA (real live standby stop
  now covered by W200 below; previously no separately built live
  hot-standby stop); recovery in-progress still fail-closed; WAL has no full
  xid so correlation uses `nextXid`/`oldestXid` + LSN ordering and rejects
  ambiguity; prepared-file contents/partial `pg_subtrans` pages are not
  parsed; true power-loss/dm-flakey, multi-node fencing/scale soak, x86_64/
  release and hosted Actions dispatch remain open.
- W124 update: fixed two offline-tool correctness gaps and re-ran the W120 live
  Linux validation with rebuilt workspace binaries on the W109 arm64 artifact:
  `pg_checksums` now skips pgrust `pgrcolumnar` per-table directories
  (`pgrc_<relfilenumber>`, temporary `pgrc_t<procno>_<relfilenumber>`) instead
  of treating their manifests/parts/sidecars/rowid files as 8 KiB heap pages,
  preserving heap/index block validation and never rewriting columnar files in
  `--enable`; live results: fresh cluster `--check` PASS (950 files/2875
  blocks/0 bad), heap + index + `pgrcolumnar` DML/`pgrc_flush` clean-shutdown
  cluster `--check` PASS (960 files/2884 blocks/0 bad, verbose mentions no
  `pgrc_` path), and a copy disable/enable round-trip rewrote 0 blocks while
  all 10 `pgrc_*` files stayed SHA-256-identical and rechecked PASS. Synthetic
  tests cover short/garbage columnar files, temporary/tablespace directories,
  and `--enable` byte preservation (W135 superseded the skip-only columnar
  behavior above with CRC/structure validation and v0.3 detection). `pg_waldump` now treats an all-zero
  trailing WAL range after the last record as clean end-of-WAL (exit 0) while
  retaining PG18 errors (exit 1) for nonzero trailing bytes, missing/truncated
  segments, and corrupt records; official PG18.7 exits 1 with `invalid record
  length ... got 0` on a stock zeroed tail, so the clean tail is a declared
  pgrust difference. Live results: fresh cluster bounded `--limit 1`/`--stats
  --limit 10` and unbounded `--stats`/record listing all exit 0 with empty
  stderr (24,833 records); after heap+columnar DML/`pgrc_flush`/clean shutdown
  bounded and unbounded reads exit 0 with empty stderr (25,235 records, 13
  `pgrc`); synthetic tests cover clean tail plus a nonzero trailing byte that
  must still fail. W135 closed the `pg_checksums` columnar gap: `--check` now
  validates pgrcolumnar table dirs read-only through `pgrc_format` CRC chains
  (CURRENT/manifest/parts/sidecars/sections/run files/runrev/rowid/segext/
  bankstats), skips recognized staging/aux files, refuses v0.3 `V1_MAGIC`
  with nonzero exit, and never mutates columnar files; live W135 PASS on fresh
  (950 files/2875 blocks) and heap+index+`pgrcolumnar` + by-reference archive
  (982 files/2903 blocks/34 columnar files/0 bad) clusters, with corrupt
  part/manifest/v0.3 copies each exiting 1. Remaining: no pgrust/native WAL
  replay drill (dump-level cross-verification added by W201 below); hosted
  release workflow/preflight with
  packaged binaries still unexecuted (W137 added `.github/workflows/release-dry-run.yml`
  branch dry-run path and shared `scripts/release/smoke_release_tarball.sh`,
  locally validated only; first hosted dry-run and tag-triggered runs remain
  pending).
- W126 update: added experimental `--source-guc NAME=VALUE` to
  `scripts/ops/pitr_drill.sh` (requires `--experimental-pgrust`, validated
  no-whitespace NAME=VALUE, applied via PGOPTIONS to source psql sessions only,
  dry-run reported, `source_gucs=N` in `PITR_DRILL_OK`) and extended
  `scripts/ops/test_pitr_drill.sh` to 44 offline cases. Extended
  `scripts/ci/live-pgrust-drills.sh --modes self-pitr` with (a) an extra
  database `self_pitr_extra` containing schema/sequence/table, 88 concurrent
  DDL+insert iterations during fresh `pg_basebackup`, post-backup
  `ALTER TABLE ADD COLUMN`/`CREATE TABLE`/data, and post-target exclusions
  (recovered 92 pre-target rows, columns, table and monotonic sequence state),
  and (b) a `pgrcolumnar` by-reference `pgrc_archive_parts` scenario using
  `--source-guc` for `reference`/`on`/`min_bytes=1` with an empty-spool base
  backup, 6 archived `.pgrc` parts fetched by `restore_command`, recovered 3
  rows/sum 6.0 with post-target excluded, plus a missing-archive-part negative
  (removed `.pgrc` parts exit 1 with fail-loud `FILE_REF ... is not available`).
  One live Linux arm64 Docker `postgres:18` run on the W109 artifact
  (`7b966c5883`, `postgres` SHA-256 `5cf8d182...`) passed 4 PASS / 0 FAIL /
  0 SKIP, gate/dry-run checks (`PASS_WITH_SKIPS` / `DRY_RUN`), and 44/44
  offline cases; no pgrust Rust change was needed. Still experimental
  small-scale evidence, not production PITR: extensions/tablespaces, large
  objects, long transactions, WALGEN/corrupted-part generation negatives,
  multiple promotions/timeline history, high-volume/concurrent columnar DML/
  compaction, fsync/power loss, archive retention/backlog/offsite/encryption,
  x86_64/release, and scheduled CI drills remain open (W141 later closed the
  multi-promotion/timeline-history and corrupted-part/truncated+garbage-WAL
  gaps and extended offline tests to 58 cases; WALGEN-stamp missing-generation
  remained open until W149 wired/live-validated it, and W143/W146 later closed
  the objects/tablespace/long-tx and full-feature library-extension gaps and
  extended offline tests to 79 cases);
  see `docs/production/pitr-pgrust-live-results.md`.
- W141 update: extended `scripts/ops/pitr_drill.sh` with `--target-timeline
  latest|N`, `--expect-timeline N` (verifies promoted timeline via
  `pg_walfile_name` and recovered history file(s)), experimental
  `--after-promote-sql`, and experimental `--promote-archive DIR` (promoted
  target archives timeline history + new-timeline WAL; reports `promoted_lsn`
  and `timeline` in `PITR_DRILL_OK`). Extended
  `scripts/ci/live-pgrust-drills.sh --modes self-pitr` with multi-promotion
  timeline history 1 -> 2 -> 3 from the same timeline-1 base backup and
  corrupted `.pgrc` archive-part, truncated WAL segment, garbage WAL segment,
  and missing-timeline-history negatives; `test_pitr_drill.sh` now has 58
  offline cases (was 44). One live Linux arm64 Docker `postgres:18` run on the
  W109 artifact (`7b966c5883`, `postgres` SHA-256 `5cf8d182...`) passed 4
  PASS / 0 FAIL / 0 SKIP (43 s), gate `PASS_WITH_SKIPS` (3/0/1), dry-run
  `DRY_RUN`, and 58/58 offline cases. Timeline-1 backup promoted to timeline 2
  with `--after-promote-sql` row and archived `00000002.history` + timeline-2
  WAL (`promoted_lsn=0/15012AF8`), then same base backup + merged archive
  recovered to timeline 3 with 4 rows and both parent/current history files;
  corruption negatives exited 1 with wrong-size/invalid-magic/does-not-hold/
  missing-timeline errors. No pgrust Rust change or recovery/archive bug found.
  Still experimental small-scale evidence, not production PITR: extensions/
  tablespaces, large objects, long transactions, WALGEN-stamp missing-
  generation negative, high-volume/MVCC/columnar loads, fsync/power loss,
  archive retention/offsite/encryption, x86_64/release, and scheduled CI
  drills remain open; see `docs/production/pitr-pgrust-live-results.md`.
- W143/W146 update: W143 extended experimental self-PITR with in-tree SQL-only
  extension `intagg`, large objects, long-running transactions, and relocated
  tablespace on a fresh default-feature Linux arm64 artifact (71 offline
  cases); W146 built a fresh `--features main_main/full` fast-profile artifact
  (`postgres` SHA-256 `bd9fc673...`) and added library-backed extension PITR
  (`pgcrypto` 1.4, `hstore` 1.8, `uuid-ossp` 1.1; table/custom function/btree+
  GIN indexes/post-target exclusion) plus `pitr_drill.sh
  --verify-extension NAME[=VERSION]` and `live-pgrust-drills.sh
  --require-library-extensions` (fail-closed; default artifact skips with
  exact `could not access file` detail). Full live `self-pitr` PASS 4/0/0
  (79 s), gate `PASS_WITH_SKIPS` 3/0/1, dry-run `DRY_RUN`, full
  `core,columnar,health,supervisor` smoke PASS 11/0/0, offline tests **79/79**
  (host and container); no pgrust Rust fix needed. W146 also investigated the
  WALGEN-stamp missing-generation negative and found `WalGen`/
  `missing_generation` + `XLOG_SMGR_TABLE_DIR_GEN` redo/description existed
  but no publish producer emitted the record and no catalog loader read
  `WALGEN` (subsequently wired by W149; see below). Still experimental
  small-scale evidence, not production PITR: other/`shared_preload_libraries`
  extensions, multiple/large tablespaces, multi-GB/import-export LOs, WALGEN
  hot-standby/scale validation, high-volume/MVCC/columnar scale, fsync/power
  loss, archive retention/offsite/encryption, x86_64/release, hosted CI
  wiring (W153 switched the experimental workflow artifact to full features +
  `--require-library-extensions`; hosted Actions execution remains blocked),
  and RTO/RPO remain open; see `docs/production/pitr-pgrust-live-results.md`
  (W143/W146/W149/W153 addenda).
- W149 update: wired the D3150 `WALGEN` generation stamp end to end: logged
  columnar publishes emit `XLOG_SMGR_TABLE_DIR_GEN` (`RM_SMGR`, info 0x80,
  `WalGen` payload) and write/replace `dir/WALGEN` via tmp + durable rename;
  catalog load validates `WALGEN` against manifests/parts/chain and fails
  loudly with typed `ERRCODE_DATA_CORRUPTED` (`missing_generation`, corrupt/
  truncated stamp, publisher/base mismatch). Legacy directories (manifests
  without `MANIFEST_RESERVED_WALGEN`, no format-version bump) keep `WALGEN`
  optional; stamped publishes require it. Unit coverage added in
  `pgrc_write`/`pgrc_wal`/`pgrc_am`/QA model. Live on a fresh Linux arm64
  fast-profile artifact: `pg_waldump` showed 10 `TABLE_DIR_GEN` records;
  `pg_basebackup` + PITR preserved `WALGEN` and a deleted `WALGEN` was
  rebuilt by redo; removed/truncated/missing-generation/removed-part
  negatives exited 1 with the typed refusals; existing `columnar,self-pitr`
  harness PASS 5/0/0 (70s). Experimental small-scale evidence, not production
  PITR: no live hot-standby/failover drill, no multi-table/DDL/TRUNCATE/
  power-loss soak, no repair path, and broader scale/extension/tablespace/
  archive/CI gaps remain; see
  `docs/production/pitr-pgrust-live-results.md` (W149 addendum).
- W153 update: built a fresh current Linux arm64 fast-profile artifact from
  `afc16a8350` (includes W149 WALGEN wiring) with all six binaries and
  `--features main_main/full` (`postgres` SHA-256 `4818f186...`; 48 extension
  controls; 96 s); live Docker `postgres:18` (official PG18.7 tools):
  experimental `self-pitr --experimental-pgrust-pitr
  --require-library-extensions` **PASS 4/0/0** (53 s), default gate
  `PASS_WITH_SKIPS` 3/0/1 (exit 3), dry-run `DRY_RUN` 1/0/3,
  require-without-experimental exit 2, full `core,columnar,health,supervisor`
  smoke **PASS 11/0/0**, offline tests **79/79**. Library extensions
  `pgcrypto` 1.4/`hstore` 1.8/`uuid-ossp` 1.1 verified (`extensions=3`),
  intagg/LO/long-tx/tablespace/timeline/columnar/by-reference and expected
  negatives green; WALGEN stamps present in source/basebackups and recovered
  through columnar PITR; no pgrust extension/PITR/columnar-WALGEN bug found
  and no Rust fix needed. `.github/workflows/experimental-live-drills.yml`
  now builds all six packages with `--features main_main/full`, checks
  extension controls, and passes `--require-library-extensions` in
  `self-pitr`; `scripts/ci/experimental_report.py self-pitr` fails closed if
  library-backed extension coverage was skipped (accepts W153 full report,
  rejects W149 default-feature report). Local actionlint/shellcheck/verify-all
  lanes pass; hosted Actions execution remains blocked (`Actions has been
  disabled for this repository`, HTTP 422) so no hosted run is claimed. Still
  experimental small-scale evidence, not production PITR: WALGEN hot-standby/
  streaming-failover/multi-table/DDL/power-loss/scale, other/
  `shared_preload_libraries` extensions, multiple/large tablespaces, multi-GB/
  import-export LOs, high-volume/MVCC/columnar scale, prepared/two-phase
  transactions, archive retention/backlog, ENOSPC/EIO/fsync/power loss,
  offsite/encryption, x86_64/release and RTO/RPO remain open; evidence under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w153-pitr-full/`; see
  `docs/production/pitr-pgrust-live-results.md` (W153 addendum).
- W152 update: added `scripts/replication/walgen_lifecycle_drill.sh` (with
  `--check`/validation cases in `scripts/replication/test_replication_drills.sh`,
  now 49 offline cases) and ran it live on Linux arm64 against the W149
  artifact (`postgres` SHA-256 `7ed600e6...`). Live PASS (18 stages): 5-table
  publish/flush/compact, ALTER ADD/DROP/RENAME COLUMN, TRUNCATE and ALTER TYPE
  relfilenumber changes, VACUUM FULL renumber, 4-round reclaim + DROP, clean
  and SIGQUIT crash restart (removed ddl_t WALGEN rebuilt by redo), 60
  `TABLE_DIR_GEN` records across 7 dirs in archived WAL matching WALGEN,
  official PG18 `pg_basebackup`/`pg_verifybackup` + pgrust hot-standby
  streaming of DDL/TRUNCATE/rewrite/VACUUM FULL/create+drop, pause/resume,
  SIGKILL/restart, four typed WALGEN recovery negatives (corrupt/removed/
  stale/missing-generation on a post-CHECKPOINT recovery copy with primary
  stopped; unaffected metrics readable), experimental promotion timeline 1->2
  with post-promote WALGEN writes/restart, default gated exit 3 and
  `--no-promote` exit 0. No pgrust Rust bug found; no Rust change. Still open:
  fsync/EIO/ENOSPC/power-loss fault injection, multi-node partition/fencing/
  automatic failover, scale soak, x86_64/release, scheduled CI wiring, WALGEN
  repair path; see `docs/production/pitr-pgrust-live-results.md` (W152
  addendum).
- W125 update: extended `scripts/replication/physical_failover_drill.sh` to
  verify `data_checksums=on` on primary/replica, record replica
  `pg_stat_wal_receiver` fields on success, and verify the post-promotion
  timeline bump (`pg_walfile_name()` TLI `N` -> `N+1`) with report fields;
  native behavior and the pgrust promotion gate (exit 3 by default) were
  preserved (`bash -n`, ShellCheck 0.12.0, both `--check` modes PASS). On a
  fresh Linux aarch64 `fast-profile` artifact (base `5ddf424028`, official
  PG18.7 tools) the experimental disposable pgrust promotion drill PASSed
  (`pg_promote(true, 90)` -> `t`, `pg_is_in_recovery()=false`, timeline 1 -> 2,
  post-promote write/read, matching checksums, `data_checksums=on`); native
  reference promotion PASSed, gated default exited 3, `--no-promote` PASSed;
  no pgrust Rust bug or Rust edit. Bounded sustained/reconnect/stress passed
  (multi-segment writes/checkpoints, replica restart, primary stop/restart
  reconnect, replica `SIGKILL` standby crash recovery, fenced promotion,
  official `pg_checksums --check` `Bad checksums: 0`, promoted standalone
  restart keeping timeline 2). Manual TLS verify-full + SCRAM
  streaming/promotion and an existing-primary passfile drill (cleanup `0|0`,
  no secret in report/output) passed. These remain experimental
  disposable-cluster characterization, not production failover evidence:
  promotion stays gated, HA fencing/split-brain, synchronous replication/
  RPO=0 (W140 later live-validated sync mode; see W140 update), long-duration/
  soak, x86_64/release, default-drill TLS options, CI wiring, and advanced
  logical features remain open; evidence outside repo
  under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w125-repl/`; see
  `docs/production/replication-live-results.md` and
  `docs/runbooks/replication-failover.md`.
- W127 update: added `--tls-scram` to
  `scripts/replication/physical_failover_drill.sh` (disposable self-signed
  cert in run dir, `hostssl` + `scram-sha-256` mode-0600 passfile,
  `sslmode=verify-full`, `hostnossl` rejected, TLS verified on
  client/replica/walsender/post-promote, no secret in argv/logs/report; native
  behavior/gating unchanged) and added gated
  `scripts/replication/ha_splitbrain_drill.sh` (live requires
  `--experimental-split-brain`, exit 3 otherwise; promotes pgrust standby while
  old native PG18 primary stays running/writable; records unfenced
  split-brain/no fencing resolution, timeline 1 vs 2 divergence/history,
  naive old-primary rejoin failure/rebuild requirement, rebuild from promoted
  pgrust node via official `pg_basebackup` + two-level native cascade, and
  bounded RPO/RTO under a small load with injected replication gap). Added 13
  offline cases in `scripts/replication/test_replication_drills.sh`
  (`bash -n`, ShellCheck 0.12.0, tests PASS). On the reused W125 Linux aarch64
  `fast-profile` artifact (official PG18.7; no replication Rust changes since
  artifact base) live runs PASSed: TLS/SCRAM experimental pgrust promotion
  (client/replica/walsender/post-promote TLSv1.3, timeline 1 -> 2), gated
  default exit 3, native reference PASS, macOS host native TLS smoke PASS
  (bash 3.2), and split-brain/fencing PASS (old primary accepted write id=1001
  after promotion, no automatic fencing/resolution; promoted timeline 2;
  naive rejoin failed with `End of WAL reached on timeline 1` / `new timeline
  2 forked off ... before current recovery point`; old watermark 140 vs
  promoted 120 rows -> 20 rows lost, 3048 B lag, RTO ~126 ms; rebuilt native
  standby from promoted pgrust + cascading native standby caught up; note
  native standby rebuilt from pgrust must match `max_worker_processes=16` vs
  native PG18 default 8). No pgrust recovery/walsender/promotion Rust bug was
  found; no Rust edit. These remain disposable-cluster experimental
  characterization, not production failover/fencing evidence: no
  quorum/STONITH/fencing/automatic failover/split-brain prevention, async
  RPO > 0 in the split-brain drill (no synchronous RPO=0 exercised there; W140
  later live-validated sync mode), one timeline chain, pgrust cascading standby
  untested, no high-load/real-partition/soak, no x86_64/release/CI wiring, and
  TLS cert rotation/mTLS/credential stores remain open; evidence outside repo
  under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w127-ha/`; see
  `docs/production/replication-live-results.md` and
  `docs/runbooks/replication-failover.md`.
- W142 update: extended `scripts/replication/sync_replication_drill.sh` with
  `--tls-scram` (disposable self-signed cert SAN IP:127.0.0.1, hostssl +
  scram-sha-256 mode-0600 passfile, sslmode=verify-full, hostnossl rejected,
  TLS verified via pg_stat_ssl on primary/replica1/replica2 clients, both
  walsenders and post-promote; no secret in report/log/argv, removed with run
  dir), `twophase_sync` (`PREPARE TRANSACTION` and `COMMIT PREPARED` block on
  `SyncRep` with s1 paused and complete on resume; dead s2 blocks `PREPARE
  TRANSACTION` on `SyncRep` until cancel warning, local prepared state rolled
  back after restoring s1), and bounded `high_load_sync` (concurrent psql
  commit workers, per-commit latency/throughput, all acked rows verified on
  primary+s1 with matching checksum and `sync_state=sync`; 2000 ms average
  sanity bound, not a production SLA). Report adds
  `production_supported=false`/`tls`/`two_phase`/`high_load`; 4 new offline
  tests (23 total). Wired `sync-rep` job + `workflow_dispatch` input
  `sync_rep` into `.github/workflows/experimental-live-drills.yml` (offline
  tests, default trust drill, experimental `--tls-scram` drill in
  `postgres:18 --network none`, logs only, run dir/cert/key/passfile removed)
  and `sync-rep`/`sync-rep-tls` fail-closed validators in
  `scripts/ci/experimental_report.py`. Live on reused W140 Linux aarch64
  artifact (official PG18.7, no Rust change): offline 23/23; trust sync drill
  PASS exit 0 (10 steps; high-load 4x25=100 acked, 64 ms, 1562.5/s, latency ms
  min 0.066/avg 0.299/p95 0.923/max 2.160, checksum
  `100:6df89a1cf3906d84f616a01da2be22bf`); `--tls-scram` PASS exit 0 (11
  steps; TLSv1.3 client/replica1/replica2/walsender/post-promote, non-SSL
  rejected; high-load 100 acked, 60 ms, 1666.7/s, min 0.101/avg 0.405/p95
  1.033/max 1.708); report validators, `script-lint`, `script-dry-runs`,
  actionlint PASS; cleanup `LEFTOVER=0`, no secret markers. Drill-only fixes
  (no pgrust bug): 2PC prepare local-state check replaced with row
  invisibility (C MarkAsPrepared-then-SyncRepWait), COMMIT PREPARED sent as a
  single psql statement (SET+COMMIT PREPARED in one -c is an implicit
  transaction block), promoted-node TLS probes use shared client env, W140
  acked-row query narrowed to 400..403. Still experimental disposable
  safety/semantics evidence, **not** production HA/failover or performance:
  HA fencing/quorum manager/automatic failover, long soak/network
  partitions/power-loss, x86_64/release, pgrust primary -> native PG18 sync
  standby, pgrust cascading sync standby, repeated timeline chains, cert
  rotation/mTLS/credential stores, and hosted `sync-rep` CI dispatch remain
  open; evidence outside repo under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w142-syncrep/`; see
  `docs/production/replication-live-results.md`.
- W148 update: extended `scripts/replication/sync_replication_drill.sh` with a
  bounded sustained soak (`--soak-seconds` default 30, 0 disables or 5..120;
  `--soak-workers` default 4, 1..8) that runs concurrent persistent-psql
  `synchronous_commit=on` workers, records client per-commit latency
  min/avg/p50/p95/p99/max and throughput, fails on worker errors/timeouts,
  and verifies every acknowledged row on primary + sync standby with matching
  count/checksum and `sync_state=sync`. During the soak it injects a sync
  standby `SIGSTOP` pause and a kill/restart, requiring queued `SyncRep`
  waiters to release without losing acked rows, and asserts a
  `statement_timeout='200ms'` commit probe still blocks on `SyncRep` per C
  semantics before committing/applying on resume. Added `--replica-flavor
  native` (official PG18 standby binaries from `--pg-bin`; pgrust primary ->
  native PG18.7 synchronous standby) with native recovery GUCs
  (`max_worker_processes=32`, `max_wal_senders=10`, `max_replication_slots=10`,
  `max_prepared_transactions=10` because the pgrust primary's pg_control
  records `max_worker_processes=16`) and descendant-inclusive `pids_of` so
  native child processes that rewrite argv (e.g. `walreceiver`) are
  paused/killed with the postmaster. Report adds `replica_flavor`,
  `replica_version`, and `soak` fields; `--check` prints the flavor/soak plan.
  Offline tests extended to 30 (was 23). `.github/workflows/experimental-live-drills.yml`
  sync-rep job adds a cross-flavor native standby run and a fail-closed soak /
  cross-flavor evidence validation step (actionlint/YAML local PASS; hosted
  dispatch still blocked/not run). Live on the reused W140 Linux aarch64
  artifact copied to `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w148-syncrep/`
  (official PG18.7, no Rust change/bug found): offline 30/30 in `postgres:18
  --network none`; default trust drill PASS exit 0 (11 steps; soak 30s x 4 =
  21,976 acked, 29,195 ms, 752.7/s, latency ms min 1.561/avg 3.829/p50
  3.189/p95 4.931/p99 6.560/max 1536.407, checksum
  `21976:13d04245c26242cdd10bfe20f07311d1`); `--tls-scram` drill PASS exit 0
  (12 steps, TLSv1.3 everywhere + 2PC + soak: 23,727 acked, 29,521 ms,
  803.7/s, min 1.534/avg 3.597/p50 2.971/p95 4.757/p99 6.245/max 1560.926,
  checksum `23727:49d22484471db0e63dd93aa7ec3a3434`); `--replica-flavor
  native` PASS exit 0 (11 steps, pgrust primary -> PG18.7 standby: 18,711
  acked, 29,811 ms, 627.7/s, min 1.642/avg 4.654/p50 3.767/p95 7.185/p99
  9.567/max 1524.626, checksum `18711:228eb0060d67bc7c2cb3050e140ef76b`);
  all runs had `worker_errors=0`, queued SyncRep waiters 5 (pause) / 4
  (kill/restart) released, `statement_timeout_ignored=true`, all acked rows
  present primary+standby, `sync_state=sync`, and prior scenarios still PASS.
  Script-only fixes (no pgrust Rust bug): native recovery GUCs, descendant
  `pids_of`, soak marker escaping (`\echo` turned into ESC by double-quoted
  printf), statement_timeout probe. Still experimental disposable
  safety/semantics evidence, **not** production HA/failover or SLA evidence:
  HA fencing/quorum manager/automatic failover, long-duration (hours/24-72h)
  soak, real network partitions/netem/multi-host latency, power-loss/fsync
  fault injection, x86_64/release/full-feature artifacts, pgrust cascading
  sync standby, repeated timeline/failover chains, cert rotation/mTLS, and
  hosted `sync-rep` CI dispatch remain open; evidence under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w148-syncrep/`; see
  `docs/production/replication-live-results.md`.
- W150 update: extended `scripts/replication/sync_replication_drill.sh` with
  `--cascade` (+ `--cascade-port`, default 55455; primary -> sync s1 ->
  cascading s3 served by s1's walsender) and `--promotion-chain` (rebuild s3
  from promoted timeline-2 s1 with official `pg_basebackup`+`pg_verifybackup`,
  attach as sync standby, write acked rows, promote s3 to timeline 3, verify
  acked rows/full-table checksum preserved, clear copied sync names, verify
  TLS across the chain). Live on the reused W140 Linux aarch64 artifact
  (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w150-syncrep/`, official
  PG18.7, no Rust change/bug found): offline tests **34/34** in `postgres:18
  --network none`; trust 120 s soak x4 **87,435 acked, 729.4/s, p50/p95/p99
  3.389/6.397/9.413 ms**; TLS/SCRAM 60 s soak x4 **45,992 acked, 771.9/s,
  p50/p95/p99 3.117/5.974/8.908 ms**; native PG18.7 standbys 30 s soak x4
  **23,210 acked, 781.1/s, p50/p95/p99 3.018/5.064/7.055 ms**; all 0 worker
  errors, all acked rows primary+sync standby, pause/restart SyncRep waiters
  5/4 released, statement_timeout ignored. Cascade in all runs: s3 streaming
  from s1 not primary; s1 sync names `s3` still yields cascading walsender
  `sync_priority=0`/`sync_state=async` (C synchronous cascade disallowed);
  acked rows `600..604` checksum
  `5:51020af811a876a017378d48e5a69a6f`; s1 replay paused -> primary
  `remote_apply` blocked on `SyncRep` while s3 received/applied row 603 and s1
  did not; dead s3 did not block primary sync row 604; restarted s3 caught up;
  s3 followed promoted s1 to timeline 2 and applied row 421. Promotion chain:
  rebuilt s3 from promoted s1, `sync_state=sync`, acked rows `700..703`,
  timeline 2->3, checksum preserved (trust
  `87562:0b00f064d42f86686f1019a5811aa52f`, TLS
  `46119:30d604d1ff43265abda8f64ea5f12453`, native
  `23337:f2699ecf420f8385d4927db091319a84`), copied sync names blocked row
  704 on `SyncRep` until cleared then rows 704/705 committed; TLSv1.3
  verified on cascade client/cascading walsender, chain walsender and
  timeline-3 client. Report adds `cascade`/`promotion_chain` fields;
  `experimental_report.py` sync-rep/sync-rep-tls fail-closed validators and
  `.github/workflows/experimental-live-drills.yml` sync-rep trust/TLS/native
  runs updated for cascade+chain (actionlint/YAML local PASS; hosted dispatch
  still pending). Script-only change; no pgrust Rust bug found. Remaining:
  HA fencing/quorum manager/automatic failover, hours/24-72h soak, real
  partitions/netem/multi-host latency, power-loss/fsync faults,
  x86_64/release/full-feature artifacts, arbitrary-length promotion chains,
  cert rotation/mTLS/credential stores, hosted `sync-rep` dispatch.
- W156 update: extended `scripts/replication/sync_replication_drill.sh` with
  `--partition-proxy` (Perl-core disposable TCP proxy
  `scripts/replication/tcp_partition_proxy.pl`; SIGSTOP freeze, SIGUSR1 drop/
  reject, SIGUSR2 resume, per-direction delay; no kernel privileges, works
  under `postgres:18 --network none`, TLS end-to-end) and `--cert-rotation`
  (requires `--tls-scram`; disposable CA/leaf/client trust bundle rotation via
  `pg_reload_conf`/SIGHUP + `openssl s_client -starttls postgres` serial/
  fingerprint/not_after verification, old-session survival, old-CA rejection,
  walsender reconnect, SCRAM password/passfile rotation with old-password
  rejection and log secret scan). Live on reused W140/W150 Linux aarch64
  artifact (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w156-syncrep/`,
  official PG18.7, no pgrust Rust bug found; TLS reload works and preserves
  established sessions): offline tests **60/60**; trust 20 ms proxy +
  cascade/chain + 10 s soak PASS (15 steps, proxy acked rows
  `500,510,511,512` checksum `4:269fb4092f6d6c114573d317eac20ecf`, freeze/drop
  commits blocked on `SyncRep`, old primary local row 511 writable while s1
  stayed in recovery with `automatic_failover=false`/`automatic_fencing=false`,
  reconnect/catch-up/resume PASS, latency 20 commits p99 88.294 ms, soak 237
  acked/0 errors); TLS/SCRAM 50 ms proxy + cert rotation + cascade/chain + 10 s
  soak PASS (17 steps, cert serial `1001->2002`, old CA rejected, old session
  same backend pid preserved/row 480, walsender reconnect TLSv1.3, SCRAM old
  rejected/new accepted, passfile mode 0600, acked rows `480,481,482`, proxy
  latency p99 152.191 ms, soak 91 acked/0 errors, no secret in logs). Report add
  `partition_proxy`/`cert_rotation` fields; `experimental_report.py` and
  workflow sync-rep TLS run fail-closed on them. Script-only fixes: passfile
  proxy-port entry, credential DDL statement-log suppression, soak drain
  monitor under continuous delayed workers. Remaining: HA fencing/quorum/
  auto-failover, hours/24-72h soak, real multi-host/netem network, power-loss/
  fsync faults, external PKI/HSM/mTLS/credential stores, x86_64/release/full
  features, arbitrary chain lengths, hosted `sync-rep` dispatch.
- W163 update: added `scripts/replication/ha_quorum_drill.sh` (gated
  `--experimental-ha-quorum`, default exit 3, `--check`) and
  `scripts/replication/quorum_witness.pl` for experimental single-host
  quorum+fencing coordinator characterization: 3 localhost TCP witnesses with
  file-backed state (not Byzantine/network-partition consensus), lease epoch 1
  majority + sync acked rows 900/901, proxy partition + witness minority 1/3
  refusing primary renewal and epoch 2 promotion (`NO_MAJORITY`, gated, no new
  timeline), stale epoch 1 refused by all witnesses (`STALE_EPOCH`, 0/3, no
  new timeline), 2/3 majority epoch 2 grant, manual SIGSTOP fence of old
  primary before `pg_promote` with fenced write probes rejected (no
  dual-writable accepted rows), timeline 1->2 preserving acked rows/checksum
  and excluding canceled SyncRep local-only row 902, clearing copied sync
  names, and rebuild/rejoin via official `pg_basebackup`+`pg_verifybackup`
  async->sync with new sync rows 910/911/912 + final checksum matched. Report
  adds lease epochs/quorum votes/fence/promotion reasons/old-new timeline/
  acked-local rows with `automatic_failover=false`,
  `automatic_fencing=false`, `production_supported=false`;
  `scripts/ci/experimental_report.py ha-quorum` fail-closed validator +
  `scripts/replication/test_ha_quorum_report.py` 13 Python tests (tamper
  rejection); `test_replication_drills.sh` 75 offline tests (+10);
  experimental workflow adds gated `ha_quorum` input/job (actionlint PASS).
  Live on reused W140 Linux aarch64 artifact in `postgres:18 --network none`
  (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w163-ha-quorum/`): live drill
  PASS exit 0 (8 steps), report validator PASS, 8 tampered live-report
  mutations rejected exit 1, offline 75/75 host+container, Python 13/13; no
  pgrust Rust bug/fix. Remaining production gap unchanged: single-host
  simulation only, no multi-host network/quorum consensus, no STONITH/hardware
  fencing/automatic failover/quorum manager, no power-loss/fsync faults,
  hours/24-72h soak, real multi-host latency, external PKI/HSM/mTLS,
  x86_64/release or hosted workflow dispatch.
- W167 update: added `scripts/replication/network_partition_drill.sh` (gated
  `--experimental-netns-partition`, default exit 3 no temp dirs/namespaces,
  `--check`, bounded timeouts/cleanup of processes/iptables/qdisc/netns/veth,
  JSON report), `scripts/replication/network_partition_image.Dockerfile`
  (digest-pinned PG18.7 `postgres@sha256:5bf055c7...` + `iproute2` 6.15.0,
  `iptables` 1.8.11 nf_tables, `nftables` 1.1.3, `procps` 4.0.4),
  `scripts/ci/experimental_report.py netns-partition` fail-closed validator,
  `scripts/replication/test_netns_partition_report.py` 10 Python report tests,
  +11 offline tests in `test_replication_drills.sh` (86 host/85 container;
  Python report case skipped in image without python3), and optional gated
  `netns_partition` input/job in `.github/workflows/experimental-live-drills.yml`
  (actionlint PASS; hosted dispatch pending). Feasibility probe on privileged
  OrbStack kernel 7.2.12-orbstack aarch64: `ip netns add`, veth across netns,
  loopback, `tc netem delay/loss/reorder`, `iptables` (nf_tables) and `nft`
  DROP all work; stock `postgres:18` lacks ip/tc/iptables/nft; `--user
  postgres --cap-add SYS_ADMIN/NET_ADMIN` has `CapEff=0` and netns/veth denied,
  so container runs privileged root for netns/qdisc/iptables then drops to
  postgres via `setpriv` for DB processes. Live reused W140 Linux aarch64
  artifact (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w167-netns/`):
  baseline sync rows 100..119 checksum `20:090506...` avg 1.367 ms; netem
  25 ms bidirectional rows 200..219 checksum `20:8686b8...` latency
  min/avg/p50/p95/p99/max 51.904/54.934/54.187/60.002/61.317/61.317 ms
  (delta +53.567 ms, qdisc packets 47/63); iptables INPUT/OUTPUT DROP rules
  blocked standby TCP (probe timeout), sync row 300 waited 1029 ms on
  `SyncRep`, canceled with C warning and local-only commit (no silent ack),
  local-only row 301 committed while standby in recovery, walsender timed out
  pid 1064; restore reconnected new pid 1090 in 1054 ms, catch-up 11 ms,
  acked rows `40:f1e6d8...` preserved, local-only `300,301` replicated
  `2:c71257...`, resumed sync rows `400,401` `2:538d20...` acked, final
  checksum `45:78929e...` over 45 rows matched, cleanup complete. Report
  validator PASS, 15 tamper mutations rejected exit 1; no pgrust Rust bug/fix.
  Remaining production gap: this is single-host Linux network namespaces
  inside a disposable privileged container/VM only — not multi-host physical
  network/clocks/asymmetric routes, not production latency/SLA, no long
  loss/corruption/reorder/blackhole soak, no automatic failover/fencing/
  quorum/multi-host consensus, no power-loss/fsync, external PKI/HSM/mTLS,
  arbitrary chains, x86_64/release or hosted workflow dispatch; promotion
  remains gated/experimental and native PostgreSQL 18 remains the source of
  truth.
- W159 update: extended `scripts/replication/sync_replication_drill.sh` with
  `--partition-failover` (requires `--partition-proxy`) and
  `--failover-fence-policy unfenced|stop`: fresh partition-triggered
  failover/split-brain/rejoin/rebuild chain under synchronous replication.
  Proxy drop blocks a sync commit on `SyncRep` (canceled; C cancel completes
  row 802 locally without sync ack), old primary accepts local-only rows
  810/811 (unfenced) or is manually SIGSTOPped with `stop` (manual drill
  policy, not automatic fencing); s1 promotes to TLI2 while old primary stays
  TLI1; acked rows 800/801 checksum preserved on promoted, local-only rows
  absent; copied `synchronous_standby_names` blocks/cancels row 803 until
  cleared; old primary wiped and rebuilt from promoted s1 via official
  `pg_basebackup`+`pg_verifybackup`, rejoins async then sync with divergence
  excluded and full checksum matched; new sync rows 820..822; second
  promotion to TLI3 preserves acked rows 800/801/820/821/822 + checksum and
  clears copied sync names on rebuilt node (row 823 cancel-local, post rows
  824/825). Live on reused W140/W150 Linux aarch64 artifact
  (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w159-syncrep/`, official
  PG18.7, no Rust bug found): offline tests **65/65**; trust 20 ms proxy +
  partition-failover + cascade/chain + 10 s soak PASS 16 steps; TLS/SCRAM +
  cert rotation + 50 ms proxy + partition-failover + cascade/chain + 10 s soak
  PASS 18 steps (rejoin walsender + second-promote client TLSv1.3, no secret
  leak); stop-policy trust run PASS 12 steps. Report adds fail-closed
  `partition_failover` block; `experimental_report.py` and workflow sync-rep
  trust/TLS runs updated; native run unchanged. Remaining: automatic
  fencing/quorum/leader election/auto-failover, hours/24-72h soak, true
  power-loss/fsync faults, real multi-host network/netem latency, arbitrary
  chain lengths, external PKI/HSM/mTLS credential stores, x86_64/release/CI
  dispatch.
- W140 update: live-validated synchronous replication on a fresh Linux
  aarch64 `fast-profile` artifact (official PG18.7 tools, artifact under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w140-syncrep/`): pgrust
  primary -> two pgrust standbys and native PG18 primary -> pgrust sync
  standby. Added `scripts/replication/sync_replication_drill.sh`
  (`--check` + live report; covers config syntax/range validation, `FIRST 1`
  priority takeover, `ANY 1`/`ANY 2` quorum, `remote_apply` vs `on` with
  `pg_wal_replay_pause()`, `SyncRep` wait/cancel warning, dead sync standby
  blocking without silent RPO>0 success, promotion preserving acked commits
  with timeline bump and sync-state reset, and clearing copied
  `synchronous_standby_names` on the promoted node) plus 6 offline tests (19
  total in `test_replication_drills.sh`). Rust edits were comment corrections
  in `xact`/`twophase`/`checkpointer`/`walsender` plus re-arming syncrep's
  per-session takeover log on a reused walsender thread with a unit test; no
  wait-queue/release/config safety bug was found. The RPO=0 property for
  acknowledged commits under sync config was demonstrated on disposable
  clusters; production HA/automatic failover/fencing/quorum manager,
  high-load/soak, x86_64/release, TLS/cert rotation, and CI wiring remain
  open/NEEDS-VERIFICATION. Evidence outside repo under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w140-syncrep/`; see
  `docs/production/replication-live-results.md`.
- W87 update: fixed three pre-existing code-level test failures: `gravity_fn`
  `t_tiers::lints` (rustfmt-moved allocation tags accepted within the
  allocation's balanced expression, generator tags after rustfmt, hand-written
  tags added; all 9 `t_tiers::` tests pass), `planner`
  `plan_shapes::rider_order_matches_pg_proc_and_lowerv4` (current
  `gravity/lowerv4_vocab/src/fold.rs` path/pins and multi-line aggregate table
  parsing), and macOS `pagepool` `tests::pool_kernels` (Rust TLS is destroyed
  before pthread-key destructors on macOS; `Shelf` now flushes via `Drop` and
  releases its stats slot, 12/12 `pagepool --lib` tests pass). Merged with
  W85/W86 (`Addr::from_fn` 1,621 catalog entries and W86 safe shim helpers
  preserved); merged security baseline `unsafe_count=16323`. Details in
  `docs/production/unsafe-audit-pilot.md`.
- W89 update: fixed the pagepool small-tier thread-exit TLS ordering failure
  exposed by hosted quality-gates run `51079563893` (`pagepool-tsan` lib
  `--features global`: `small.rs` pthread-key `at_exit -> abandon ->
  shelf::flush_shelf -> SHELF.with` after `Shelf` TLS destruction). The
  pthread-key hook is replaced by Rust TLS `HeapExit::drop`, `abandon` no
  longer touches shelf TLS, exiting run homing uses the shared stats slot, and
  shelf operations fall back to central lists after `Shelf::drop`; adjusted
  `global_alloc::allocation_after_the_exit_destructor` covers late pthread-key
  allocations. macOS `--lib --features global` (14 tests, 5 runs),
  `global_alloc` (10 tests), Docker Linux arm64 TSan `lib` (14) and
  `global_alloc` (10), and the full Docker TSan 34-target lane (59 passed,
  0 failed, 55 ignored) pass; unsafe baseline 16323 -> 16319 (pagepool 307 ->
  303). Details in `docs/production/concurrency-quality-gates.md`.
- W19 update: nightly also runs a `native-pg18-drills` job (Ubuntu 24.04,
  45 min) that executes the native PostgreSQL 18 reference drills in the
  official `postgres:18` Docker image; see §(d). It does not build or run
  pgrust, and live pgrust drills remain unwired.
- W23 update: a separate macOS nightly static-gate workflow
  `.github/workflows/macos.yml` runs on GitHub-hosted `macos-15` (Apple
  Silicon / arm64, nightly + `workflow_dispatch`, 25 min). It runs the fast
  Python/doc static lanes and `/bin/bash -n`/`py_compile` checks under the
  stock macOS bash 3.2 toolchain; see §(d).
- W29 update: a weekly Linux live smoke workflow
  `.github/workflows/live-smoke.yml` (Ubuntu 24.04 x86_64, weekly +
  `workflow_dispatch`, 60 min) builds pgrust with `--profile fast-profile`
  (default features) and runs `scripts/ci/live-pgrust-drills.sh` with
  `--modes core,columnar,health,supervisor`; see §(d). Live pgrust drills are
  now partially CI-wired; backup-restore, replication, PITR/self-pitr, upgrade,
  and soak remain unwired in `live-smoke` (W134 later adds a separate
  experimental workflow for self-PITR/replication/HA), and the workflow has
  not yet executed on GitHub Actions.
- W42 update: a local Linux arm64 (Debian 12 bookworm, glibc 2.36, Rust
  1.96.0) container build of `fast-profile` default features and live
  `scripts/ci/live-pgrust-drills.sh` run (`core,columnar,health,supervisor`)
  passed 11 PASS / 0 FAIL / 0 SKIP; see
  `docs/production/linux-build-live-results.md`. The workflow command list
  worked unchanged, but GitHub Actions execution and Linux x86_64 remain
  unvalidated.
- W48 update: a local Linux arm64 container build of `fast-profile` with the
  shipped `main_main/full` feature set passed (108 s, 0 errors) and live
  smoke passed 11 PASS / 0 FAIL / 0 SKIP; `euc_kr` conversion, `pgcrypto`,
  the 41 contrib SQL extensions and Snowball now work, while
  `injection_points` is still absent from full and requires a
  `PGRUST_TEST_MODULES=1` test build; see
  `docs/production/full-feature-build-results.md`. Release/dist, x86_64 and
  GitHub Actions execution remain unvalidated.
- W49 update: a local Linux arm64 `fast-profile` + `main_main/full` run of the
  112-test SQL regression selection in `postgres:18` produced **99 PASS / 13
  FAIL / 0 skipped**; `euc_kr` passes on the full build and the remaining 13
  failures match the W41 categories with no new Linux-only failures; see
  `docs/production/sql-regression-linux-full-results.md`.
- W50 update: a local Linux arm64 full 510-test isolation schedule in
  `postgres:18` against the `main_main/full` + `PGRUST_TEST_MODULES=1` artifact
  passed **510/510**, recovering all six `pgrc-*` specs blocked by missing
  `injection_points` (16/16 runnable explicit pgrc selection; two variant-only
  specs skipped honestly); see `docs/production/isolation-linux-results.md`.
- W53 update: `docs/production/regression-divergence-policy.md` formalizes the
  13 SQL regression divergences and owner-decision statuses; new
  `scripts/ci/linux-full-regress.sh` encodes the W42/W48/W49/W50 Docker
  commands as a repeatable `--modes build,smoke,sql,isolation` orchestrator
  (SQL lane policy gate allows only the 13 known tests and fails on unexpected
  failures/error markers), and new `.github/workflows/linux-regress.yml`
  schedules it weekly with split build/smoke, SQL, and isolation jobs. **Not
  yet executed on GitHub Actions**; local evidence remains W42/W48/W49/W50
  (Linux arm64 Docker only). Linux x86_64, runner disk/time limits, and the
  moving `postgres:18` tag vs the exact PGDG `libpq` pin remain unvalidated.
- W178 update: added reusable disposable Docker observability drill
  `deploy/monitoring/live_observability_drill.sh` + helper/offline tests
  (`scripts/ops/test_observability_live_drill.sh`, 8 cases) and
  `deploy/monitoring/tests/alerts_unit_tests.yml` (promtool unit tests for all
  39 alerts + healthy baseline), wired the new shell test and
  `deploy/monitoring/tests` unittests (12 tests) into
  `verify-all.sh --lane script-dry-runs`. Live local Linux arm64 pass on the
  W168 artifact validated default-off, mTLS native `/metrics`/`/v1/status`
  with rejections, workload, healthcheck 0/2, watcher, `postgres_exporter`,
  Prometheus 3.17.0 mTLS scrape/query/stability (26 native + 10 SQL names,
  0 alerts, 39 rules loaded), down-state `up==0`/pending
  `PgrustInstanceDown`, and fixed `healthcheck.sh` wrapper-PID selection;
  evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w178-observability/`
  and `docs/production/observability-live-results.md` W178. Still local Docker
  only: no real `node_exporter` textfile scrape, Alertmanager notification,
  standby replication positive metrics, dashboards, x86_64 or hosted CI.
- W182 update: added `scripts/ops/backup_cadence.sh` (scheduled backup-set
  discovery/checksum/metadata/offsite/manifest/encryption-policy/RPO/retention
  verification, optional recorded `restore_drill.sh` restore from verified
  offsite copy with wall-clock RTO, deterministic JSON/Markdown reports,
  append-only fsynced JSONL history, fail-closed negatives, no passphrase in
  argv/logs/reports), hardened `deploy/backup/` systemd service/timer examples
  (daily backup+verify-only, weekly restore drill, `Persistent=true`,
  `ProtectSystem=strict`/`ReadWritePaths`/`PrivateTmp`/`NoNewPrivileges`,
  env/key-file pointers only), cron examples and cadence docs in
  `docs/runbooks/backup-restore-pitr.md`, and 49-case offline
  `scripts/ops/test_backup_cadence.sh` wired into `script-dry-runs`. Local
  Linux arm64 Docker (`postgres:18 --network none`, non-root `postgres`,
  official PG18.7 + OpenSSL 3.5.10) live run: 3 encrypted gzip:6 backups with
  `--keep 2 --offsite-keep 2` (2/2 sets local+offsite), verify-only PASS
  (RPO 0 s, retention 2/2, manifest verified), full offsite restore PASS
  (explicit 2 tables/2 checksums/1 SQL, `restore_seconds=rto_seconds=4.518`,
  history 2 lines, temp cleaned), 9/9 negatives fail closed (stale, local/
  offsite tamper, missing checksum/meta/offsite, manifest unverified, wrong
  key, restore assertion failure), no secret/plaintext leak; `systemd-analyze
  verify` PASS with no warnings in disposable Debian bookworm (systemd 252.39)
  container (units not installed/enabled/timer-fired). Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w182-backup-cadence/`.
  Remaining: external/versioned/immutable offsite transport, PITR/WAL-archive
  cadence + history, HSM/KMS/envelope + key rotation/AEAD, WAL/basebackup/
  globals encryption/offsite, production-scale restore timing, central
  history shipping/alerting, hosted CI/systemd timer execution, x86_64.
- W203 update: added operator-command `kms-envelope` encryption
  (`--encrypt kms-envelope`, `--kms-wrap-command`/`BACKUP_KMS_WRAP_COMMAND`,
  `--kms-key-id`/`BACKUP_KMS_KEY_ID`, random DEK, wrapped_dek metadata,
  AES-256-CBC via private `-pass fd:3`), KMS unwrap restore options in
  `restore_drill.sh` and `backup_cadence.sh`, atomic local DEK rekey script
  `scripts/ops/rekey_backup_envelope.sh`, local immutable/WORM-style offsite
  mode in `backup_logical.sh` (`--offsite-immutable`: 0444 files + fsync +
  append-only `immutable-manifest.tsv` format
  `pgrust-immutable-offsite-manifest-v1`, conflicting hash refused,
  `--offsite-verify-immutable` standalone fail-closed verification,
  `--offsite-chattr` honest warning fallback, prune refusal/readonly skip),
  readonly-aware cadence verification, `deploy/backup/pgrust-backup.env.example`
  options, and 68-case offline `scripts/ops/test_backup_immutable_kms.sh`
  (existing 39-case `test_backup_encryption.sh` and 49-case
  `test_backup_cadence.sh` still pass). Native PG18 `postgres:18 --network none`
  arm64 live run passed KMS-envelope+immutable offsite backup, verify-immutable,
  cadence verify-only, restore from 0444 offsite with separate unwrap command
  (4 tables/2 checksums/2 SQL-LO checks, `RESTORE_DRILL_OK`), rekey key1->key2
  with unchanged ciphertext/.sha256 + old-key failure + new-key restore, 12
  fail-closed negatives, chattr unavailable warning fallback, and no
  DEK/plaintext/stderr leak; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w203-backup-immutable-kms/`.
  Remaining: local immutable mode is not cloud object-lock/WORM or remote
  offsite transport; KMS hook has no built-in external KMS/HSM client/key
  policy/AEAD; rekey only rewrites local `.meta` (refuses immutable-manifest
  targets; no ciphertext rewrite); scheduled cadence units/timer firing
  unchanged; WAL archive/basebackup/globals encryption/offsite open.
- W210 update: added `scripts/ops/wal_archive_crypt.sh` (`push`/`fetch`/
  `verify`/`--verify-archive`, `--check`/`--dry-run`, rc2 usage/rc1 failure) for
  PostgreSQL `archive_command`/`restore_command`: streamed OpenSSL AES-256-CBC
  + salted PBKDF2-HMAC-SHA256 passphrase encryption (no plaintext temp,
  passphrase never printed/in argv/logs/manifest), accepted completed WAL
  segments/timeline `.history`/PG18 `.backup` history files, `.partial`/
  traversal/non-WAL refusal, atomic no-overwrite `<name>.enc` + fsync,
  `wal-archive-manifest.tsv` (`pgrust-wal-archive-manifest-v1`, plaintext/
  ciphertext SHA-256/bytes), idempotent identical re-push, fail-closed
  conflict/orphan/symlink/passphrase checks, verified atomic decrypt-to-target
  fetch with offsite fallback, read-only verify with unexpected-file/immutable
  manifest checks, and optional `--offsite-dir --offsite-immutable` 0444
  objects + append-only `immutable-manifest.tsv`
  (`pgrust-wal-archive-immutable-manifest-v1`, `--offsite-prune` refused,
  `--offsite-chattr` honest fallback). 124-case offline
  `scripts/ops/test_wal_archive_crypt.sh` passes; bash -n/shellcheck clean.
  Native PG18.7 `postgres:18 --network none` non-root arm64 live run passed
  source encrypted archive_command + immutable offsite (5 objects, 0444,
  verify entries=5), two time-target PITR restores from fresh targets with
  `restore_command` (markers included/excluded, promoted timeline 2,
  checkpoint), wrong-passphrase/corrupt/missing restore + verify/fetch
  negatives, writable immutable offsite verify refusal, and secret sweep;
  evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w210-wal-archive-crypt/`.
  Remaining: passphrase-only (no KMS/HSM hook, AEAD/MAC, or automatic
  WAL-archive key rotation), local 0444/append-only/chattr immutable mode is
  not cloud object-lock/WORM or remote transport, WAL archive retention/
  pruning/offsite transport/archiver alerting/scheduled timer firing remain
  operator-managed/open, basebackup/globals encryption/offsite open, verify
  requires quiescent archive; no pgrust Rust change.
- W214 update: added `scripts/ops/basebackup_crypt.sh` (`backup`/`restore`/
  `verify`/`--verify-backup`, passphrase AES-256-CBC/PBKDF2, manifest
  `pgrust-basebackup-manifest-v1`, optional verified `--offsite-dir`/
  `--offsite-immutable` 0444 + append-only `pgrust-basebackup-immutable-manifest-v1`,
  `--offsite-chattr` honest fallback, `--offsite-prune`/`--prune` refused,
  safe stream-decrypting restore with tar member validation and
  `pg_verifybackup` before atomic target publish, failed restore leaves target
  absent, verified offsite fallback, tablespace symlink/unsafe tar refusal)
  and 243-case offline `scripts/ops/test_basebackup_crypt.sh`; bash -n/
  shellcheck clean. Native PG18.7 `postgres:18 --network none` non-root arm64
  live run passed encrypted 24.66 MB basebackup + 0444 immutable offsite + no
  plaintext basebackup/tar + verify PASS, restore + explicit `pg_verifybackup`
  PASS, two encrypted-WAL PITR restores using W210 `restore_command` (local
  and immutable-offsite fallback, markers/timeline 2/checkpoint), and
  wrong-passphrase/corrupt/missing/tampered-manifest/writable-immutable/
  tampered-immutable negatives with failed-restore targets absent and secret
  sweep PASS; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w214-encrypted-basebackup/`.
  Remaining: passphrase-only (no AEAD/MAC manifest-plaintext authentication,
  no KMS/HSM hook or automatic key rotation; `verify` cannot detect
  plaintext-hash manifest tamper without restore/decrypt), local 0444/
  append-only/chattr is not cloud WORM/remote transport, retention/scheduling/
  shipping/archiver monitoring operator-managed, tablespace symlink layouts
  rejected, globals not included, and `pitr_drill.sh`/`pitr_cadence.sh`/
  `backup_cadence.sh`/`scripts/ci/verify-all.sh` were not modified to wire
  encrypted basebackup; no pgrust Rust change.
- W219 update: extended `scripts/ops/wal_archive_crypt.sh` accepted WAL
  archive filenames with pgrust by-reference archived columnar parts
  `<24hex>.<8hex>.pgrc` (with `pgrust.pgrc_archive_parts=on`, pgrust passes
  these to `archive_command`/`restore_command`; push/fetch/verify/manifests
  encrypt/decrypt opaque bytes), added a pgrust-flavored nested `pgrcolumnar`
  fixture to `scripts/ops/test_basebackup_crypt.sh` (offline suites 134 WAL +
  254 basebackup cases PASS, bash -n/shellcheck clean), and live-validated a
  W199 pgrust 0.4-beta arm64 source in disposable `postgres:18 --network none`
  non-root arm64: encrypted `archive_command` with immutable 0444 offsite
  archived 27 entries (4 segments + 1 `.backup` + 22 `.pgrc`; verify PASS),
  `basebackup_crypt.sh backup --offsite-immutable --offsite-chattr` produced a
  24.85 MB ciphertext (local 600/offsite 444, no plaintext workdir, verify
  PASS), local and immutable-offsite-fallback restores passed explicit
  `pg_verifybackup --no-parse-wal`, PITR T1/T2 pgrust targets with encrypted
  `restore_command` fetch recovered expected markers and 4000/5000
  `pgrcolumnar` rows (MD5 match, pgrust AM, promoted timeline 2, post-promote
  CHECKPOINT timeline 2), stopped `pgrust pg_checksums --check` rc=0 on both,
  and 18 fail-closed negatives (wrong basebackup passphrase, corrupt/missing/
  tampered/writable-immutable basebackup+WAL, real pgrust wrong-WAL-passphrase
  recovery startup with no promotion; failed targets absent) plus secret sweep
  PASS; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w219-pgrust-encrypted-pitr/`.
  Remaining: small-scale arm64 single-container experimental only
  (`production_supported=false`, pgrust self-PITR cadence/drill gating
  unchanged, native PG18 remains production path); passphrase-only AES-CBC/
  PBKDF2 no AEAD/MAC/KMS/HSM/automatic key rotation; local 0444/append-only
  offsite not cloud WORM/remote transport; no x86_64/hosted CI, scale/RTO/RPO
  SLA, timer firing, promoted-target `--wal-dir` checksum binding, or encrypted
  helper wiring into `pitr_drill.sh`/`pitr_cadence.sh`/`backup_cadence.sh`; no
  pgrust Rust change.
- W222 update: added `scripts/ops/pitr_encrypted_cadence.sh` +
  `scripts/ops/test_pitr_encrypted_cadence.sh` and
  `deploy/backup/pgrust-pitr-encrypted-verify.service` and `deploy/backup/pgrust-pitr-encrypted-verify.timer` (+
  `PITR_ENCRYPTED_*` env knobs in `deploy/backup/pgrust-backup.env.example`)
  to verify W210/W214 encrypted basebackup/WAL/separate immutable-style
  offsites, enforce manifest age/RPO limits, run recorded native-PG18
  encrypted PITR drills (encrypted restore + `restore_command` fetch,
  marker/row/checksum/SQL/timeline assertions, wall-clock RTO, cleanup) and
  emit mode-0600 JSON/Markdown reports + append-only JSONL history; 209/209
  offline cases and native PG18.7 arm64 `postgres:18 --network none` live
  verify-only + T1/T2 full PITR PASS (RTO 2s each, 10 fail-closed negatives,
  secret sweep, `systemd-analyze verify` PASS; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w222-encrypted-pitr-cadence/`).
  Remaining: native PG18 encrypted path only (`production_supported=true`
  scoped; full pgrust-source encrypted PITR cadence remains gated/experimental,
  `.pgrc` verify-only compatibility only), passphrase-only AES-CBC/PBKDF2 no
  AEAD/MAC/KMS/HSM/automatic key rotation, local 0444/append-only offsites not
  cloud WORM/remote transport, reports/history local files, timer not
  installed/enabled/fired on a host, no x86_64/hosted CI/large-scale RTO/RPO
  SLA, existing `pitr_drill.sh`/`pitr_cadence.sh`/`backup_cadence.sh`
  unchanged; no pgrust Rust change.
- W226 update: added encrypt-then-MAC HMAC-SHA256 authentication via shared
  streaming helper `scripts/ops/hmac_sha256_file.pl` (Perl core `Digest::SHA`;
  `mac_key = HMAC-SHA256(passphrase first line or raw unwrapped KMS-envelope
  DEK, "pgrust-encrypt-then-mac-v1")`; tag over
  `"pgrust-etm-v2" || NUL || uint64_be(len(context)) || context || ciphertext`
  where context is all canonical metadata/manifest content except
  `mac_alg`/`ciphertext_mac`). Encrypted logical `.meta` (including
  KMS-envelope; `rekey_backup_envelope.sh` recomputes after rewrap) and
  `pgrust-immutable-offsite-manifest-v2`, WAL
  `pgrust-wal-archive-manifest-v2`/`pgrust-wal-archive-immutable-manifest-v2`,
  and basebackup `pgrust-basebackup-manifest-v2`/
  `pgrust-basebackup-immutable-manifest-v2` now record `mac_alg=hmac-sha256`
  and `ciphertext_mac`; `restore_drill.sh`, `backup_cadence.sh`,
  `--offsite-verify-immutable` (`--passphrase-file` or
  `--kms-unwrap-command`), WAL push/fetch/verify, basebackup backup/restore/
  verify, and `pitr_encrypted_cadence.sh` (`verify` passes passphrase;
  reports `encryption.mac_alg=hmac-sha256`, `authenticated=true`,
  `mac_scope`, JSONL `mac`) recompute and constant-time compare the MAC;
  missing/tampered MAC or legacy v1/unauthenticated encrypted artifacts fail
  closed. Offline suites now 45 `test_backup_encryption.sh`, 73
  `test_backup_immutable_kms.sh`, 146 `test_wal_archive_crypt.sh`, 267
  `test_basebackup_crypt.sh`, 209 `test_pitr_encrypted_cadence.sh`, 50
  `test_backup_cadence.sh` (all PASS, bash -n/shellcheck clean); disposable
  `postgres:18 --network none` non-root arm64 live (PG18.7, OpenSSL 3.5.10,
  Perl 5.40.1): encrypted logical backup/restore + immutable verify PASS,
  encrypted WAL push/fetch/verify + immutable offsite PASS, encrypted
  basebackup verify/restore + `pg_verifybackup` PASS, encrypted PITR T1
  (`before_backup,before_target`, timeline 2) PASS, cadence verify-only PASS
  with MAC reported and tampered-MAC FAIL, 24 tamper/wrong-passphrase
  negatives rc1 with no target/partial artifacts, secret sweep PASS (evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w226-authenticated-encryption/`).
  Remaining: still AES-256-CBC/PBKDF2 + HMAC-SHA256, not AEAD/GCM; MAC key
  derives from the same passphrase/DEK (no separate KMS/HSM MAC key or
  automatic key rotation); local 0444/append-only not cloud WORM/remote
  transport; W203/W210/W214/W222 gaps (globals, tablespace symlink layouts,
  native-PG18-only cadence, operator-managed retention/transport/monitoring)
  unchanged; pre-W226 encrypted artifacts/v1 manifests must be re-created or
  explicitly handled outside these scripts; no pgrust Rust change.

- W227 update: extended `scripts/ops/pitr_encrypted_cadence.sh` with gated
  experimental pgrust-source encrypted PITR cadence (`--mode pgrust
  --experimental-pgrust-pitr --pgrust-bin DIR`; exit 3 without gate; native
  default/explicit native preserved) validating pgrust artifact/share and
  `pg_checksums`, W219 `.pgrc` archive part counts/bytes/names
  (`--expect-pgrc-archive-parts`), restoring encrypted basebackup and
  recovering via encrypted `restore_command` fetch into a disposable pgrust
  target with pgrust identity/`pgrcolumnar`/marker/row/checksum/SQL/timeline
  assertions and stopped `pg_checksums --check`; reports/history carry
  `experimental=true`/`production_supported=false`/gate/`source_flavor=pgrust`;
  deploy unit/timer/env docs note gated experimental opt-in. Offline
  `scripts/ops/test_pitr_encrypted_cadence.sh` **300/300** merged (209 native
  cases preserved plus W226 MAC/W228 TLS-env cases; bash -n/shellcheck clean). Disposable `postgres:18 --network none`
  arm64 live on W199 pgrust 0.4 source + W210/W214 helpers: 27 encrypted WAL
  entries (4 segments + `.backup` + 22 `.pgrc`), 24.85 MB encrypted basebackup
  + immutable 0444 offsites, verify-only PASS (age 12s/RPO 4s), T1/T2 pgrust
  target PASS (events 4000/5000 checksums, markers, timeline 2, pgrust
  `pg_checksums` PASS, RTO 2s/2s), history 10 lines (3 PASS/7 FAIL), no-gate
  exit 3 + wrong passphrase/corrupt/missing/tampered basebackup/tampered WAL
  manifest/missing marker/timeout fail-closed with cleanup, secret sweep PASS;
  evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w227-pgrust-encrypted-cadence/`;
  merged W226+W227 live rerun (MAC-authenticated scripts, 24,852,512 B encrypted
  basebackup, 27 encrypted WAL entries incl. 22 `.pgrc`, verify-only + T1/T2
  PASS, wrong-passphrase refused at MAC verification, 7 negatives/secret sweep)
  at `.../w227-pgrust-encrypted-cadence/merged-w226-mac/`.
  Remaining: small-scale arm64 experimental only (`production_supported=false`,
  native PG18 remains production path), passphrase-only AES-CBC/PBKDF2 with W226 encrypt-then-MAC HMAC-SHA256
  authentication (no AEAD/GCM, no separate KMS/HSM MAC key/rotation), local
  0444 not cloud WORM/remote transport, timer not
  fired, no x86_64/hosted CI/large-scale RTO-RPO SLA or promoted-target
  `--wal-dir` checksum binding; existing `pitr_drill.sh`/`pitr_cadence.sh`/
  `backup_cadence.sh` unchanged; no pgrust Rust change.
- W230 update: added optional independent MAC key separation and operator
  KMS/HSM MAC-key unwrap hook for all W226 encrypt-then-MAC encrypted paths
  via `scripts/ops/mac_key_lib.sh` + extended `hmac_sha256_file.pl`
  (`--mac-key-file` raw >=32-byte owner-only non-symlink file; 0644/short/
  empty/symlink refused; or `--mac-kms-unwrap-command CMD` + optional
  `--mac-kms-envelope-file`, env `MAC_KEY_ID`, raw key on stdout only to a
  private 0600 temp file; `--mac-key-id` or non-secret `sha256:<16hex>`
  fingerprint; key material never in argv/logs/meta/report). Derived v2
  construction is unchanged when no separate key is configured; independent
  keys use `mac_key = HMAC-SHA256(independent key,
  "pgrust-encrypt-then-mac-key-v2")` and tag prefix `pgrust-etm-v3`.
  Logical `.meta` authenticates `mac_key_source=derived|independent` +
  `mac_key_id=none|<id>` (historical W226 meta without fields = derived/none);
  independent WAL/basebackup/logical immutable manifests use v3 formats
  (`pgrust-wal-archive-manifest-v3` 14 fields / immutable-v3 12,
  `pgrust-basebackup-manifest-v3` 15 / immutable-v3 12,
  `pgrust-immutable-offsite-manifest-v3` 11) while derived v2 manifests remain
  compatible. Threaded through `backup_logical.sh`, `restore_drill.sh`,
  `rekey_backup_envelope.sh` (preserve/recompute MAC; optional independent MAC
  key rotation via `--new-mac-key-file`/`--new-mac-key-id`, derived->
  independent source conversion refused), `backup_cadence.sh`,
  `wal_archive_crypt.sh`, `basebackup_crypt.sh`, and
  `pitr_encrypted_cadence.sh` (v2/v3 parse, consistency/config checks,
  reports/history `mac_key_source`/`mac_key_id`/`authenticated`/`mac_alg`,
  fetch/recovery option propagation). Missing/wrong key, tampered key_source/
  key_id/ciphertext/metadata/MAC, and v2/v3 source mismatch fail closed.
  Offline suites now 70 `test_backup_encryption.sh`, 89
  `test_backup_immutable_kms.sh`, 175 `test_wal_archive_crypt.sh`, 308 merged
  `test_basebackup_crypt.sh`, 323 merged `test_pitr_encrypted_cadence.sh`, 61
  `test_backup_cadence.sh` (all PASS; `perl -c`/`bash -n`/`shellcheck` clean).
  Disposable `postgres:18 --network none` arm64 live (PG18.7, OpenSSL 3.5.10,
  Perl 5.40.1): logical backup/restore/immutable verify + KMS MAC hook PASS,
  WAL push/fetch/verify + immutable v3 offsite PASS, basebackup verify/restore
  + `pg_verifybackup` PASS, `pitr_encrypted_cadence.sh --verify-only`
  report/Markdown/history MAC fields PASS, 20 fail-closed negatives PASS with
  targets absent, secret sweep PASS; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w230-separate-mac-key/`.
  Remaining: still AES-256-CBC/PBKDF2 (no AEAD/GCM); independent MAC key/KMS
  hook is operator-supplied (no built-in external KMS/HSM/cloud client); no
  automatic key rotation; local 0444/append-only is not cloud WORM/remote
  transport; W203/W210/W214/W222/W226/W227 gaps unchanged.
- W175 update: reran the unmodified 112-test SQL selection in Linux Docker on
  current main binary code (reused W168 arm64 `main_main/full` dist artifact
  from `f1f6ea6c2e`; no crate changes to `c1b403aa53`): **99 PASS / 13 FAIL /
  0 unexpected**, policy gate PASS. Added deterministic semantic classifier
  `scripts/regress/analyze_sql_divergences.py` + 23 offline synthetic tests
  `scripts/regress/test_analyze_sql_divergences.py` wired into `script-dry-runs`;
  all 118 diff hunks classified with 0 real result mismatches / 0 unclassified
  hunks (99 result-equivalent, 4 tie-order, 7 plan-shape, 2
  plan-dependent-architectural). `linux-full-regress.sh --semantic-report`
  optionally writes semantic Markdown/JSON without changing policy-gate
  allowlist/exit behavior; raw `results/*.out` now also preserved. Owner
  ratifications for plan-shape, `aggregates` parallel/Gather, and `sysviews`
  remain pending; this is local arm64 Docker evidence, not hosted/x86_64 proof.
- W69 update: `scripts/ci/concurrency-quality-gates.sh` wires validated
  loom/shuttle gates (41 loom + W69-baseline 5 shuttle tests: waiter, fdnb,
  pgrc_marks, fast pagepool subset, pagepool shuttle models), a passing Miri lane
  (W69 baseline: `types_error` + `pg_errno`, 16 tests, pinned
  `nightly-2026-12-21`), and Docker ASan/TSan lanes (W69 baseline: `pg_qsort`
  ASan 5 tests; `waiter` TSan 26 passed / 1 ignored) under a new weekly
  `.github/workflows/quality-gates.yml`; see
  `docs/production/concurrency-quality-gates.md`. W69's `shuttle_r1` finding
  is fixed in W73 and promoted into the shuttle gate (now 6 models). W71
  fixed the `pg_qsort`/`secure_zero` Miri UB findings and the `waiter` ASan
  test leak; W72 wired Miri `pg_qsort`+`secure_zero` (27 tests, ~402 s
  dominated by `pg_qsort`, 60-minute job timeout) and ASan `waiter` into the
  script/workflow; W73 fixed the non-Linux `return_warm` inline fallback to
  use counted `return_warm_now` and added `shuttle_r1` to the shuttle gate.
  W79 unblocked the `memledger`/`pgstat` static `pgsync::Mutex` loom cone via
  `process_global!`/pgsync API papering and promoted `latch` (6),
  `pg_barrier` (3), `pgrc_read` (5), the 43-model fast `runtime` subset, and
  `pgrc_write` (6) into the loom gate (41 -> 104 tests); 10 slow runtime
  models and slow pagepool models remain excluded by budget. UBSan is still
  unsupported by rustc 1.96.0 (see
  `docs/production/concurrency-quality-gates.md`). W83 restored
  `scripts/pagepool-tsan.sh` and added the Docker `pagepool-tsan` lane
  (`cfg(pagepool_tsan)` + `-Zsanitizer=thread`); W84 fixed the two TSan
  findings (W83-F1 `os.rs::mapped_of` PAGEMAP fd publication ordering and
  W83-F2 central stack stale `next_batch` reads vs reused-block writes) and
  promoted `pagepool_suite_a` and `global_alloc`, so all 34 default targets /
  109 TSan test executions pass in 126 s fresh container with no TSan
  reports. Hosted W69 run 51038179057 was green with the original lanes; the
  W72-extended lanes, W73 six-model shuttle lane, W79 104-test loom lane,
  and W84 34-target pagepool-tsan lane have not yet been dispatched. Local
  evidence is macOS arm64 host + Linux arm64 Docker.
- All counts below were collected from this checkout with read-only shell
  commands; no Rust workspace build or proof suite was run while writing this
  inventory.

## Quick status

| Asset | Runnable in this checkout? | Nightly status |
|---|---|---|
| `proofs/SUITE.tsv` structural lint | Yes — `python3 proofs/lint-suite-rows.py` passes (3,379 rows, 0 advisories/violations) | Gate: `proofs-manifest` |
| `proofs/check-ledger-completeness.py` | Yes — **passes** (3,189 rows / 3,189 unique oids; 0 duplicates; 0 unexplained extras; 44 PG 18.6 catalog additions classified) | Gate: `proofs-ledger` |
| `proofs/utf8` Kani harness `islegal_len1` | Needs Kani 0.67.0 + C toolchain; documented in `proofs/README.md` | Gate: `proofs-smoke` (installs pinned Kani 0.67.0, one harness only) |
| Full `proofs/run-suite.sh` tiers | Needs Kani and the mandatory serial 6 GiB protocol; known solve time alone is hours | **Not wired** (see §c) |
| `crash-simulator/` standalone workspace | Yes — own Cargo workspace with `cargo test --locked` + `simharness` profile CLI; live-server modes need a DUT | Gate: `crash-simulator` (offline modes only) |
| `crates/bin/fuzzgen/` | Yes — `cargo test -p fuzzgen --locked` and offline `sitediff smoke --dry-run`; live modes need servers | Gate: `fuzzgen` (offline modes only) |
| `regress/isolation-overlay/` | Runner present since W30 (`scripts/regress/run-isolation-overlay.sh`; specs/expected/schedule data + vendored harness); `verify-all --lane isolation-overlay` remains an offline data-only GAP (exits 78). W50 Linux arm64 full 510-test schedule passed 510/510; W53 wires `.github/workflows/linux-regress.yml`; W176 pins digest images, adds `--platform`/isolation libpq pin/rustup-cache fix/offline orchestrator tests, and records local Linux x86_64 + bounded macOS validation in `docs/production/isolation-linux-results.md`. | Explicit GAP for the offline `verify-all` lane (exits 78, nightly warns); scheduled Linux lane is wired in `.github/workflows/linux-regress.yml` but hosted Actions are disabled (HTTP 422) so W176 is local evidence only, not a hosted run. |
| Existing workspace PR lanes | `xtask` hygiene and the 8-crate `ci.yml` test subset | Re-run nightly; full workspace tests/sanitizers **not wired** |
| Concurrency quality gates (W69/W72/W73/W79/W83/W84) | `scripts/ci/concurrency-quality-gates.sh` + `scripts/pagepool-tsan.sh`: 104 loom + 6 shuttle tests (W79 unblocked latch/pg_barrier/pgrc_read/runtime fast subset/pgrc_write), Miri 27 tests (`types_error`+`pg_errno`+`pg_qsort`+`secure_zero`, ~402 s dominated by `pg_qsort`), Docker ASan 6 (`pg_qsort`) + 26 pass/1 ignored (`waiter`), TSan 26 pass/1 ignored (`waiter`), and W84 pagepool-tsan 34 default targets / 109 test executions passing (126 s fresh Docker container; W84 fixed W83-F1/F2 and promoted pagepool_suite_a/global_alloc) | W69 hosted run 51038179057 green with original lanes; W72-extended Miri/ASan lanes, W73 six-model shuttle lane, W79 104-test loom lane, and W84 pagepool-tsan lane not yet dispatched on GitHub Actions; 10 slow runtime loom models, slow pagepool loom tests, no Rust UBSan, and remaining pagepool TSan exclusions (`realloc_guard` >120 s; fault-count/fork tests ignored under `cfg(pagepool_tsan)`; mimalloc benchmarks gated) remain tracked in `docs/production/concurrency-quality-gates.md` |
| Operational scripts (`scripts/ops`, `scripts/replication`, `scripts/soak`, `scripts/bench`, `scripts/release`, `deploy/**`) | Static lint + offline help/dry-run/plan smoke; W189 adds `bench_gate.sh --check/--dry-run` + 76-case offline `test_bench_gate.sh` (raw fixture tamper/error/baseline/regression/noise/history) wired into `script-dry-runs`, plus two local live Docker runs of the bounded arm64 smoke gate and gated/manual `performance-bench.yml` config (actionlint/YAML validated; hosted dispatch pending; local Observed smoke baseline only, not production SLA); W174/W177 add `native_pg_migrate.sh` + `--globals`/`--metadata` fidelity/tablespace-slot-subscription guards and now 86-case offline `test_native_pg_migrate.sh` (wired into `script-dry-runs`; W191 adds tablespace-map + slot/subscription-manifest cases, W197 adds role-login/extension-update/pre-dump-quiescence cases), locally live-validating native PG18.7 <-> pgrust 0.4 logical migration (preflight native source, non-UTF8 refusal, columnar fail-closed/`--convert-columnar-to-heap`, roles/DB/object metadata, W191 mapped tablespace placement and redacted 0600 replication plans); W179 adds optional streaming OpenSSL encryption + verified `--offsite-dir`/manifest/retention in `backup_logical.sh`, encrypted-dump `--passphrase-file` restore validation in `restore_drill.sh`, and 39 offline `test_backup_encryption.sh` cases (wired into `script-dry-runs`), locally live-validated on native PG18 (`postgres:18 --network none`, 8/8 negatives) with no key/secret leak; W182 adds `backup_cadence.sh` scheduled verification/RPO/retention/recorded offsite restore RTO + JSON/Markdown/JSONL reports and 49 offline `test_backup_cadence.sh` cases (wired into `script-dry-runs`), `deploy/backup/` hardened systemd timers, locally live-validated on native PG18 (`postgres:18 --network none`, 9/9 negatives, RTO 4.518 s tiny fixture, `systemd-analyze verify` PASS); W203 adds operator-command `kms-envelope` encryption/rekey (`rekey_backup_envelope.sh`), local immutable 0444 offsite mode + `immutable-manifest.tsv` verification (`--offsite-immutable`/`--offsite-verify-immutable`/`--offsite-chattr`), readonly-aware cadence + KMS restore options, and 68 offline `test_backup_immutable_kms.sh` cases (locally live-validated on native PG18 with 12 fail-closed negatives; external KMS/HSM/cloud object-lock/WORM remain open); W210 adds `wal_archive_crypt.sh` passphrase-encrypted WAL archive push/fetch/verify with verified local immutable offsite delivery and working PITR `restore_command` (W219 extends it with pgrust `.pgrc` by-reference archive parts, 134 cases), 124-case `test_wal_archive_crypt.sh` (locally live-validated on native PG18.7 with two PITR restores + wrong-pass/corrupt/missing/offsite-writable negatives; external KMS/HSM/WORM, AEAD/key rotation, retention/transport scheduling and basebackup/globals encryption remain open); W222 adds `pitr_encrypted_cadence.sh` + 209-case `test_pitr_encrypted_cadence.sh` and `deploy/backup/pgrust-pitr-encrypted-verify.service` and `deploy/backup/pgrust-pitr-encrypted-verify.timer` for encrypted verify/offsite/age-RPO/recorded native-PG18 PITR drill with JSON/Markdown/JSONL history (live native PG18.7 verify-only + T1/T2 PASS, 10 negatives, secret sweep; native encrypted path only, pgrust-source cadence gated, no AEAD/KMS/rotation, local 0444 not WORM, timer not fired); W184 adds `oom_coredump_drill.sh` + 55 offline `test_oom_coredump_drill.sh` cases (wired into `script-dry-runs`) and fixes `deploy/systemd/pgrust.service` `OOMPolicy=continue`; live local arm64 systemd 255 `--cgroupns=private` drill passed 48/0 (cgroup v2 memory controller, MemoryMax=384M/swap 0, default cancel guard 0.67 s no OOM, forced child OOM parent reinit 0.92 s, forced memory.oom.group=1 systemd restart 5.8 s, file core 0600 sparse 99GB/12MB removed, secret absent, pg_checksums 0 bad, healthcheck healthy, baseline restored; kernel systemd-coredump pipe refused in container namespaces and global sysctls restored/proved); backup/restore/PITR and native-to-native replication drills run live in `native-pg18-drills` (Docker `postgres:18`); W111 experimental pgrust self-restore PITR passed live once on a Linux artifact; W116 added the gated `self-pitr` live harness mode (passed live on W109 Linux artifact incl missing-segment/archive-failure/early-target negatives; 29 offline `test_pitr_drill.sh` cases); W119 added concurrent-writer-during-basebackup and small `pgrcolumnar` DML/flush/compaction PITR scenarios (live PASS on W109; 38 offline cases; not CI-wired); W25/W125 recorded live pgrust logical subscriber, physical streaming, experimental Linux promotion/timeline/post-promote-write characterization, bounded reconnect/stress, and manual TLS/SCRAM; W127 added `--tls-scram` automated TLS/SCRAM promotion and gated split-brain/fencing characterization (unfenced old primary writable, timeline divergence, rebuild/cascade, injected-gap RPO 20 rows/3048 B + RTO ~126 ms; not production failover/fencing) and 13 offline `test_replication_drills.sh` cases; W140 added `sync_replication_drill.sh` and 6 more offline cases (19 total) with live sync-replication validation on a Linux artifact; W134 wires both offline test suites (`test_pitr_drill.sh` 79 cases now with W146, `test_replication_drills.sh` then-13 cases, now 34 with W142/W148/W150) into `script-dry-runs` and puts the experimental self-PITR / replication TLS-SCRAM promotion / HA split-brain drills in weekly+manual `.github/workflows/experimental-live-drills.yml` (W153 switches artifact build to `--features main_main/full` and self-PITR to `--require-library-extensions` with fail-closed report validation; local W153 workflow-step runs exit 0; hosted dispatch blocked by Actions disabled; not PR/production gates); W145 adds a bounded weekly+manual `.github/workflows/soak-ci.yml` lane (default 10m, 1k idle + 64 active, disposable `postgres:18` container, `soak_ci_report.py` report-only threshold policy by default; locally validated in Docker, hosted dispatch pending; explicitly not a 24h/72h replacement) | Gate: `script-lint` + `script-dry-runs` (now including both offline script test suites, `test_soak_long.sh`/`soak_ci_report.py --self-test`, and W189 76-case bench gate offline tests) in nightly `script-gates`; native PG18 reference drills in `native-pg18-drills`; live pgrust drills in weekly `live-smoke` (`core,columnar,health,supervisor` only), experimental weekly `experimental-live-drills` (self-pitr, replication TLS/SCRAM promotion, split-brain; hosted run pending), bounded weekly `soak-ci` (hosted run pending; not 24h/72h), and W189 weekly+manual `performance-bench.yml` bounded synthetic benchmark gate (local Docker evidence + actionlint/YAML validated config; hosted dispatch pending; local Observed arm64 smoke baseline only; README perf claims unverified) |

## (a) Referenced-but-missing files, scripts, and docs

Occurrence counts are literal substring matches across tracked text files,
excluding `.git/` and the `crates/postgres-18.6-reference/` tree unless noted.
Example reproduction:

```sh
grep -rn "scripts/check\.sh" --exclude-dir=.git --exclude-dir=postgres-18.6-reference .
grep -rn "scripts/sitediff-cell.sh" --exclude-dir=.git --exclude-dir=postgres-18.6-reference .
```

### Core documented paths that do not exist

| Missing path | Verified occurrences | Representative references |
|---|---|---|
| `docs/verification/` | 4 occurrences in 4 files | `docs/production/GOALS.md:46`; `docs/design/carve-ratifications.md:7` (`docs/verification/phase1-carve-census.md`); `proofs/scalar-datum/src/lib.rs:3` (`docs/verification/phase1-routes.tsv`); `crates/backend/regex/regex_core/tests/deep_refloor_repros.rs:14` |
| `notes/` | 176 occurrences in 126 files; dozens of distinct `notes/...` paths (e.g. `notes/crash-restart-design.md` 32 times, `notes/latch-atomics.md` 7, `notes/connection-scaling-measurements.md` 5) | `docs/design/carve-ratifications.md`, `docs/design/connection-scaling.md`, `crates/_support/types/types_storage/src/latch.rs`, `crates/backend/executor/runtime/tests/loom.rs` |
| `crates/context/` (and `crates/README.md`'s `context/`) | `crates/context/` in 4 files: 3 gravity lint skip-lists + `GOALS.md:47`; `crates/README.md:21,41-51` documents a `context/` directory with 7 docs | `crates/gravity/lint/rules/{rcf_charge_first,ro_owner,rsn_spawn_pinned}.py`; `crates/README.md` lists `GOAL.md`, `AGENTS.md`, `CATALOG.tsv`, `lessons.md`, `perf-doctrine.md`, `beat-postgres.md`, `RENAME-MAP.md`; none exist anywhere in this checkout (`ls crates/context` fails) |
| `docs/gravity/milestone-1b.md` | 2 occurrences in 2 files | `regress/isolation-overlay/README.md:14`; `crates/backend/optimizer/plan/planner/src/lib.rs:359` |

### Missing scripts referenced by verification code/tests

| Missing script | Verified occurrences | Referenced from |
|---|---|---|
| `scripts/pg-regress-fast.sh` | 1 tracked occurrence (plus `crates/postgres-18.6-reference/README-WHY-THIS-IS-HERE.md:21`) | `scripts/pg-reference/README.md:14` (default regression corpus runner) |
| `scripts/sitediff-cell.sh` | 4 occurrences in 3 files | `crates/bin/fuzzgen/src/bin/sitediff.rs:9,48`; `crates/bin/fuzzgen/src/runner.rs:1704`; `crates/bin/fuzzgen/src/util.rs:140` |
| `scripts/covloop.sh` | 3 occurrences in 3 files | `crates/bin/fuzzgen/src/bin/covapply.rs:2`; `crates/bin/fuzzgen/src/lib.rs:20`; `crates/bin/fuzzgen/src/runner.rs:67` |
| `scripts/simharness/smoke-1k.sh` | 1 occurrence in 1 file | `crash-simulator/tests/simharness_gen_smoke.rs:5` (the Rust test runs the equivalent 1,000-plan smoke in-process) |
| `scripts/sqlsmith/triage.py` | 4 occurrences in 4 files | `crash-simulator/src/lib.rs:10`; `crash-simulator/src/oracle/classifier.rs:3`; `crash-simulator/src/vocab.rs:3`; `crash-simulator/tests/parity/gen_fixtures.py:22` |
| `scripts/lane-epq-inc1-e2e.sh` | 1 occurrence | `regress/isolation-overlay/schedule.extra:2` (the overlay's shadow-inputdir builder comment) |
| `scripts/armed-witness-e2e.sh` | 2 occurrences in 2 files | `crates/backend/access/nbtree/nbtsort/src/pool.rs`; `crates/backend/commands/vacuumparallel/src/lib.rs` |
| `scripts/gravity-capture-plans.sh` | 31 occurrences in 29 files | e.g. `crates/gravity/decompose/tests/facts_m8.rs`, `crates/gravity/decompose/tests/core_census.rs`, `crates/backend/access/pgrcolumnar/pgrc_am/src/planner_facts.rs` |
| `scripts/gravity-facts-check.sh` | 5 occurrences in 5 files | `crates/gravity/exec/src/admit/mod.rs`, `crates/gravity/decompose/examples/facts_check.rs`, `crates/gravity/decompose/tests/plans/facts.sql` |
| `scripts/lint-alloc.sh` | 4 occurrences in `crates/_support/seams_init/tests/lint-alloc.sh` itself | The tracked wrapper points at missing `scripts/lint-alloc.sh` / `scripts/lint-alloc.allow` |
| `scripts/pgref-build.sh` | 1 occurrence | `docs/fuzzing/rulings.toml:288` (C oracle build recipe) |
| `scripts/carve-fences-e2e.sh`, `scripts/native-boot-e2e.sh`, `scripts/native-initdb-e2e.sh` | 1 each | `docs/design/carve-ratifications.md` |
| `fidelity_check.sh` | 1 occurrence | `proofs/typcache-mock/fidelity_check.py:3` (companion psql query script; only the `.py` file is present) |

### Missing proof/build docs referenced by existing files

- `proofs/TRIAGE.md` — 14 occurrences in 14 files (e.g. `proofs/README.md`,
  `proofs/int-cmp/c/pg_intcmp.c`, `proofs/datetime-cmp/...`,
  `crates/backend/utils/adt/numeric/src/{fixed,var}.rs`).
- `proofs/PROVENANCE-AUDIT.md` — 27 occurrences in 26 files (vendored C
  headers throughout `proofs/*/c*` and `proofs/README.md`).
- `proofs/LEDGER-AUDIT-2026-07-28.md` — referenced by
  `proofs/README.md:108` and `proofs/check-ledger-completeness.py:2,33`.
- `proofs/FLEET-SOLVING.md` — referenced by `proofs/README.md:203` and
  `proofs/lint-suite-rows.py:12`.
- `proofs/TESTING-STRATEGY.md` — referenced by
  `proofs/EXCLUDED_COVERAGE.tsv:1`.
- `docs/gravity/` design docs are largely absent (e.g. `milestone-1b.md`
  above); a broader docs scan finds many additional missing doc paths, but
  this inventory covers the verification-relevant hits above.
- `scripts/pg-reference/README.md:4` describes the reference tree as
  gitignored/fetched on demand, while `git ls-files
  crates/postgres-18.6-reference | wc -l` reports **7,284** tracked files.
  `scripts/pg-reference.sh --check` currently exits 0 and prints the tree path.

Only two Markdown files exist under `proofs/`:
`proofs/README.md` and `proofs/scalar-datum/README.md`.

## (b) Stale statistics and documentation drift

### `proofs/README.md` vs the actual TSV files

Measured at the baseline commit `dde30f9049`
(`USER_FACING_FUNCTIONS.tsv` has 3,400 data rows after its header;
`SUITE.tsv` has 3,379 data rows, 1 header, 1 comment line). The
`proofs/README.md` headline stats were corrected minimally in this branch;
the stale claims below are recorded for auditability.

| Claim in `proofs/README.md` at baseline | Actual value in this checkout |
|---|---|
| "3,189 rows = every SQL-callable internal builtin ... completeness-audited in `LEDGER-AUDIT-2026-07-28.md`" (line 19) | At baseline: 3,400 data rows / 3,189 unique oids / 211 duplicate rows. W16 repaired the ledger to **3,189 rows / 3,189 unique oids** (see `proofs/LEDGER-REPAIR-NOTES.md`); `LEDGER-AUDIT-2026-07-28.md` remains absent. |
| "1,086 functions proved" (line 23) | Baseline had 1,397 `proved` rows; after W16 duplicate reconciliation the ledger reports **1,336 `proved`** rows (466 `tested`, 63 proved+tested hybrids) per `proofs/README.md`. |
| "26 more covered by ... tested" (line 24) | **466** rows with status prefix `tested`. |
| "`SUITE.tsv` — ... (1,850 rows)" (line 99) | **3,379** data rows (+1 comment line at line 2314). |

Other `USER_FACING_FUNCTIONS.tsv` status counts (prefix before `(`):
`excluded` 1,352; `wall` 68; `candidate` 43; `blocked` 39;
`candidate -> tested` 12; `authored` 8; `candidate + tested` 7;
`divergence` 3; `partial` 3; `parked` 2 (total 3,400).

`SUITE.tsv` breakdown:

- Tiers: `per-commit` 1,479; `unmeasured` 829; `release-gate` 528;
  `calibration` 411; `defect-witness` 132.
- Expected: `green` 2,808; `unmeasured` 213; `must-fail` 168;
  `wall-recorded` 163; `missing` 27.
- `python3 proofs/lint-suite-rows.py` passes: 3,379 rows, 0 advisories,
  0 violations.

`python3 proofs/check-ledger-completeness.py` now passes (W16
repair; see `proofs/LEDGER-REPAIR-NOTES.md` and
`proofs/LEDGER-DUPLICATE-RECONCILIATION.tsv`):

- catalog rows in `canonical.rs`: 3,058; ledger rows 3,189 (3,189 unique
  oids); fmgr-registered catalog oids: 217; catalog oids with no
  `FmgrBuiltin` registration: 2,841; ledger extras beyond canonical.rs: 131
  (3 SQL-language/native builtins + 84 prolang=c encoding conversions + 44
  PG 18.6 catalog additions);
- 0 duplicate ledger oids and 0 unexplained extras; PG 18.6 catalog extras
  were verified against the in-tree reference `pg_proc.dat`.

The root `README.md` (lines 295-299) agrees with the actual TSV
(3,400 functions, 1,397 proved, 466 tested) and needs no stat change.

### Version drift in proof docs

`proofs/README.md` describes faithfulness to PostgreSQL **18.3** and a
PG 18.3 `pg_proc` catalog (also asserted by
`proofs/check-ledger-completeness.py:27`), while the repository root
`README.md`, `postgres-reference.lock` (`version=18.6`,
`tag=REL_18_6`), and `crates/postgres-18.6-reference/` are **18.6**. Whether
the ledger should be regenerated for 18.6 or the proofs scope documented as
18.3 is an open decision; it is not changed here.

### `crates/README.md` and reference-tree docs

- `crates/README.md:21` lists a `context/` directory and lines 41-51
  describe seven files in it (`GOAL.md`, `AGENTS.md`, `CATALOG.tsv` ~970
  units, `lessons.md`, `perf-doctrine.md`, `beat-postgres.md`,
  `RENAME-MAP.md`). `crates/context/` does not exist and none of those files
  is present elsewhere in this checkout. The directory row and section were
  corrected minimally to point at the docs that do exist.
- `scripts/pg-reference/README.md:4` says the reference tree is gitignored;
  it is tracked in this checkout (7,284 files).

## (c) Verification assets with no runnable entry point in this snapshot

### 1. `regress/isolation-overlay/` — no runner

Present: `README.md`, `specs/` (444 `.spec` files), `expected/` (407 `.out`
files), `schedule.extra` (465 lines; 388 active `test:` entries, all 388
naming files in `specs/`). The overlay is instructions for merging onto the
vendored `crates/postgres-18.6-reference/src/test/isolation` tree (124
specs / 133 expected files; one overlay `.out` replaces a vendor file by
name). 40 overlay specs have no matching expected `.out` in either tree.

No driver exists in this checkout: `scripts/pg-regress-fast.sh` (the
documented regression runner) and `scripts/lane-epq-inc1-e2e.sh` (the
schedule builder) are absent. `regress/isolation-overlay` is therefore
surfaced, not faked: `scripts/ci/verify-all.sh --lane isolation-overlay`
prints `GAP:` and exits **78**; the nightly `static-gates` job asserts that
documented GAP status and emits a GitHub warning annotation.

W31 note: a separate live upstream SQL regression runner now exists at
`scripts/regress/run-sql-regression.sh`, with baseline results in
`docs/production/sql-regression-live-results.md`. It runs the vendored
`crates/postgres-18.6-reference/src/test/regress` SQL corpus with real
`pg_regress` against a disposable pgrust cluster (using official PG18 `psql`
because pgrust `psql` rejects `-a`, and explicitly excluding C `regress.so`
tests). It does **not** provide the missing isolation-overlay driver above;
that gap remains open.

### 2. Full `proofs/run-suite.sh` tiers — too large for nightly

`proofs/run-suite.sh` is present and executable but:

- requires Kani 0.67 + C toolchain; harnesses run strictly serially under a
  6 GiB RSS watchdog (mandatory protocol — no parallelism);
- `per-commit` (plus the `defect-witness` negative controls that ride along)
  is 1,611 rows: 15,695.7 s (~4.36 h) of documented known solve time plus 95
  rows with `?` unknown time, **before** solver/build overhead;
- `release-gate` adds 528 rows (55,136 s known, 18 unknown) — total 2,139
  rows / ~19.7 h known; `all` adds 411 calibration rows (41,206 s known, 123
  unknown) — 2,550 rows / ~31.1 h known; `measure` selects 213 unmeasured
  rows.

Nightly wires only `proofs/lint-suite-rows.py` (fast, offline, passing) and
a single documented per-commit harness (`proofs/utf8` `islegal_len1`,
SUITE line 1450, documented 0.6 s) via `--lane proofs-smoke` /
`proofs-smoke` job. `proofs/check-suite-names.py` is also not wired: it runs
`cargo kani list` for all 75 proof families, compiling every family, and
needs cached listings/retries. The known-failing
`proofs/check-ledger-completeness.py` runs nightly as an explicit warning,
not a green gate.

### 3. `crash-simulator/` — only offline modes runnable

Own Cargo workspace (`[workspace]` detached from the root; bins `simharness`
and `simharness-gen`; 192 `#[test]` functions across 25 integration-test
files plus 30 unit tests in `src/`). Runnable offline: `cargo test --locked`
(including the 1,000-plan gen smoke over checked-in profiles) and
`simharness validate-profile profiles/default.json`; `gen` and
`replay --no-exec` need no server. The nightly lane runs tests and the
profile CLI.

Not runnable without a live DUT/C server (and not wired): `run`, `test`,
`loop`, `replay` without `--no-exec`, and the `sim-run`/`sim-fault`/`sim-two`
modes require a running PostgreSQL-wire server, a built sim binary, or
server datadirs. The missing `scripts/sqlsmith/triage.py` and
`scripts/simharness/smoke-1k.sh` wrappers are referenced but absent.

### 4. `crates/bin/fuzzgen/` — only offline modes runnable

Workspace member `fuzzgen` with bins `fuzzgen`, `diffrunner`, `covapply`,
and `sitediff` (635 `#[test]` functions in `src/`, 2 integration tests in
`tests/cmm_print_weights.rs`). Runnable offline:

- `cargo test -p fuzzgen --locked`;
- `cargo run -p fuzzgen --locked --bin sitediff -- smoke --dry-run --out DIR`
  (fixture `Observer` replays the embedded `fixtures/contracts/*.json`, no
  servers);
- `fuzzgen` CLI generation / `--print-weights` / `--print-schema`.

Not runnable without live servers (and not wired): `diffrunner` (needs two
servers), `covapply` (port/server), `sitediff smoke`/`recipes` without
`--dry-run`, and the coverage loop. Their helper scripts
`scripts/sitediff-cell.sh` and `scripts/covloop.sh` are absent. Nightly runs
tests plus the dry-run.

### 5. Workspace tests and sanitizers

The PR `ci.yml` lanes are re-run nightly: `cargo xtask check workspace-deps
--enforce`, `cargo xtask check test-registry`, and the 8-crate lib test
subset (`types_error`, `types_error_ext`, `gravity_lowerv4_kinds`,
`gravity_lowerv4_memo`, `gravity_lowerv4_vocab`, `adt_int`, `datum`, `mcx`).
The full 943-member workspace test suite is not run (build cost/time).
W69 adds `scripts/ci/concurrency-quality-gates.sh` and
`.github/workflows/quality-gates.yml` (weekly + manual) covering the
validated loom/shuttle gates, Miri, and Docker ASan/TSan lanes; see
`docs/production/concurrency-quality-gates.md`. W72 wires the W71 fixes into
the lanes: Miri runs `types_error` + `pg_errno` + `pg_qsort` + `secure_zero`
(27 tests, ~402 s dominated by `pg_qsort`, 60-minute job timeout) and ASan
runs both `pg_qsort` (6 tests) and `waiter` (26 passed, 1 ignored); included
in the workflow. W73 fixed the macOS non-Linux `return_warm` inline fallback
to use counted `return_warm_now` and promoted `shuttle_r1` into the shuttle
gate (6 models, all passing). W79 unblocked the `memledger`/`pgstat` static
loom cone and promoted `latch`, `pg_barrier`, `pgrc_read`, the 43-model fast
`runtime` subset, and `pgrc_write` into the loom gate (41 -> 104 tests); 10
slow runtime models remain excluded by budget and UBSan is unsupported by
rustc 1.96.0. W69 hosted run 51038179057 was green with the original lanes;
the W72-extended lanes, W73 six-model shuttle lane, W79 104-test loom lane,
and W83 pagepool-tsan lane are not yet dispatched.
W83 restored `scripts/pagepool-tsan.sh` and wired the Docker `pagepool-tsan`
lane; W84 fixed W83-F1/F2 (PAGEMAP fd ordering, central stack stale
`next_batch` reads) and promoted `pagepool_suite_a` and `global_alloc`, so
all 34 default targets / 109 TSan test executions pass in 126 s fresh
container (see `docs/production/concurrency-quality-gates.md`); broader
workspace sanitizer wrappers are still absent, so full-workspace sanitizer
coverage is not wired.

## (d) Script gates wired by W15 (and remaining live-drill gaps)

The nightly `script-gates` job (Ubuntu 24.04, 30 min) runs two new
`scripts/ci/verify-all.sh` lanes without building or starting pgrust:

- `script-lint`: `bash -n` on all tracked `*.sh`; `shellcheck` scoped to
  `scripts/{ci,ops,replication,soak,bench,release}` and `deploy/**` (legacy
  `scripts/pg-reference.sh` and `scripts/termux-dev-env.sh` are excluded so
  unrelated pre-existing findings do not fail the gate); YAML parse of all
  `.github/workflows/*.yml` via Ruby (or `python3` + PyYAML if Ruby is
  absent); `actionlint` using a local binary when present, otherwise
  `docker run --rm -v "$PWD:/repo" -w /repo rhysd/actionlint:latest`, with a
  clear SKIP message if neither is available; and `python3 -m py_compile` on
  every tracked `*.py` (bytecode cache redirected to a temp prefix).
- `script-dry-runs`: `--help` for every `scripts/ops/*.sh` and
  `scripts/replication/*.sh`; offline stub-binary self-tests
  `scripts/ops/test_pitr_drill.sh` (58 cases, W126/W134/W141) and
  `scripts/replication/test_replication_drills.sh` (34 cases W127/W134/W140/
  W142/W148/W150, including `sync_replication_drill.sh` offline tests);
  `scripts/soak/connection_soak.sh --dry-run`;
  `scripts/bench/reproducible_bench.sh --plan --database bench_test --schema
  w11_bench`; `scripts/release/build_release.sh --help`;
  `deploy/monitoring/healthcheck.sh --help`;
  `deploy/supervisor/pgrust-supervisor.sh --help` plus a temp-dir `--check`
  with a dummy executable and `PGRUST_SKIP_DATA_CHECK=1
  PGRUST_ALLOW_LOW_STACK=1`.

GitHub hosted `ubuntu-24.04` provides `bash`, `python3`, `ruby`, `git`,
`shellcheck`, and Docker; the workflow still installs `shellcheck` via apt if
it is absent. `psql`/`pgbench` are not assumed: the soak/bench dry-run and
plan modes report missing tools as warnings without contacting a server.

W18 restores the conventional top-level `scripts/check.sh` entry point as a
shim over `scripts/ci/verify-all.sh` (`--help`, `--list`, `--lane <name>`;
no arguments prints help plus the lane list and runs nothing), so it adds no
duplicate lane logic. W18 also adds the `doc-paths` lane, which runs
`python3 scripts/ci/check_doc_paths.py --root .` over top-level `*.md`,
`docs/**/*.md`, `proofs/README.md`, `crates/README.md`, `benchmarks/README.md`,
`deploy/**/*.md`, and `scripts/**/*.md`. It checks inline-backtick and
relative-markdown-link repo-relative path citations against the checkout
(ignoring URLs, absolute paths, globs/variables/placeholders, line refs,
anchors, and fenced/comment blocks) and fails on new drift. Documented-absent
references and remaining pre-existing stale citations are listed with
per-entry reasons in `scripts/ci/doc_path_allowlist.txt`.

Remaining gaps: the operational scripts' real pgrust execution paths are not
exercised in nightly/PR CI. In particular `scripts/ops` backup/restore/PITR/
logical upgrade `--dry-run` validates a live source connection and PostgreSQL
18 client tools, and the replication drills, soak/bench run modes, healthcheck,
and supervisor run mode need live PostgreSQL 18 or pgrust servers. W178 added a
local disposable observability live drill (not CI-wired) covering healthcheck/watcher/exporter/Prometheus/native mTLS metrics and 39 alert unit tests. W174 added
offline `test_native_pg_migrate.sh` (26 cases) to `script-dry-runs` and
locally live-validated native PG18 <-> pgrust logical migration (see W174
section below), but no hosted or scheduled live upgrade job exists. W134 adds
the separate experimental weekly `experimental-live-drills` workflow for
self-PITR, replication TLS/SCRAM promotion, and split-brain drills; its hosted
run is still pending and it is not a production/PR gate.

### W19 native PostgreSQL 18 reference drills job

The nightly `native-pg18-drills` job (Ubuntu 24.04, 45 min) runs
`scripts/ci/native-pg18-drills.sh` inside the official `postgres:18` image
(`docker pull postgres:18`; `--user postgres`; `--network none`; repo mounted
read-only at `/repo`; `/tmp` tmpfs; writable `/out` report mount). The script
checks PG18 tool majors, starts disposable clusters on non-default ports with
unix sockets/trust auth, cleans up its own processes/temp dirs, and writes
markdown + JSON reports (appended to the Actions summary and uploaded as the
`native-pg18-drills-report` artifact):

- **P0 logical backup + restore:** disposable PG18 source ->
  `scripts/ops/backup_logical.sh` -> `.dump`/`.sha256`/`.meta` + SHA-256
  verification -> `scripts/ops/restore_drill.sh --mode local` with
  `--require-checksum`, row-count and SQL assertions (`RESTORE_DRILL_OK`).
- **P0/P1 PITR reference:** disposable PG18 source with `archive_mode=on` and
  local WAL archive -> `scripts/ops/pitr_drill.sh --source-flavor native`
  (fresh `pg_basebackup`, `pg_verifybackup`, `--after-backup-sql`,
  `--switch-wal`, `--target-time now`, recovery/table/SQL checks;
  `PITR_DRILL_OK`).
- **P1 logical replication self-check:** `scripts/replication/logical_drill.sh` with
  `--mode logical --target-flavor native` (native PG18 source and native PG18
  target; table sync, DML, sequence/DDL caveats; JSON report verified PASS).
- **P1 physical failover self-check:** `scripts/replication/physical_failover_drill.sh`
  with `--replica-flavor native` (native PG18 primary and replica; streaming,
  read-only check, native promotion and post-promote write/checksum
  verification; JSON report verified PASS).

Validated locally on 2026-12-22 with Docker `postgres:18` (PostgreSQL 18.7,
digest `sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`):
all four steps PASS in ~8 s; `--dry-run` marks every step SKIPPED after
validating PG18 tools, script `--help`/`--check` interfaces and the
`pitr_drill.sh` pgrust gate (exit 3).

What this job does **not** cover: it never builds or runs a pgrust binary, so
pgrust runtime backup/restore/PITR, logical subscriber, physical replica,
promotion, soak/bench, healthcheck, and supervisor behavior remain
NEEDS-VERIFICATION. The logical/physical invocations use native-pg18
`--target-flavor native` / `--replica-flavor native` self-checks only and are
not pgrust compatibility evidence. Live pgrust drills were still unwired at
W19; see the W29 `live-smoke` job below for the partial Linux smoke.

### W23 macOS (Apple Silicon/arm64) nightly static gates job

`.github/workflows/macos.yml` (nightly at 03:47 UTC + `workflow_dispatch`;
single `static-gates` job on `macos-15`, GitHub-hosted Apple Silicon/arm64,
`timeout-minutes: 25`, `permissions: contents: read`) runs the fast static
gates under the stock macOS `/bin/bash` 3.2 toolchain:

- reports `uname -a`, `sw_vers`, `/bin/bash --version`, `python3 --version`,
  and asserts `/bin/bash` is 3.2.x so the compatibility claim stays meaningful;
- runs `/bin/bash scripts/check.sh --list` and
  `/bin/bash scripts/ci/verify-all.sh --lane <name>` for `proofs-manifest`,
  `proofs-ledger`, `security-ratchet`, `doc-paths`, and `gaps`;
- runs `python3 -m py_compile` over every `*.py` file under `scripts/` and
  `deploy/` (bytecode cache redirected to a temp prefix);
- runs `/bin/bash -n` over every `*.sh` file under `scripts/` and `deploy/`.

Bash 3.2 exclusions: **none**. All 22 shell scripts under `scripts/` and
`deploy/` are bash 3.2 compatible (validated locally on macOS with
`/bin/bash` 3.2.57 and `scripts/ci/verify-all.sh --lane script-lint`); if a
script ever requires bash 4+, it must be explicitly excluded in
`.github/workflows/macos.yml` and recorded here with the reason.

The macOS job deliberately does **not** install Homebrew packages or
`shellcheck`, and does not run `cargo`, Rust toolchain installs, Docker,
`script-lint`, or `script-dry-runs`. The Ubuntu `script-lint` lane remains the
shellcheck/actionlint/YAML gate (and exits 78 if shellcheck is missing); the
macOS job covers only its `/bin/bash -n` and `py_compile` portions directly.
Operational-script dry-run smoke checks remain Ubuntu-only.

### W29 Linux live pgrust smoke job (partial live-drill wiring)

`.github/workflows/live-smoke.yml` (weekly Sunday 04:17 UTC + `workflow_dispatch`;
single `live-smoke` job on `ubuntu-24.04`, `timeout-minutes: 60`,
`permissions: contents: read`) builds pgrust on Linux and runs the live harness
against the freshly built binaries:

- checks out the repo, installs Rust 1.96.0 via `dtolnay/rust-toolchain` and
  `Swatinem/rust-cache@v2` (`shared-key: live-smoke`), and installs
  `build-essential pkg-config libre2-dev libssl-dev` via apt;
- runs `bash -n scripts/ci/live-pgrust-drills.sh`;
- builds `cargo build --locked --profile fast-profile -p main_main -p initdb
  -p psql` with **default features only** (no `main_main/full`, so the
  Snowball stemmers/contrib/vendored OpenSSL are skipped; `native-code`,
  `pagepool-global`, and `pgrcolumnar` are included);
- runs `scripts/ci/live-pgrust-drills.sh --bin-dir target/fast-profile --modes
  core,columnar,health,supervisor --timeout 180 --report
  "$RUNNER_TEMP/pgrust-live-report.md" --json-report
  "$RUNNER_TEMP/pgrust-live-report.json"`, appends the Markdown report to
  `$GITHUB_STEP_SUMMARY`, and uploads both reports as the
  `live-pgrust-report` artifact (`if: always()`).

Covered by this job: `core`, `columnar`, `health`, and `supervisor` (including
`pgrust-supervisor.sh --check` configuration validation only). Not covered in
CI: `backup-restore` (omitted from `--modes`; needs official PostgreSQL 18
tools), `pitr` and W116's `self-pitr` (gated/experimental; `self-pitr` also
needs official PG18 `pg_basebackup`/`pg_verifybackup`/`psql`, which this job
does not install), replication/failover, upgrade, long connection/RSS soak,
crash injection, the shipped `main_main/full` release build (release
workflow), and Linux aarch64. **No GitHub Actions run evidence is recorded in
this checkout**; the workflow has not yet been executed, so the local macOS
live result in `docs/production/live-verification.md`, the local Linux arm64
smoke in `docs/production/linux-build-live-results.md`, and the W116/W119 local
Docker `self-pitr` runs in `docs/production/pitr-pgrust-live-results.md` remain
the recorded live runs (no GitHub Actions evidence).

### W53 Linux full-regression CI wiring and divergence policy

`docs/production/regression-divergence-policy.md` records per-test
dispositions for the 13 remaining SQL failures (tie/unordered order, result-
neutral planner/EXPLAIN shape, `aggregates` parallel/Gather charter decision,
and `sysviews` analytical-replica architectural divergence), marks which items
are accepted baseline policy vs awaiting maintainer ratification, and gives
tie-normalized comparison guidance plus the `euc_kr`/`injection_points`
feature policy (`main_main/full`, `PGRUST_TEST_MODULES=1`).

`scripts/ci/linux-full-regress.sh` is a self-contained Docker orchestrator
(`--modes build,smoke,sql,isolation`, `--artifacts-dir`, `--repo-dir`,
`--save-artifacts`, `--dry-run`, `--help`) with digest-pinned defaults (`rust@sha256:a339861...`, `postgres@sha256:5bf055c7...`) for fast-profile full and full+test-module builds and smoke, the 9-batch 112-test SQL policy gate, and the full 510-test isolation schedule. It never installs host packages and removes only containers it created. W175 adds optional `--semantic-report` (runs `scripts/regress/analyze_sql_divergences.py` after the unchanged policy gate and writes `reports/sql-semantic-report.{md,json}`; raw batch `results/*.out` are now preserved alongside logs/diffs). The 23 offline classifier tests are wired into `verify-all.sh --lane script-dry-runs`; the classifier fails closed on value mismatches, added error markers, missing known tests, or unclassified hunks and does not alter the policy gate allowlist/exit behavior. W176 adds `--platform` (passed to every container run, e.g. `linux/amd64`), pins `libpq5`/`libpq-dev` to `18.7-1.pgdg13+5` in the isolation container as well as SQL, fixes rustup toolchain install when a registry-only `--cargo-home` is mounted at `/cargo` (uses image `CARGO_HOME=/usr/local/cargo` for the installer), saves raw `sql`/`isolation` dirs in `--save-artifacts`, and adds 38-check offline `scripts/ci/test_linux_full_regress.sh` wired into `verify-all.sh --lane script-dry-runs`.

`.github/workflows/linux-regress.yml` schedules the lane weekly (Sunday 05:17
UTC) plus `workflow_dispatch`, with `contents: read` and split jobs sharing
artifacts: `build-smoke` (120 min), `sql-regress` (120 min), and
`isolation-regress` (180 min), explicitly pinned to the same digest images and
`--platform linux/amd64`, uploading reports/logs with `if: always()` and
appending summaries. The workflow has **not yet been executed on GitHub
Actions** (Actions disabled, HTTP 422); local evidence is W42/W48/W49/W50 on
Linux arm64 Docker plus W176's local x86_64 run recorded in
`docs/production/isolation-linux-results.md`; runner disk/time limits remain
unvalidated hosted. Regression/isolation expected outputs and Rust source were
not changed.

- W136 update (code-level test health): resolved the documented pre-existing
  failures with minimal source/test fixes (no assertions removed; no
  `Cargo.lock`/workflow/script changes): `gravity_lowerv4` 641/641 and
  `gravity_expr` 30 lib+1 alloc+76 suite green (`a2a_names...` direct
  `spool_admit::A2END` equality, multiline `varkey.rs` form-list scan,
  `d1832` accepts typed `FEATURE_NOT_SUPPORTED` only when this build has no
  loadable ICU while still checking nondeterministic ICU facts where built);
  `gravity_exec` 299 lib + 3 standalone + 150 suite green (`rearm_e2`
  multiline `answers` body scan; `WindowAgg` plan access helper in
  `crates/gravity/exec/src/raw.rs` works around its omission from
  `crates/_support/types/nodes/src/variants.rs` `is_plan_tag`, with front's
  HashJoin cost mirroring decompose's current `as_plan` until that registry is
  fixed); `gravity_hosts` 141 lib + all suites green (macOS `ram_bytes` now
  reads physical memory via Darwin `sysconf` constants in
  `crates/gravity/hosts/src/dict/text_hosts/raw.rs`; `d4536` arms pool room
  without lowering a RAM-derived cap; portable RAM probe in `dict_r1b_reuse`;
  forced-RE2 derived-fingerprint tests skip only when the build lacks libre2;
  `membroker_tail_refresh` warms lazy std locks; `core_d4552_warm_dict_owner`
  documents Linux-only exact accounting). `gravity_driver` lib 142 passed/1
  ignored, suite 355/355 (fixed unfiltered-parent `should_panic` artifacts in
  `rerun.rs`/`unadmitted_strict.rs`), and all listed standalone tests pass
  (`h3s4`/`tb1` use a macOS `mincore` resident check, `lcred` keeps the
  `/proc` thread check Linux-only, `d4709`/`h3s4c`/laid-reservation test are
  Linux-only for mapped-reservation/std-Mutex accounting reasons). Full
  `cargo test -p gravity_driver` (~96 s) still fails the untouched `spill`
  integration target: 5 stored-build tests hit the W122-introduced debug
  assertion in `crates/gravity/abi/src/breaker.rs` `zero_entries` via
  `max_cap()` (`BUILD_PARTITION` cap 2047 checked against power-of-two
  `table_cap_of` 1024); root fix belongs in `crates/gravity/abi` (out of W136
  scope) and is the recommended next task. `security_ratchet.py --check`
  stayed green at the unchanged W127-W132 baseline.
- W138 update (ABI breaker / WindowAgg plan tags): fixed both W136-surfaced
  root causes in disjoint crates. `gravity_abi` `HashBuild::max_cap()` treats
  a `BUILD_PARTITION` as its own dense `cap` rather than a power-of-two table
  ceiling, so `clear()`'s `zero_entries` bounds check holds for region-sized
  partitions; added a dense-partition/clear/hash-in-place regression test.
  `types_nodes` now registers the three omitted plan tags `WindowAgg`,
  `TidScan` and `TidRangeScan` (41 `PLAN_VARIANTS`), asserts `WindowAgg`
  offset 0, and tests `as_plan()`/`with_plan_mut()` on those nodes. Removed
  W136's `gravity_exec` `raw::plan_of` helper and front HashJoin cost mirror;
  all exec/decompose plan walks use `Node::as_plan()` directly. Local results:
  `gravity_driver --test spill` 14/14; `gravity_abi` 5 lib + 54 breaker + 65
  suite (2 ignored) + 3 unwind; `types_nodes` 84; `gravity_exec` 299 lib + 3
  standalone + 150 suite; `gravity_lowerv4` 641; `gravity_hosts` 141 lib +
  suites; `gravity_decompose` 81 lib + 2 census + 7 histogram + 9 zero-alloc
  green. `gravity_decompose_suite` is 166 passed/1 ignored/1 failed:
  `procfacts_is_the_generators_output` was a pre-existing unrelated stale
  generated `src/effects/procfacts.rs` (rustfmt layout vs `gen/procfacts.py`
  chunking), fixed immediately after W138 by running generator output through
  `rustfmt --emit stdout` (test now passes). Clippy `--lib --no-deps -- -D warnings`
  on changed crates, `cargo metadata --locked --offline`, `git diff --check`,
  doc-path check and `security_ratchet.py --check` all pass; ratchet baseline
  unchanged.

## (e) Recommended next steps (ordered by production impact)

1. **P0 — close the proof-target drift (ledger repair done in W16).** The
   211 duplicate ledger oids and 44 unexplained extras are repaired and
   `--lane proofs-ledger` is a blocking nightly gate. Remaining:
   regenerate `canonical.rs` from PG 18.6 or explicitly pin proofs to 18.3,
   and restore or remove `proofs/LEDGER-AUDIT-2026-07-28.md` and the other
   absent proof-audit docs.
2. **P0 — give `regress/isolation-overlay/` a real executable path.**
   Restore `scripts/pg-regress-fast.sh` (and the shadow-schedule builder) or
   add an in-tree isolation/regression driver over the overlay's 444 specs,
   407 expected files, and 388 `schedule.extra` tests; provision a DUT in CI
   and make the overlay lane blocking, removing the exit-78 gap tripwire.
3. **P0/P1 — make proofs coverage schedulable beyond one smoke harness.**
   The full tiers need ~4.4 h minimum serial time for `per-commit` alone;
   either provision a dedicated serial proof runner outside the 90-min
   nightly, or add manifest-driven changed-family / timeout-capped shards
   while keeping the one-solve-at-a-time 6 GiB rule per machine. Add
   `check-suite-names.py` with cached family listings and restore
   `TRIAGE.md` / `PROVENANCE-AUDIT.md` / `FLEET-SOLVING.md` /
   `TESTING-STRATEGY.md`.
4. **P1 — wire live-server differential/crash modes.** Restore
   `scripts/sitediff-cell.sh`, `scripts/covloop.sh`, `scripts/sqlsmith/
   triage.py`, and a disposable DUT/cell image, then add scheduled
   (non-PR) jobs for `crash-simulator` live modes and `sitediff`/`diffrunner`
   against a built pgrust + C PostgreSQL pair.
5. **P1 — expand workspace test/sanitizer coverage.** Grow the nightly test
   subset beyond 8 crates in shard-friendly batches and restore sanitizer
   wrappers (`scripts/pagepool-tsan.sh` restored in W83; broader wrappers
   remain absent) with explicit timeouts; W84 fixed W83-F1/F2 and promoted
   `pagepool_suite_a` and `global_alloc` into the default 34-target pagepool
   TSan set.
6. **P2 — clean up documentation/reference drift.** `scripts/check.sh` is
   restored as a shim over `scripts/ci/verify-all.sh` and the `doc-paths` lane
   now gates markdown path citations against `scripts/ci/doc_path_allowlist.txt`;
   keep shrinking that allowlist by resolving the remaining references to
   `docs/verification/`, `notes/`, `crates/context/`, stale design/code paths,
   missing `scripts/gravity-*` and other verification helpers, and the stale
   `scripts/pg-reference/README.md` gitignore claim.
7. **P1 — wire live pgrust drills.** The nightly `native-pg18-drills` job now
   executes `scripts/ops` backup/restore/PITR and the native-to-native
   replication self-checks inside `postgres:18` (official PG18 reference paths
   only). W29 adds the weekly Linux `live-smoke` job for pgrust
   `core`/`columnar`/`health`/`supervisor`; next, extend scheduled live pgrust
   drills to logical subscriber, physical replica, backup/restore with PG18
   tools, upgrade, soak, and bench against a built pgrust server while keeping
   native PG18 as the source-of-truth reference. W116 provides the gated
   `self-pitr` mode and offline tests (W119 extends it with concurrent-writer
   and small `pgrcolumnar` scenarios) and W134 adds that opt-in
   `experimental-live-drills` workflow (postgres:18 + built artifact) for
   self-PITR, replication TLS/SCRAM promotion, and split-brain, while keeping
   both out of `live-smoke`/PR gates. The W15 script gates additionally execute
   the offline `test_pitr_drill.sh`/`test_replication_drills.sh` self-tests.
   W145 adds a bounded weekly+manual `.github/workflows/soak-ci.yml` lane
   (disposable `postgres:18` container, default 10m 1k idle + 64 active,
   `soak_ci_report.py` artifacts, report-only thresholds by default; locally
   validated in Docker, hosted dispatch pending) and wires the soak offline
   tests into `script-dry-runs`; it is not a 24–72h replacement. W139's
   `w139-soak-24h-clean` 24h run is gap-tainted, not a clean PASS: `pmset -g
   log` proves host Clamshell Sleep at 02:39:34Z–06:22:43Z (13,389s sleep
   episode; `max_gap_s=13349 missed_intervals~453`) despite host `caffeinate`
   (which cannot override lid-close sleep). W169 adds local host-awake
   preflight/watch/verify-log tooling (`scripts/soak/host_wake_guard.sh` +
   `host_wake_guard.py`; offline `test_host_wake_guard.sh` wired into
   `script-dry-runs`) and `docs/runbooks/soak-host-wake-guard.md`; it is a
   local host guard, not a CI/hosted 24–72h runner. Live server coverage for
   backup/restore with PG18 tools, logical subscriber, upgrade, long 24–72h
   soak, and bench against a built pgrust server remains unwired in scheduled
   workflows; W174 locally validated native PG18.7 <-> pgrust 0.4 logical
   upgrade/migration in disposable Docker (evidence under
   `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w174-native-pg/`) and wired
   26 offline `test_native_pg_migrate.sh` cases into `script-dry-runs`, but
   hosted CI/live upgrade lanes are still open; clean 24h/72h evidence needs
   the owner to keep lid open+AC or manually `sudo pmset -a disablesleep 1`
   or use a dedicated wake-safe Linux host and rerun with
   preflight/guard/verify-log all clean (analyzer thresholds unchanged).
- W129 update: added a test-only, default-off `PGRUST_TEST_CHECKPOINT_HOLD`
  checkpointer hook (`crates/backend/postmaster/checkpointer/src/lib.rs`;
  marker/release handshake at a safe point before normal checkpoint start,
  bounded timeout/shutdown cleanup, fail-open marker failure, restartpoints
  never held, no Cargo.lock/dependency change) and rewired pgrust
  `checkpoint_interrupt` in `scripts/ops/fault_injection_drill.sh` to use it
  (old binaries without the hook explicit SKIP). Fresh Linux arm64
  fast-profile artifact (84 s build, external
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w129-ckpt/`) live results:
  pgrust `checkpoint_interrupt` **PASS** (marker seq 1 baseline released ->
  seq 2 pending held, CHECKPOINT blocked, starts/completes unchanged; process
  tree killed while held; restart crash recovery and exactly 500 committed
  rows/0 uncommitted row 9999); pgrust 5-mode regression (`kill9`,
  `page_corruption`, `wal_truncate`, `wal_corruption`, `checkpoint_interrupt`)
  **5 PASS/0 FAIL/0 SKIP**; old `w109-current` artifact explicit **SKIP**;
  native PG18.7 `checkpoint_interrupt` **PASS** (SIGSTOP path unchanged).
  Offline: checkpointer 19 tests passed (7 new hook tests), clippy OK,
  `bash -n`/`shellcheck` OK, security ratchet unchanged/OK. Still
  experimental/not production evidence: pending-checkpoint freeze only (not
  mid-write buffer/fsync interruption), one arm64 fast-profile build;
  release/x86_64, fsync/power-loss, and crash artifacts remain open. See
  `docs/production/fault-injection-lab.md` §4.2,
  `docs/production/fault-injection-matrix.md`, and
  `docs/production/fault-injection-pgrust-results.md` ("W129 follow-up").

### W157 local Linux release dry-run equivalent (2026-12-23)

With GitHub Actions disabled for the repository (`HTTP 422 Actions has been
disabled for this repository`), clean commit `43a5936828ebf478f5c0d503d2e293335644fa85`
was validated locally in Docker with the digest-pinned Debian 12
`rust@sha256:a339861...` image + Rust 1.96.0 and isolated caches under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w157-release/`: dist-profile
`main_main/full` build of all six binaries (359 s; max `GLIBC_2.34` each),
reproducible packaging
`pgrust-0.4-beta-linux-aarch64.tar.gz` (33,784,480 bytes, SHA-256
`05eceb3ac14a7f6dfb5819bb0ec45cdc688e2b9976edeee59e6aef9341604b7d`),
`scripts/release/generate_sbom.sh` with `cargo-cyclonedx 0.5.10` (CycloneDX
1.5, 1,046 components all in 1,161-package `Cargo.lock`, SHA-256
`b5845a3f5891006f2129aca3dcc3e009ca88cb30f8401482730d54bfe896d526`),
`assemble_release_assets.sh` + `--verify-only` + `sha256sum -c SHA256SUMS`
(deterministic `SHA256SUMS`/`MANIFEST.txt`, no signature/attestation files),
and `smoke_release_tarball.sh` in `postgres:18 --network none --user postgres`
PASS (`SMOKE_OK`: checksums/layout, six-binary `--version`/`--help`, fresh
`pg_controldata`/`pg_checksums`, live SQL/columnar server `build 43a5936`,
bounded `pg_waldump`). No release script/smoke issue found. This is local
dry-run evidence only: no tag/release, no signing/notarization, and no
provenance attestations were created or verified; hosted release dry-run and
tag-triggered `release.yml` runs remain blocked (Actions disabled), and Linux
x86_64, macOS build/smoke, `cargo-deny`/`cargo-audit` rerun, container
SBOM/Docker publish remain open. See
`docs/release/release-artifact-validation.md` §9 and
`docs/release/sbom-validation.md` §10.


### W160 local Linux x86_64 release dry-run equivalent (2026-12-23)

With GitHub Actions disabled (`HTTP 422 Actions has been disabled for this
repository`), clean current-main commit
`f781be701d7086bc59bc558d45647dec6be47368` was validated locally in Docker
`--platform linux/amd64` (Rosetta/VirtualApple emulation) using the
digest-pinned Debian 12 `rust@sha256:a339861...` image + exact Rust 1.96.0
with isolated caches/target under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w160-x86/` (host `~/.cargo` not
mounted writable): dist-profile `main_main/full` build of all six binaries
(950.52 s; 876-file share), all six stripped ELF64 x86-64 PIE max
`GLIBC_2.34` (`objdump -T`/`readelf --version-info` agree), reproducible
packaging `pgrust-0.4-beta-linux-x86_64.tar.gz` (36,493,132 bytes, SHA-256
`4212f691b3060c9a7206fe77a42721f8a38074b955b9fab3b8de51e98efd855c`, second
run byte-identical, `dirty: false`), source SBOM via
`scripts/release/generate_sbom.sh` with pinned `cargo-cyclonedx 0.5.10`
(CycloneDX 1.5, 1,046 components all in 1,161-package `Cargo.lock`, SHA-256
`bae53c94efb64576fa5887cb88c38eb6f3d0d336952ec6b2f16685ef6afe07e7`),
`assemble_release_assets.sh` + deterministic rerun + `--verify-only` +
`sha256sum -c SHA256SUMS` PASS (`SHA256SUMS` SHA-256
`e144e024db7717c37d4676d9a88cc30bfca5cf9cd81e1cc3092d10a988631528`,
`MANIFEST.txt` SHA-256
`76d8e99843bf10d6f10d01ba18246af61b2d60d56e4b916be89a0841d0d2f9aa`; no
signature/attestation files), and `smoke_release_tarball.sh` in amd64
`postgres@sha256:5bf055c7e002... --network none --user postgres` PASS
(`SMOKE_OK`: sidecar + 888 internal checksums, six-binary `--version`/`--help`,
fresh `pg_controldata`/`pg_checksums`, live SQL/columnar server `PostgreSQL
18.6 (pgrust 0.4-beta, build f781be7) on x86_64-unknown-linux-gnu, 64-bit`,
clean SIGINT, bounded `pg_waldump`; root→`runuser` re-exec also PASS). No
release script/smoke issue found. This is local dry-run evidence only: no
tag/release, no signing/notarization, and no provenance attestations were
created or verified; hosted release dry-run and tag-triggered `release.yml`
remain blocked (Actions disabled), and macOS build/smoke/signing,
`cargo-deny`/`cargo-audit` rerun, container SBOM/Docker publish remain open.
See `docs/release/release-artifact-validation.md` §10.

### W158 WALGEN repair-fault hardening + CI wiring (2026-12-23)

Offline repair write-path hardening plus cheap/experimental CI wiring,
validated locally on Linux arm64 Docker (`postgres:18 --network none --user
postgres`, reused W149 `postgres` artifact, fresh `pg_checksums`
`f2d0c252...`, fresh shim `7f4f0065...`) with evidence under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w158-walgen-ci/`:

- `scripts/ops/walgen_fault_shim.c` adds one-shot `write_tmp` (partial real
  write then error); shim self-test Linux PASS.
- `crates/bin/pg_checksums/src/{repair,main}.rs` harden `WALGEN.tmp`
  `create_new`/cleanup/loud stale-tmp refusal/post-rename fsync error
  semantics and distinguish refusal vs write failure; `walgen.rs` selects the
  canonical WAL generation chain from newest record downward and ignores
  off-chain duplicates from aborted/retried publishes; `crates/bin/pg_checksums/
  tests/cli.rs` adds stale-tmp, non-shutdown, multi-table plan-abort,
  permission-failure, duplicate-chain, and (Linux) shim-injected `open_tmp`
  EACCES / `write_tmp` EIO / `fsync_tmp` ENOSPC / `rename` EIO / `fsync_dir`
  EIO cases. Linux `cargo test --locked --offline --release -p
  pg_checksums_cli`: **56 CLI + 13 unit** passed (macOS: 55 CLI + 13 unit).
- `scripts/ops/walgen_fault_repair_drill.sh` adds six repair-fault/stale-tmp
  stages + `--json-report`; offline drill test **23 passed**;
  `scripts/ci/experimental_report.py walgen-fault-repair` validates 22 stages
  and exact case lists fail-closed.
- `scripts/ci/verify-all.sh --lane script-dry-runs` runs the new offline
  WALGEN tests (shim self-test PASS on Linux, explicit SKIP on macOS without
  `/proc/self/fd`); counts corrected (PITR 79, replication 65, WALGEN 23).
- `.github/workflows/experimental-live-drills.yml` stages the compiled shim
  in the build artifact and adds the gated `walgen` job (offline tests, live
  fault/repair drill + JSON validation, W152 lifecycle `--no-promote`
  regression; actionlint/YAML local PASS). Local Docker equivalent live drill
  **22 PASS stages** (three consecutive runs) and W152 **16 PASS stages**;
  hosted dispatch remains blocked by Actions disabled (HTTP 422).

### W162 local supply-chain audit rerun + syft inventory (2026-12-23)

With hosted Actions still disabled (`HTTP 422`), current tree
(`swarm/w162-supplychain-audit` based on `04a139e287`; `Cargo.lock` SHA-256
`eca614ee89e6023e83eb31ac839071bec1a7ecb9c5e53acf0c2de243c0bbf823`, 1,161
packages = 949 path/workspace + 212 crates.io + 0 git) was audited locally:
`scripts/release/supply_chain_audit.sh --full` in digest-pinned
`rust@sha256:a339861...` exited **0** in **1:50.85** with pinned `cargo-deny
0.22.3` (subset + full check: `advisories ok, bans ok, licenses ok, sources
ok`; 0 findings; 4 non-failing duplicate warnings; `deny.toml` unchanged) and
`cargo-audit 0.23.0` (1,688 advisories loaded, 1,161 crates scanned, 0
vulnerabilities/warnings); `cargo metadata --locked --no-deps` exit 0 (947
workspace members). Pinned `syft 1.58.0`
(`anchore/syft@sha256:1be4f32a...`) repo inventory via
`scripts/release/generate_sbom.sh --mode syft --version 0.4-beta` exited 0 in
7.921 s: CycloneDX 1.7, 17,234 components (1,710 unique), 2 licensed,
1,161/1,161 root lock packages covered, SHA-256
`20ccb7233d5b2f1024cc2e0b270231a3cc4e467ea5916f520f11bbcb4b4ca727`.
W157/W160 source SBOMs still validate (1,046 components, 148 licensed, all in
lock); syft scans of W157/W160 extracted tarballs/archive yielded 0 components
(binary-only artifacts lack OS package DB/embedded metadata). No script/fix
needed. Remaining: hosted Actions execution (`HTTP 422`), container
SBOM/provenance, Docker publish/digests, macOS signing/notarization,
provenance attestations; hosted dry-run/tag release unexecuted. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w162-supplychain/`,
`docs/release/supply-chain-baseline.md` §12,
`docs/release/sbom-validation.md` §12.


### W161 real filesystem/block-device fault lab + WALGEN recovery fix (2026-12-23)

- Added `scripts/ops/filesystem_fault_drill.sh` (+ 23-case offline
  `scripts/ops/test_filesystem_fault_drill.sh` and
  `scripts/ops/filesystem_fault_drill.Dockerfile`) for disposable privileged
  Linux Docker: loopback disk images + `dm-linear`/`dm-error` + ext4 mount,
  pgrust cluster on the mounted filesystem, bounded timeouts, helper cleanup
  (`dmsetup remove`, `losetup -d`, run dir removed unless `--keep`), evidence
  capture, `--check`, and `--json-report`.
- Feasibility probe (Linux 7.2.12-orbstack aarch64, Docker 29.8.2 arm64,
  `w161-powerloss-lab:local` = `postgres:18@sha256:5bf055c7...` +
  `dmsetup 2:1.02.205-2`, `e2fsprogs 1.47.2-3+b12`, `util-linux
  2.41.5-0+deb13u1` for the disposable image): `/dev/loop-control`,
  `/dev/loop0`, `/dev/mapper/control`, loop attach, `mkfs.ext4 -m 0`, mount
  and `dmsetup` work; `dmsetup targets` lists only `striped v1.7.0`,
  `linear v1.5.0`, `error v1.7.0` (driver 4.50.0, library 1.02.205).
  `dm-flakey`/`dm-delay` are **unavailable**; the drill records that and
  does not fake dropped writes/torn sectors/power loss.
- Live validation on the fresh Linux arm64 artifact built from current code
  (`rust:1.96-bookworm`, Rust 1.96.0 offline registry, fast-profile:
  `postgres` SHA-256 `72d5f01e3bebefc82497ff85602c21922e4a3d11430e40b1ad77ed88fb59e140`,
  `pg_checksums` `035bc1ac92da7ea08b39ce587dac6d4e10bf3bfc8b3957973aaa3586874e6f4e`)
  in `postgres:18 --network none --privileged`: **6 PASS stages** +
  `FILESYSTEM_FAULT_DRILL_RESULT: PASS` (JSON `status: PASS`,
  `true_power_loss: false`, `dm_flakey_available: false`):
  - `enospc-publish`: real ext4 ENOSPC (avail=250880B) failed SQL rc=1
    `No space left on device`; old WALGEN/CURRENT/table-dir unchanged;
    free+retry+clean restart rows=3:6; read-only `--check --wal-dir` PASS.
  - `enospc-repair`: real ENOSPC (avail=0) during `--repair-walgen` exit 1
    with write-failure/ENOSPC, no WALGEN/tmp, PGDATA hash unchanged; free
    space restored exact WALGEN (`repaired: 1`), reload rows=3:6, `--check`
    PASS.
  - `block-eio-publish`: real `dm-error` block EIO during columnar publish
    (SQL rc=2 connection dropped while the server PANIC/recovered on
    `Read-only file system`); old WALGEN/CURRENT intact; offline
    `e2fsck -fy` rc=0 + dm-linear restore + rw remount; committed rows=4:10
    survived, failed row absent; retry gen 9 + clean restart + `--check`
    PASS.
  - `block-eio-checkpoint`: real block EIO during `CHECKPOINT` (SQL rc=2,
    checkpointer PANIC/EIO logged); e2fsck/remount; committed columnar
    t=6:4013 and heap=3:6 survived, failed row absent; retry checkpoint +
    clean restart + `--check` PASS (gen 12).
  - `crash-kill9-remount`: SIGKILL of the whole pgrust process group while an
    open transaction had flushed an uncommitted publish, then loop/dm
    detach-reattach + ext4 remount: committed t=7:6033/heap=3:6 survived,
    uncommitted row 9001 absent, `WALGEN/CURRENT` normalized to
    `pgrc-walgen 1|14 763|15 763|` at gen 15.
- Real pgrust bug found and fixed: recovery cleanup left `WALGEN` naming an
  aborted publish generation above effective `CURRENT` (old artifact failed
  the drill's agreement check with `WALGEN latest gen 18 != CURRENT gen 15`;
  an earlier old-artifact probe on the same shape, stale gen 6 vs effective 3,
  observed offline `--check --wal-dir` failing with `missing_generation:
  WALGEN stamp names generation 6 above effective generation 3` plus the
  aborted WAL-record-ahead error, and `--repair-walgen` refusing). `storage_xlog` redo now
  records replayed `TABLE_DIR_GEN` stamps via
  `pgrc_am::walgen::note_recovery_stamp`, `pgrc_wal` end-of-recovery cleanup
  passes the matching effective stamp to
  `pgrc_write::cleanup::cleanup_dir_keeping_with_stamp`, and cleanup rewrites
  `WALGEN` through the durable tmp+fsync+rename+dir-fsync path when the live
  stamp's entries above effective are all aborted (base-manifest fallback
  included); stale/in-progress/committed/corrupt stamps are left untouched.
  Tests added in `pgrc_qa/tests/clog_fence.rs` (normalize with replayed stamp,
  derive without stamp, keep in-progress); host tests: `pgrc_write` 317
  passed/1 ignored, `pgrc_wal` 22, `pgrc_am` 223/6 ignored, `storage_xlog` 3,
  `pgrc_qa` suite 46. Hosted Actions remain disabled; offline tests are wired
  into `verify-all.sh --lane script-dry-runs` and the experimental `walgen`
  workflow job (offline only; live privileged job not wired).
- Remaining limits: **no true power-loss** (no power cut/VM discard), **no
  dropped/torn unflushed block writes** (`dm-flakey`/`dm-delay` absent on this
  OrbStack kernel), no actual container-kill/restart (process-group SIGKILL +
  lossless ext4 detach/remount), no hardware/NVMe/dm-flakey lab. At W161 time
  offline `pg_checksums --check --wal-dir` conservatively refused aborted
  publish WAL records ahead of effective generation; W165 added offline
  commit-status awareness (`xact.rs`: stopped-primary `pg_xact`+`pg_control`)
  so provably aborted ahead records are ignored/counted and check passes with
  repair no-op exit 0, while committed/in-progress/unknown/prepared remain
  conservative refusals; the W161 filesystem drill was updated accordingly.
  Evidence:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w161-powerloss/`.


### W171 update (2026-12-23): long-soak report cadence gap gate W139 final collect 2026-12-23: old-analyzer PASS (2089 rows, 0.9834 MB/conn, slope +0.0697 MB/h, 0 errors) but **gap-tainted** (Clamshell Sleep 02:39Z-06:22Z; cadence `max_gap_s=13349 missed_intervals=799 gaps=4`; W171 gated analyzer on read-only copy exits 1 `[FAIL] sample_cadence`), not a clean 24h PASS; thresholds unchanged, clean rerun requires wake-safe host + W169 guard.

- Added fail-closed sample-cadence gating to `scripts/soak/soak_report.py`
  via `--metadata` `sample_interval_s` or `--expected-sample-interval`,
  `--max-missed-intervals` default 0, top-level `cadence` summary and
  `sample_cadence` check (post sample excluded; missing expected interval/
  insufficient or non-monotonic elapsed fails closed). `soak_long.sh`
  checkpoints/`--collect` forward metadata-derived interval and keep
  `--status` gap warning/digest; memory/slope/error/timeout thresholds
  unchanged. Offline tests: `test_soak_long.sh` 117 checks and
  `soak_report.py --self-test` 10 cases (verify-all expectation updated),
  `soak_ci_report.py --self-test` 6 unchanged. Read-only copy of W139 running
  snapshot under `w171-long-soak-cadence/` now fails `sample_cadence`
  (`actual=681 limit=0`, `max_gap_s=13349`, 3 gaps) while
  `per_connection_memory`/`rss_slope`/errors PASS; W139 final collection via
  old worktree automation remains gap-tainted/incomplete (not a clean 24h
  PASS), and clean 24h/72h evidence on a wake-safe host remains open.

### W170 update (2026-12-23): experimental automatic failover state machine

- Added `scripts/replication/ha_auto_failover_drill.sh` (gated
  `--experimental-ha-auto-failover`, default exit 3 no temp dirs/artifacts,
  `--check`/`--dry-run`, bounded `--lease-ms`/`--renew-ms`/
  `--failure-timeout-ms`/`--timeout`, `--report`, reuse of pgrust artifact +
  official PG18 tools in disposable `postgres:18 --network none`). State
  machine `STABLE -> SUSPECT -> FENCING -> PROMOTING -> REJOIN` with terminal
  `REFUSED`, 3 localhost Perl TCP witnesses + majority lease epoch/renewal
  loop, bounded probes (SQL timeout, process table, lease renewal/expiry, sync
  standby state), and **local process-stop fencing only**
  (`fencing_kind=local_process_stop`; SIGCONT+SIGKILL old-primary tree +
  process-table/write-probe confirmation; not STONITH/remote/hardware/storage
  fencing). Negative B witness minority 1/3 + proxy partition: renewal
  `NO_MAJORITY`, canceled SyncRep local-only row 902, epoch 2 promotion 1/3
  `REFUSED NO_MAJORITY` (no fence/promote, standby recovery, no timeline 2),
  stale epoch 1 0/3 `STALE_EPOCH`. Negative C epoch 2 majority 3/3 + injected
  fence confirmation failure: `FENCE_UNCONFIRMED` refusal, no promote, old
  primary alive, no dual-write. Positive A SIGSTOP primary + expired lease +
  partition: bounded SQL probe failure, failure window, epoch 2 majority 3/3,
  local process-stop fence confirmed before `pg_promote(true, timeout)`,
  timeline 1->2, acked rows 900/901 checksum preserved, local-only 902 absent,
  copied sync names cleared, row 904, no dual-writable rows; rejoin via
  official `pg_basebackup`+`pg_verifybackup` async->sync with checksums
  matched (lab failover RTO 3634 ms, single-host observation only not SLA).
- Added `scripts/ci/experimental_report.py ha-auto-failover` fail-closed
  validator + `scripts/replication/test_ha_auto_failover_report.py` (17 Python
  report tests), extended `scripts/replication/test_replication_drills.sh`
  (+11; 97 host/96 `postgres:18` where python3 report case is skipped), wired
  Python report tests into `verify-all.sh --lane script-dry-runs`, and added
  gated `ha_auto_failover` input/job in
  `.github/workflows/experimental-live-drills.yml` (local actionlint PASS,
  hosted dispatch pending). Live `postgres:18 --network none` on reused W140
  artifact (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w170-ha-auto-failover/`):
  drill PASS exit 0 (7 steps, 14 s), report validator PASS, 14 live-report
  tamper mutations rejected exit 1; no pgrust Rust bug/fix.
- Remaining: production HA/failure detector/consensus, multi-host
  partitions/time skew/storage-level lease fencing, STONITH/hardware/remote
  fencing, production RTO/RPO/SLA guarantees, autonomous reconciliation/
  automatic rejoin, real power-loss/fsync faults, long-duration soak,
  x86_64/release, hosted workflow dispatch, and pgrust promotion/failover
  remains gated/experimental (native PG18 is source of truth).

### W181 update (2026-12-23): experimental multi-container HA/quorum/container-stop fencing drill

- Added `scripts/replication/ha_multicontainer_drill.sh` + helper
  `scripts/replication/ha_multicontainer_node.sh` (gated
  `--experimental-ha-multicontainer`, default exit 3 no temp dirs/containers/
  networks/volumes; `--check`/`--dry-run` validates artifact/options without
  Docker; bounded `--lease-ms`/`--renew-ms`/`--failure-timeout-ms`/`--timeout`;
  `--report`, `--keep`; container-internal ports 5432 refused; no published
  host ports). Creates an isolated user-defined Docker bridge network with
  separate containers/PID/network namespaces: pgrust primary, pgrust sync
  standby (`s1`), 3 independent Perl TCP witness containers with persistent
  per-witness state volumes, coordinator/tooling container on official local
  `postgres:18` (pgrust artifact bind-mounted read-only; data in 5 named
  container-local volumes; database processes drop to `postgres`).
- Live validation on reused W168 Linux arm64 artifact (`f1f6ea6c2e`,
  tarball SHA-256 `97b6218d...825ae`) with local `postgres:18` image
  (`psql 18.7`): PASS exit 0 (9 steps), validator PASS.
  Positive: epoch 1 3/3, acked rows 900/901 checksum
  `2:630ae183...` timeline 1, healthy renewals; real `docker network
  disconnect` container failure injection -> bounded SQL probe `timeout`;
  local-only row 902; synchronous row 903 waited on `SyncRep` and bounded
  client timeout with no ack and no commit; failure window + lease expiry;
  witness majority epoch 2 3/3; automatic external container-stop fence
  (`docker stop --timeout 5`, running true->false exit 0, post-fence write
  probe rejected `connect_failed_rc=2`) confirmed before
  `pg_promote(true, 30)=t`; timeline 1->2; acked checksum preserved;
  local-only 902 absent; copied sync names cleared; post-promote row 904;
  bounded client retry to standby container IP succeeded attempt 2 (1 failed
  readonly, 1686 ms); lab failover RTO 6326 ms (single-Docker-host observation
  only, not SLA). Rejoin removed old primary container/volume, rebuilt from
  promoted via official `pg_basebackup` + `pg_verifybackup`, async->sync
  (`received_tli=2`, full checksum `4:9be9392b...`, new sync rows 910..912
  checksum `3:f1304511...`, final checksum `7:5875c2f0...`). Negative B stopped
  witness containers w2/w3: renewal and epoch 3 promotion 1/3 `NO_MAJORITY`
  refused (no fence/promote, standby recovery, timeline unchanged); stale
  epoch 1 0/3 `STALE_EPOCH`. Negative C network disconnect + injected
  container-stop failure (nonexistent target rc=1) with majority epoch 4 3/3:
  `FENCE_UNCONFIRMED` refusal, no promote, old primary alive, standby rejects
  write row 907, timeline unchanged, restore resumes sync replication.
  Flags: `experimental_ha_multicontainer=true`, `production_supported=false`,
  `automatic_failover=true` (exercised), `automatic_fencing=true`,
  `fencing_kind=container_stop`, `fencing_scope=local_docker_daemon`,
  `multi_host=false`, `consensus_simulation=true`, `stonith_proof=false`,
  `production_fencing=false`.
- Added `scripts/ci/experimental_report.py ha-multicontainer` fail-closed
  validator + `scripts/replication/test_ha_multicontainer_report.py` (15
  Python report tests, synthetic valid + tamper rejection for flags/topology/
  quorum/fence-before-promote/no-silent-ack/checksums/negatives/rejoin/RTO/
  cleanup), extended `scripts/replication/test_replication_drills.sh` (+10;
  now 107 passed/0 failed), wired new Python report tests into
  `scripts/ci/verify-all.sh --lane script-dry-runs`. Default cleanup removed
  all containers/network/5 volumes (leftovers 0/0/0; no host ports). Evidence:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w181-ha-multicontainer/`
  (`report.json`, `drill-stdout.log`, `drill-stderr.log`,
  `validator-summary.txt`); no pgrust Rust bug/fix.
- Remaining: single Docker host/local Docker daemon only (containers on one
  bridge are not multi-host or physical failure domains), simplified witness
  consensus simulation (no Raft/Paxos/Byzantine or production lease service),
  container_stop fencing only (no STONITH/out-of-band power/network/storage
  fencing or storage-level lease enforcement), no production failure detector
  or guaranteed RTO/RPO/SLA, no autonomous continuous reconciliation/automatic
  rejoin, no multi-failover long soak or power-loss/fsync faults, x86_64/
  hosted workflow dispatch pending; pgrust promotion/failover remains
  gated/experimental and native PG18 remains source of truth.

## W169 host-awake guard / W139 gap root cause update (2026-12-23)

- **W139 Clamshell Sleep root cause:** saved `pmset -g log` capture
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w139-soak/pmset-sleep-wake-2026-12-23.log`
  records `10:39:34 +0800` (`02:39:34Z`) `Entering DarkWake state due to
  'Clamshell Sleep'` on AC, `10:39:39 +0800` `Entering Sleep state due to
  'Clamshell Sleep' ... Using Batt (53%)`, periodic DarkWake/Maintenance
  Sleep cycles, and `14:22:43 +0800` (`06:22:43Z`) `Wake from Deep Idle ...
  Using BATT`. Host `caffeinate -dimsu -t 120000` PID 23344 had
  `PreventSystemSleep`/idle assertions but cannot override clamshell sleep.
  `host_wake_guard.sh --verify-log` on that capture reports max_sleep_s=13389
  (3h43m09s), total_sleep_s=13329, clamshell_events=2, wake_events=1,
  darkwake_events=12 and exits 1; status snapshot
  `w139-soak/status-gap-check-0635z.txt` reports `max_gap_s=13349
  missed_intervals~453`. W139 is incomplete/gap-tainted evidence, not a clean
  24h PASS; analyzer thresholds are unchanged.
- **W169 tooling:** `scripts/soak/host_wake_guard.sh` (`--check`,
  `--preflight-file`, `--watch`/`--start`, `--status`, `--verify-log`;
  `scripts/soak/host_wake_guard.py` helper) checks macOS AC/battery,
  AppleClamshellState, caffeinate assertions and recent pmset events; Linux
  sysfs power/lid + systemd-inhibit; monitors wall-clock gaps/lid/power/
  caffeinate and pmset sleep events; verifies saved pmset or monitor logs with
  default `--max-sleep-s 0` and any clamshell/incomplete sleep failing.
  Offline 146-check `scripts/soak/test_host_wake_guard.sh` (PATH shims/fixture
  including W139 clamshell gap, clean watch, gap/lid/battery/TERM/status) is
  wired into `verify-all.sh --lane script-dry-runs`; `docs/runbooks/
  soak-host-wake-guard.md` records the owner/run flow. Local validation
  evidence is under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w169-soak-guard/`.
- **Remaining gap / owner action:** guard does not and cannot prevent
  clamshell sleep or change host power settings (no sudo/pmset writes). The
  next clean 24h/72h rerun requires lid open on AC + caffeinate covering
  hold+margin, owner-run `sudo pmset -a disablesleep 1` (restore after), or a
  dedicated Linux host/VM configured never to suspend; pass preflight+watch
  status+both verify-log checks (exit 0) before calling the run clean. Any
  violation/gap means preserve/collect partial evidence honestly and rerun in
  a fresh output directory. Bounded hosted soak lane still does not replace
  24–72h host evidence.

### W168 local container image packaging/SBOM validation (2026-12-23)

- Added and locally validated a production-oriented prebuilt-tarball
  container path: `scripts/release/build_container_image.sh`,
  `scripts/release/container/Dockerfile`,
  `scripts/release/container/entrypoint-wrapper.sh`,
  `scripts/release/smoke_container_image.sh`,
  `scripts/release/generate_container_sbom.sh`,
  `scripts/release/test_build_container_image.sh` (40 hermetic offline
  checks; wired into `verify-all.sh --lane script-dry-runs`). No crates,
  `Cargo.lock`, `deny.toml`, or existing root `Dockerfile`/`scripts/build-image.sh`
  changed.
- Fresh current-commit artifacts (clean base `f1f6ea6c2e`, includes W165
  pg_checksums) built in digest-pinned Debian 12 builders with Rust 1.96.0:
  arm64 dist 9m03s / x86_64 emulated 15m10s; all six max `GLIBC_2.34`;
  deterministic tarballs `97b6218d...825ae` (aarch64, 33,809,557 B) and
  `6b351668...75cb9` (x86_64, 36,500,462 B); fresh source SBOM 1,046
  components SHA-256 `909f50e7...27a7a`.
- Container packaging uses digest-pinned
  `postgres@sha256:5bf055c7...` (PostgreSQL 18.7-1.pgdg13+5, Debian 13.8),
  rootless `USER postgres` (uid 999), all six pgrust binaries + share + docs,
  OCI labels, `pg_isready` healthcheck, PG18 PGDATA layout, and an entrypoint
  wrapper fixing pgrust `psql`'s `/var/run/postgresql` socket host. Local
  build-only, no push: byte-identical rerun OCI archives arm64
  `083f74d1...ba9c1` (202,885,120 B, manifest
  `sha256:ea26eb2a...c1e5`, config `sha256:7c3c5d8c...42c2d`) and x86_64
  `151fbc71...8c53c` (206,508,032 B, manifest `sha256:b358e83e...a7fd`,
  config `sha256:2473a153...3263`); live non-root + detached
  entrypoint/initdb/psql/`pg_isready`/SIGINT smoke PASS both arch (x86_64
  emulated under QEMU on arm64 Docker, no host mounts/network, cleanup).
- Container SBOMs with pinned `anchore/syft@sha256:1be4f32a...` (1.58.0):
  153 components each (148 Debian `pkg:deb` OS packages, Debian 13.8 OS, 4
  gosu Go modules), root `pgrust 0.4-beta`; stored SHA-256 arm64
  `3fc83d0d...da86f`, x86_64 `14ed985f...d6670`; syft did not identify
  pgrust binaries as package components (documented gap; labels/BUILD_INFO
  cover identity); source SBOM overlap `(name,version)` = 0; syft
  serial/timestamp makes SBOM SHA-256 run-dependent.
- Evidence: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/`
  (`README.md`, `logs/`, `out/`, `image/`, `sbom/`); docs recorded in
  `docs/release/release-artifact-validation.md` §12,
  `docs/release/sbom-validation.md` §13,
  `docs/release/supply-chain-baseline.md` §14.
- Remaining gaps/blockers: no registry publish or published immutable digest
  recording; hosted Actions disabled (`HTTP 422`) so no hosted workflow
  container job/run evidence; no cosign/notation image signature or
  provenance/SBOM attestation/upload/`gh attestation verify`; base-image 18.7
  client tools vs pgrust 18.6 compatibility/base policy review; root source
  `Dockerfile` still tag-pinned `RUST_IMAGE`/old 18.6 base; syft binary
  identification gap; x86_64 smoke emulated not native; existing macOS
  signing/notarization, Action SHA pinning, and PGO/tuned/universal gaps.

### W174 native PG18 <-> pgrust logical migration validation (2026-12-23)

- **New/changed tooling:** `scripts/ops/native_pg_migrate.sh` (pgrust 0.4 /
  PostgreSQL 18 source -> brand-new official native PostgreSQL 18 target via
  official PG18 `pg_dump`/`pg_restore`/`psql`/`initdb`/`postgres`, optional
  `--globals` via `pg_dumpall --globals-only`, private socket/new port,
  empty/new datadir, SHA-256 dumps, fail-closed `pgrcolumnar` refusal by
  default with explicit `--convert-columnar-to-heap` plain-SQL heap
  conversion, unsupported-extension/non-UTF8/non-empty/non-pgrust-target
  refusals, verification of tables/access methods/counts/MD5 checksums/views/
  sequences/indexes/constraints/extensions/LOs/roles), offline
  `scripts/ops/test_native_pg_migrate.sh` (26 cases incl. logical-upgrade
  non-UTF8 guard; wired into `verify-all.sh --lane script-dry-runs`), and
  `scripts/ops/logical_upgrade.sh` localized source-encoding guard refusing
  non-UTF8 databases before dump/target creation (dry-run and real; no dump
  or target created). Preflight code unchanged.
- **Live local drill (Linux arm64 Docker `postgres:18 --network none`,
  non-root `postgres`, official PG18.7 tools, W168 pgrust 0.4 arm64 artifact
  commit `f1f6ea6c2e`/SHA-256 `97b6218d...825ae`):** native PG18.7 UTF8
  source (multiple DBs, enum/domain/JSONB/arrays/bytea/FKs/views/sequences/
  indexes/comments/LO 43 B/pgcrypto+hstore+uuid-ossp/roles/DB comment+
  work_mem/LATIN1 negative) -> `preflight_upgrade.sh` online
  `PASS 36/WARN 7/FAIL 0` native flavor + offline `PASS 30/WARN 3/FAIL 0`
  with byte-identical stopped datadir manifest -> `logical_upgrade.sh`
  dry-run/real exit 0 (3 DBs/9 tables/9 checksums) with independent pgrust
  target value/object verification; non-UTF8 LATIN1 source refused early
  (exit 1, no files). pgrust 0.4 source (ordinary `plaindb`/`analytics`/
  `postgres` + `appdb` with `pgrcolumnar.events`) -> `native_pg_migrate.sh`
  dry-run/real with `--globals` exit 0 (9 tables/9 checksums/4 views/4
  sequences/14 indexes/16 constraints/LO/roles; independent native target
  queries matched); columnar default refusal exit 1 lists
  `appdb:public.events` and leaves empty target untouched/no dump; explicit
  `--convert-columnar-to-heap --globals` exit 0 (3 tables/3 checksums/1 view/
  3 indexes/3 constraints, target AM `heap`, no `pgrcolumnar` AM, events 3
  rows/sum 9 values, view/FK/index/roles verified). Refusals: pgrust target
  binaries, non-empty datadir (sentinel unchanged), unsupported target
  extensions (no dirs created). No pgrust Rust bug fixed; script/docs only.
- **Validation:** `test_native_pg_migrate.sh` 26 passed/0 failed (bash
  3.2.57 host), `test_preflight_upgrade.sh` unchanged PASS, bash -n/
  shellcheck changed scripts PASS, `verify-all.sh --lane script-dry-runs` and
  `--lane doc-paths` PASS, `git diff --check` PASS.
- **Evidence:** `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w174-native-pg/`
  (`README.md`, `env.log`, `artifact-sha256.txt`, `logs/`); docs
  `docs/production/upgrade-live-results.md` W174, `docs/runbooks/upgrade.md`
  §7.5, `docs/architecture/format-and-upgrade-policy.md` §2.6/§3.3/§6,
  `docs/production/{GOALS,README,verification-gaps}.md`.
- **Remaining gaps:** production cutover/rollback drill, TLS/SCRAM/config
  handoff, large-scale timing/space, x86_64/release and hosted CI live job;
  database-level owners/ACLs/comments/settings, tablespaces, slots/
  subscriptions, cross-DB snapshot consistency remain manual; columnar
  reloptions/partitioned conversion and manual-export rehearsal; non-UTF8
  conversion path (refusal by design); v0.3 -> v0.4 pgrust upgrade and
  cross-version marker/catalog drills remain open.


### W177 migration metadata/globals and tablespace/replication closure (2026-12-23)

- **New/changed tooling:** `scripts/ops/logical_upgrade.sh` and
  `scripts/ops/native_pg_migrate.sh` gained/improved `--globals`
  (`pg_dumpall --globals-only` into mode-0600 dump-dir artifacts, bootstrap
  superuser `CREATE/ALTER ROLE ... WITH` filtered, role attributes/settings
  verified, contents never logged) and new `--metadata` (requires
  `--globals`; restores without `--no-owner --no-privileges`, applies/verifies
  database owner/ACL/comment/settings from `pg_database`/`pg_db_role_setting`
  and verifies schema/table/view/sequence/function owners/effective ACLs/
  comments and publications). Default behavior still restores with
  `--no-owner --no-privileges --no-tablespaces` and now explicitly warns what
  was not migrated. Both fail closed before dump/target creation on
  non-default source tablespaces (`pg_tablespace.oid >= 16384`), replication
  slots (`pg_replication_slots`) and subscriptions (`pg_subscription`).
- **Live local drill (Linux arm64 Docker `postgres:18 --network none`,
  non-root `postgres`, official PG18.7 tools, reused W168 pgrust 0.4 arm64
  artifact `f1f6ea6c2e`/SHA-256 `97b6218d...825ae`):** native PG18.7 source
  fixture (roles with passwords/`statement_timeout`, DB owner/ACL/comment/
  settings, schema/table/view/sequence/function owners/grants/comments,
  publication, LOs/extensions) -> `logical_upgrade.sh --globals --metadata`
  exit 0 (3 DBs/7 tables/7 checksums; independent pgrust target matched all
  metadata/data); pgrust 0.4 source (ordinary metadb + columnar appdb) ->
  `native_pg_migrate.sh --globals --metadata` exit 0 (1 DB/4 tables/4
  checksums/1 view/2 sequences/6 indexes/9 constraints/1 LO; independent
  native target matched); columnar default refusal with metadata flags exit 1
  (`appdb:public.events`, no dirs), `--convert-columnar-to-heap --globals
  --metadata` exit 0 with heap AM/no `pgrcolumnar`, owner/grants/comments/DB
  metadata/data verified. Negatives: tablespace refusal both source
  flavors/scripts, slot refusal both flavors/scripts, subscription refusal
  (`w177_sub`), non-UTF8 refusal, metadata-without-globals exit 2, non-empty
  sentinel unchanged, overlapping datadir refused, post-restore `--verify-sql
  false` failure leaves source logical snapshot unchanged and target/dumps
  preserved; logs/meta/evidence secret scan clean, globals SQL mode `0600`.
  Script-only fixes during live validation: `pg_db_role_setting` settings
  capture, `relkind::text` and `acldefault(::"char")` SQL casts, PUBLIC ACL
  revoke.
- **Validation:** `test_native_pg_migrate.sh` **38 passed, 0 failed** (bash
  3.2.57), bash -n/shellcheck changed scripts PASS, existing
  `verify-all.sh --lane script-dry-runs` wiring unchanged, docs updated
  (`upgrade-live-results.md` W177, `upgrade.md`,
  `format-and-upgrade-policy.md`, `production/{GOALS,README,verification-gaps}.md`),
  evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w177-migration-metadata/`.
- **Remaining:** tablespaces/slots/subscriptions refused not auto-migrated;
  cross-DB snapshots; role password-login/rotation verification; production
  cutover/TLS; large-scale/timing/x86_64/release/hosted CI; columnar
  reloptions/partitioned conversion and v0.3 metadata rerun.
  (Superseded in part by W191 below.)

## W191 update (2026-12-24): migration tablespace mapping and replication plans

- **Closed (small-scale arm64 live):** `logical_upgrade.sh` and
  `native_pg_migrate.sh` now support repeatable `--tablespace-map OLD=NEW`
  + `--tablespace-dir NEW=ABS_DIR` (every source non-default tablespace
  mapped once; duplicate/unknown/conflicting, missing/unreferenced dir,
  relative/symlink/non-empty/group-other-writable/not-owner-owned/overlapping
  dirs and non-bootstrap owners without `--globals` refused before
  dump/target writes) and `--slot-mode/--subscription-mode
  refuse|manifest` + `--replication-plan FILE` (default refuse; manifest =
  new mode-0600 non-secret plan, conninfo `REDACTED` server-side, never
  overwritten, not created on `--dry-run`). Mapped runs use
  `pg_dumpall --roles-only`, create target tablespaces fresh, rewrite
  `TABLESPACE`/`default_tablespace` DDL, and verify placement + owners;
  dumps use `--no-subscriptions` and targets verify slots/subscriptions = 0.
- **Live evidence:** disposable Docker `postgres:18 --network none` (PG18.7,
  non-root `postgres`), reused W168 pgrust 0.4-beta arm64 artifact
  (`f1f6ea6c2e`, tarball `97b6218d...825ae`): native -> pgrust with 2 mapped
  tablespaces + slot/subscription manifest exit 0; pgrust -> native with
  1 mapped tablespace + physical-slot manifest exit 0; active-slot manifest,
  pgcrypto 1.3->1.4 upgrade and SCRAM login/rotation drills PASS; negatives
  (unmapped/duplicate/missing-dir/non-empty/unsafe, default refuse) fail
  closed with no writes. Secret scan: no test password/conninfo outside
  fixtures (globals SQL 0600 holds only SCRAM hashes). Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w191-migration-tablespaces/`.
- **Validation:** `test_native_pg_migrate.sh` **68 passed, 0 failed** (was
  38); bash -n/shellcheck clean; docs updated (`upgrade-live-results.md` W191,
  `upgrade.md`, `format-and-upgrade-policy.md`,
  `production/{GOALS,README,verification-gaps}.md`); no Rust changes.
- **Remaining gaps:** slots/subscriptions manual-recreate only (LSN reset,
  resync, conninfo intentionally not stored); active slots/subscribers need
  operator stop/resync; cross-DB snapshot consistency; simple-identifier
  tablespace names only; target tablespace dirs outside target datadir must
  be preserved/backed up; large-scale/timing, x86_64/release, macOS/Windows
  live, crash-during-target-creation, production cutover/TLS **NEEDS-VERIFICATION**.

## W197 update (2026-12-24): migration fidelity tail

- **Role password login verification (both scripts):**
  `--test-role-login USER:PASSFILE` (requires `--globals`, repeatable)
  verifies preserved non-empty `pg_authid.rolpassword` hash equality and
  `rolcanlogin`, then proves live SCRAM login with the passfile password
  (env only) plus wrong-password rejection under a temporary target
  `pg_hba.conf` rule that is restored/reloaded. Now **verified live both
  directions** (native PG18.7 <-> pgrust 0.4, 2 roles each way, wrong-password
  negative fail-closed with `pg_hba.conf` restored); rotation/policy itself
  remains manual, and the live login targets the `postgres` database
  (default PUBLIC CONNECT) with source superuser needed to read hashes.
- **Extension version updates:** preflight warns on source-vs-target
  `default_version` mismatches in both scripts and `--update-extensions`
  fail-closed `ALTER EXTENSION UPDATE`s any restored extension below the
  target default. Verified live: pgcrypto 1.3->1.4 and hstore 1.4->1.8 in
  both migration directions with data intact, plus a standalone genuine
  ALTER drill (md5 unchanged). Gap: `pg_dump` emits no extension `VERSION`,
  so `pg_restore` normally creates at target default and the script ALTER
  branch runs 0 times (`extensions_updated=0`) — the branch is guarded by
  offline/dry-run tests and the standalone drill, not a live script-level
  ALTER.
- **Cross-DB snapshot consistency:** `--pre-dump-check` records per-database
  `pg_current_xact_id`/snapshot xmin/other-open-transaction counts and warns
  on differing xids; `--require-quiesced` fails closed on open/active writer
  transactions at check time (live negative with `pg_sleep` txn PASS, clean
  positive PASS). Gap remains: this is **not** atomic cross-database
  consistency — writers starting after the check are not fenced; freeze
  writes/final dump procedure still applies.
- **Validation:** `test_native_pg_migrate.sh` **86 passed, 0 failed** (was
  68); bash -n/shellcheck clean; docs updated (`upgrade-live-results.md`
  W197, `upgrade.md`, `format-and-upgrade-policy.md`,
  `production/{GOALS,README,verification-gaps}.md`); no Rust changes.
  Evidence: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w197-migration-extupdate/`.
- **Remaining gaps:** script-level extension ALTER trigger path,
  cross-DB atomicity, slots/subscriptions manual recreate (W191),
  large-scale/timing, x86_64/release, macOS/Windows live,
  crash-during-target-creation, production cutover/TLS
  **NEEDS-VERIFICATION**.

## W173 update (2026-12-23): real v0.3.1 -> v0.4 upgrade closure

- **Closed:** real cross-version pgrust upgrade from git commit `1bc8065fa9`
  (`v0.3.1`) to current `v0.4-beta` was built and executed live on Linux
  aarch64 in disposable `postgres:18 --network none` as non-root `postgres`
  with official PG18.7 tools. v0.3.1 shipped only `postgres`
  (SHA-256 `ca214f2a...fad1334`; `pgrust 0.3.1 (PostgreSQL 18.6 compatible)`)
  and used official PG18 initdb/psql/share. Covered: fresh v0.3.1 cluster with
  ordinary tables/PK/FK/checks/unique+nonunique indexes/sequences/views/jsonb/
  UTF-8/role plus a real v0.3 `pgrcolumnar` table (single main-fork segment
  `base/16385/16455`, first 8 bytes `3165726f74736263` little-endian
  `V1_MAGIC`, old `CB_VERSION=8`); online/offline `preflight_upgrade.sh`
  positive `--scan-v03-columnar` detection (1 hit/1515 files, WARN) with
  zero-mutation read-only manifest proof and online `online.roles` warning;
  direct v0.4 startup accepting legacy absent `PGRUST_FORMAT` on ordinary data
  (marker remains absent) and refusing v0.3 columnar SELECT/INSERT/UPDATE/DELETE
  with typed `0A000` (old file unchanged; v0.4 `pg_checksums --check` refuses
  `V1_MAGIC` read-only); `logical_upgrade.sh --all-databases` restoring 3
  databases including `CREATE ACCESS METHOD pgrcolumnar` + v0.3 columnar data
  into fresh v0.4 format (`LOGICAL_UPGRADE_OK databases=3 tables=5 checksums=5
  columnar=1`; identical source/target snapshots/sequences/views/UTF-8/jsonb;
  marker valid; new `pgrc_*` layout, no V1_MAGIC); source `base/` and columnar
  hash unchanged; failed partial-restore safety (injected pg_restore failure:
  exit 1, temp run cleaned, partial target schema/0 rows preserved, source
  intact); v0.3.1 snapshot rollback intact; same-format swap between v0.4
  builds `f1f6ea6` and `43a5936` preserving 162-byte `PGRUST_FORMAT` and
  ordinary/columnar data across A→B→A. Evidence:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w173-upgrade/`;
  `docs/production/upgrade-live-results.md` W173; `docs/runbooks/upgrade.md`;
  `docs/architecture/format-and-upgrade-policy.md`.
- **Script/test changes:** `scripts/ops/preflight_upgrade.sh` now WARNs (not
  FAILs) for a missing `initdb` in `--current-pgrust-bin` (legacy v0.3.x
  shipped only `postgres`; target still FAILs if initdb missing);
  `scripts/ops/test_preflight_upgrade.sh` adds legacy-current/target-noinitdb
  plus positive/negative `--scan-v03-columnar` tests and is wired into
  `scripts/ci/verify-all.sh --lane script-dry-runs`; help text in preflight/
  logical_upgrade updated for the verified v0.3.1 server + official PG18
  `pg_dump` path. No Rust engine bug or logical-upgrade logic change needed.
- **Still open:** native PostgreSQL 18 interop/source-target upgrade drill
  (separate workstream); globals/roles (`app_ro`)/tablespaces/owners/ACLs/
  database settings not restored by per-DB logical script (manual globals SQL
  + metadata apply required); v0.3.1 columnar UPDATE/DELETE/flush helpers
  absent; large/multi-segment columnar, reloptions/`sorted_by`, extension
  version changes; production cutover/TLS/service handoff; hosted CI.

## W179 update (2026-12-23): encrypted logical backup + verified offsite copy

- **Encrypted logical backup + verified offsite copy/restore closure:**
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


## W178 live observability metrics/alert validation (2026-12-23)

Local Linux arm64 Docker validation on the W168 pgrust 0.4-beta arm64 release
tarball (`f1f6ea6c2e`, SHA-256 `97b6218d...825ae`) with digest-pinned
`rust@sha256:a339861...`, `prom/prometheus@sha256:a6f2ddb4...` (3.17.0) and
`prometheuscommunity/postgres-exporter@sha256:3b8e05a8...` (0.21.1). New
`deploy/monitoring/live_observability_drill.sh` (`--help`/`--check`/`--dry-run`/
`--artifact-dir`/`--evidence-dir`/`--observe-seconds`/`--allow-pull`/`--keep`)
and `live_observability_check.sh` passed: default `pgrust.instance_aux=off`
with closed aux port and healthy healthcheck; opt-in mTLS native
`GET /metrics` 200 (26 gauges, `text/plain; version=0.0.4; charset=utf-8`) and
`/v1/status` schema; missing/foreign client cert, wrong CA and plaintext HTTP
rejected before HTTP 200; `POST /metrics` 405 JSON; live workload, rollback,
errors, CHECKPOINT and optional `pgrcolumnar` PASS; `healthcheck.sh --json`
healthy exit 0 and stopped exit 2; watcher telemetry incl. admission NOTICE
queue/slow-query/TLS/disk gauges and healthcheck exit 2 after stop;
`postgres_exporter` `pg_up 1`/load_error 0/10 `pgrust_*` samples; Prometheus
targets up, 26 native + 10 SQL contract names queried with expected values, 39
rules in 7 groups, 0 alerts, 10 s stability (6+6 scrapes), `honor_labels: true`
preserves `identity_info{instance}`, promtool check config/rules/test rules
(39 firing + healthy baseline cases) PASS, native metrics lint strict exit 0
(default lint only two known `_ms` naming warnings); after stopping pgrust and
exporter, both `up` series 0, `PgrustInstanceDown` pending (`for: 2m` firing
covered by unit test), aux `/metrics` refused. Fixed real `healthcheck.sh`
process-fallback bug (skip inaccessible/zombie/wrapper `pgrep` candidates;
regression test added, `deploy/monitoring/tests` 12 tests OK); new
`scripts/ops/test_observability_live_drill.sh` 8 passed/0 failed wired together
with monitoring unittests into `verify-all.sh --lane script-dry-runs`
(`script-lint`, `doc-paths`, `security-ratchet` also pass); no Rust changes.
Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w178-observability/`;
details in `docs/production/observability-live-results.md` W178. Remaining:
single disposable primary (no real standby replication positive metrics/
archiver failures), watcher `.prom` not scraped through actual `node_exporter`,
SQL/log/drill alert rules tested with promtool synthetic series rather than
Alertmanager notification or 2m live firing, no dashboards, optional
`queries.sql` ext sections, pre-existing `_ms` naming lints, no hosted/x86_64.

## W180 clean-host systemd/supervisor containment live drill (2026-12-23)

Local Linux arm64 Docker drill (`ubuntu:24.04` + apt-installed systemd 255.4,
dbus, procps/psmisc, iproute2, util-linux, openssl, python3; `--network none`,
no host ports) on W168 pgrust 0.4-beta arm64 artifact (`f1f6ea6c2e`, tarball
SHA-256 `97b6218d...825ae`, `main_main/full`, PostgreSQL 18.6 compatible),
with official PostgreSQL 18.7 psql (from `postgres:18` + libs) for SQL/TLS.

- **Clean-host baseline (`clean-host-validation.sh/log`):** root-owned 0755/0644
  read-only `/opt/pgrust` release tree + installed `docs/runbooks/operations.md`
  (tarball still omits docs), `/etc/pgrust/pgrust.env` 0640 root:postgres,
  postgres account, PGDATA `/var/lib/pgrust` 0700 postgres:postgres,
  `/run/pgrust` 0755, `/var/log/pgrust` 0750, `deploy/security` hardening
  config/HBA templates + self-signed server.crt/key (key 0600). Verified no
  write access for postgres to release/docs; root `postgres` and `initdb`
  refused exit 1 (no leftovers); child stack limit 67092480 soft/hard bytes,
  `RUST_MIN_STACK=33554432`, uid 997, `io_method=sync`,
  `max_stack_depth=60000kB`, `ssl=on`, `password_encryption=scram-sha-256`,
  `listen_addresses=localhost`, `data_checksums=on`; TLSv1.3+SCRAM auth
  succeeded, plaintext TCP (`no encryption`) and wrong password rejected;
  `healthcheck.sh --json` healthy exit 0; `ss` loopback-only TCP/unix socket;
  supervisor stop exit 0, PID/socket removed, no crash artifact.
- **Supervisor (`supervisor_live_drill.sh`):** **37 passed, 0 failed** on real
  0.4-beta artifact (raw cases under evidence `live-work/`): normal start/PID
  file/current.log/run log, SQL/healthcheck, `/proc` limits/env/non-root uid,
  SIGHUP reload alive, graceful SIGTERM and SIGINT exit 0/no crash
  artifact/committed row intact across restart; process-tree SIGKILL crash loop
  (base 1s max 2s max_restarts 3 window 300s stable_uptime 60s) wrote 4 crash
  JSON + 4 ordered JSONL records (`exit_code=137`, `signal_number=9`,
  `signal_name=SIGKILL`, uptime/log/core notes, command GUCs), delays
  1s/2s/2s, row counts 2/3/4/5 recovered, fourth crash `will_restart=false`
  `restart_reason=max_restarts_exceeded` supervisor exit 1, fresh supervisor
  recovered 5 rows; stale PID removed with warning, live duplicate and invalid
  PID refused exit 2 without touching PID file/log/child/DB; stop-timeout stub
  (ignores TERM/INT, forks child) SIGKILLed parent+descendant exit 0/no crash
  artifact; no orphan stop-timer `sleep`; secret sentinel absent from all logs/
  artifacts.
- **Fixes (scripts/docs only, no Rust):** `deploy/supervisor/pgrust-supervisor.sh`
  atomically acquires PID file and guards stale/live/invalid PID before
  touching logs/current.log/crash artifacts (duplicate previously clobbered a
  live instance), and stop-timeout SIGKILL now walks/kills child descendants
  (previously top-level only could orphan forked generations) with timer-sleep
  cleanup (previously orphaned `sleep 90`). New 20-case offline
  `scripts/ops/test_supervisor_live_drill.sh` (bash 3.2/shellcheck clean) wired
  into `verify-all.sh --lane script-dry-runs`.
- **Real systemd 255 PID 1 (`systemd-live-validation.sh/log`):** privileged
  `--network none` container booted `systemd` PID1 (`is-system-running=running`,
  0 failed units); `systemd-analyze verify` exit 0/no diagnostics;
  `systemd-analyze security --offline=yes` **4.1 OK** (MemoryDenyWriteExecute
  false intentional for Gravity JIT); `systemctl enable --now pgrust`
  active/running with journald; properties/kernel verified uid 997, stack
  67092480/67092480, NOFILE 131072, core soft 0/hard unlimited, NoNewPrivs=1,
  caps zero, Seccomp=2, UMask=0077, oom_score_adj=-500, TasksMax=65536,
  ProtectSystem=strict with writable probes only `/var/lib/pgrust`,
  `/var/log/pgrust`, `/run/pgrust` (denied `/opt/pgrust`, `/etc/pgrust`,
  `/var/lib`, `/home`), Restart=on-failure/RestartSec=5s/StartLimitBurst=10/
  KillMode=mixed/KillSignal=SIGINT; TLS/SCRAM SQL; `systemctl reload` SIGHUP
  MainPID unchanged; `kill -9` restart NRestarts=1 after 5s/row intact;
  9 additional kills -> StartLimit failed/NRestarts=10/`Start request repeated
  too quickly`; `reset-failed`+start recovered row; `systemctl stop`
  inactive/dead/ExecMainStatus=0/MainPID=0/socket removed/no processes (benign
  container journal note `Unit process ... remains running after unit stopped`
  during SIGKILL, process table clean; same as W63).
- **Evidence/docs:** `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/
  w180-supervisor/` (`README.md`, `env.txt`, `logs/*.log`, `live-work/`,
  `clean-host-logs/`, validation scripts); `docs/runbooks/operations.md` §13,
  `docs/production/{supervisor-live-results,systemd-live-results}.md`,
  `docs/production/{GOALS,README,verification-gaps}.md`.
- **Remaining gaps:** single local arm64 container, not real host/VM/hardware
  boot or non-privileged systemd/AppArmor/SELinux; x86_64/hosted CI;
  OOM-killer/cgroup memory pressure (property only); power loss/torn writes/
  fsync; core dump/systemd-coredump (W63 file-core); multi-node HA/quorum/
  fencing; native C extension isolation (no C extension ABI); long soak/
  scheduled drills; release tarball docs packaging (clean-host installed docs
  from repo); pgrust bundled psql lacks TLS client `sslmode` support (official
  PG18 psql used); supervisor PID guard is per shared PID file while
  postmaster.pid still guards data-dir bind conflicts.

## W183 bundled psql TLS/sslmode support (2026-12-23)

Previously the bundled pgrust `psql` opened only a raw TCP/Unix socket and
could not connect with client TLS/`sslmode` (the W180 clean-host drill used
official PG18 psql for TLS/SCRAM). W183 adds client TLS to
`crates/bin/psql/src/secure.rs`, libpq conninfo/URI/env/service parsing and
validation in `crates/bin/psql/src/conninfo.rs`, SCRAM-SHA-256-PLUS/channel
binding and `sslcertmode=require` in `crates/bin/psql/src/auth.rs`, and
threads the TLS transport/options through `main.rs`, `proto.rs`, `commands.rs`
and `\conninfo` in `describe.rs` while leaving psql protocol/COPY/pipeline/
reconnect behavior and the Unix-socket/plaintext paths intact.

- **Automated:** 4 TLS integration tests in `crates/bin/psql/tests/tls.rs`
  (sslmode matrix/negative paths and validation-before-dial, verify-full
  host/hostaddr and wrong CA, client cert/key permission and mismatch,
  full SCRAM-SHA-256-PLUS/channel binding and wrong password). The existing
  psql fake servers now answer the default `SSLRequest` with `N`. `cargo test
  --offline --locked -p psql` passes 123 unit + 109 integration tests
  (4 new TLS); psql clippy has only pre-existing warnings; security ratchet
  passes and psql unsafe tokens decrease. `pgclient` was unchanged; its suite
  has 113/114 passing with one unrelated environment DNS test failure
  (`cancel_dials_the_connected_peer_not_a_fresh_lookup` for
  `no-such-host.invalid`).
- **Live:** built current-worktree Linux arm64 fast-profile `psql` (SHA-256
  `2d157d841ce3693d1fb27bf99052d23fc7caef07447e4441c758cc166dfa7a3f`) in a
  disposable builder and ran a 45-check validation script inside disposable
  `postgres:18 --network none` containers as `postgres` against both the W168
  pgrust 0.4-beta arm64 TLS server (`f1f6ea6c2e`) and official PG18.7:
  **45/45 pass on each**, comparing bundled vs official psql for verify-full,
  verify-ca, require, allow fallback, prefer, disable rejection, URI query
  params, `PGSSLMODE`/`PGSSLROOTCERT`/`PGREQUIRESSL`/`PGSSLCRL`, direct
  negotiation, TLSv1.3 bounds, `sslrootcert=system` rejection, wrong CA,
  hostname mismatch, hostaddr-without-host, missing root cert, cert auth,
  `sslcertmode=require` with/without cert, cert key 0644/missing rejection,
  encrypted key with `sslpassword` via 0600 service file, SCRAM-PLUS
  `channel_binding=require/disable`, wrong password, invalid options before
  dial, CRL file/dir loading, plaintext server fallback/fail-closed tests,
  and a combined COPY IN/OUT + error + pipeline + `\dt`/`\d` + `\conninfo` +
  `\c` reconnect script over TLS.
- **Evidence:** `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w183-psql-tls/`
  (`README.md`, `env.txt`, `validate_in_container.sh`, `logs/` with builder,
  runtime-check, live-pgrust and live-pg18 transcripts, `build/out/psql`,
  `server-bin/` extracted W168 artifact); containers removed.
- **Remaining gaps (not claimed; W187 below closes `.pgpass`/`passfile`,
  interactive `-W`/password and encrypted-key prompting, CRL revocation live
  negative, `sslkeylogfile`, multi-host/`connect_timeout`/keepalive/
  `target_session_attrs`, and `\conninfo` TLS detail rows):** GSSAPI/SSPI/
  OAuth, `require_auth`, `requirepeer` and SCRAM pass-through keys
  unimplemented (explicit security requests fail closed with clear errors);
  `load_balance_hosts=random` rejected at W183 (implemented in W218 update
  below); Linux arm64 fast-profile psql only
  (no x86_64/release artifact build and no hosted CI execution for this
  branch; server artifact reused from W168); `.github/workflows` and scripts
  untouched.

- W185 update: added `scripts/ops/pitr_cadence.sh` for scheduled
  PITR/WAL-archive cadence verification + recorded PITR drill RTO/RPO with
  deterministic `pgrust-pitr-cadence-report-v1` JSON/Markdown and append-only
  fsynced `pgrust-pitr-cadence-history-v1` JSONL history (mode 0600, existing
  lines preserved), basebackup discovery + manifest verification (official
  `pg_verifybackup -n` or built-in JSON/self-checksum/CRC32C/SHA helper with
  `python3`), backup_label/WAL-Ranges parsing, age/RPO thresholds, WAL archive
  naming/continuity/timeline-history/`pg_waldump` decode/read-only freshness
  validation over one or more archive dirs, and optional full drill via the new
  `pitr_drill.sh --offline` artifact-only native PG18 mode (no source
  connection, `pg_verifybackup -n`, source-mutating options rejected);
  `--verify-only`/`--check`/`--dry-run`/`--max-rto-seconds`/work-dir cleanup/
  explicit assertions supported. Added hardened `deploy/backup/
  pgrust-pitr-verify.service` + `.timer` (daily 03:40, `Persistent=true`,
  `User=postgres`, `ProtectSystem=strict`/`ReadWritePaths`/`PrivateTmp`/
  `NoNewPrivileges`, env/pointer-only) and non-secret `PITR_CADENCE_*`
  env example vars; docs in `docs/runbooks/backup-restore-pitr.md` §5.5;
  100-case offline `scripts/ops/test_pitr_cadence.sh` wired into
  `script-dry-runs` (existing 79-case `test_pitr_drill.sh` still passes). Live
  Linux arm64 Docker (`postgres:18 --network none`, non-root `postgres`,
  official PG18.7): real archive_mode source + `pg_basebackup -X none`
  (24.2 MB/978 files, manifest SHA-256 `a65e1c5f...fbf3`, 6-segment 96 MB
  contiguous archive + `.backup` label, source stopped) -> verify-only PASS,
  full PITR drill to marker target PASS (`public.marker` rows=2, before rows
  present, after rows excluded; RTO 2 s/recovery 2 s; temp clean), early-target
  drill PASS (rows=1; RTO 2 s/recovery 2 s), 15/15 fail-closed negatives
  (stale, tampered/missing basebackup, missing manifest, WAL gap/zero/
  truncated/corrupt/partial/unrecognized, missing timeline history, missing
  archive dir, unreachable future target, wrong assertion, usage rc=2),
  history pre-existing line preserved + PASS/FAIL at mode 0600; originals
  unchanged; `systemd-analyze verify` PASS no warnings in disposable Debian
  bookworm systemd 252.39 (units not installed/enabled/timer-fired). Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w185-pitr-cadence/`. Still
  open: external/immutable/object-lock offsite for basebackups/WAL,
  WAL/basebackup/archive encryption/HSM/KMS/key rotation, archive retention
  automation/monitoring, production-scale/large-archive RTO/RPO SLA, pgrust
  self-PITR cadence (gated/experimental; `--mode pgrust` rejected), history
  shipping/alerting integration, hosted CI/systemd timer firing/x86_64.


### W193 update (2026-12-24): SyncRep timeout/cancel wired into multi-container HA drill gate

- **Repeatable live stage:** `scripts/replication/ha_multicontainer_drill.sh`
  now runs a `syncrep_timeout_semantics` stage on separate primary/standby
  containers: prepares 6 two-phase transactions (one normal + `5x` 8000
  savepoint), disconnects the standby container from the isolated bridge,
  runs the W186 C-contract matrix, reconnects, verifies catch-up/checksums/no
  silent ack, and records the strict `syncrep_timeout` report block. Full
  live drill on the W186 arm64 artifact (tar SHA-256
  `b12554f36e31eac7dc7e67a443adfb1ad89707520bd70f551c28e49e46e97662`) PASS
  exit 0 (32s, 10 steps) with all prior W181 steps plus timeout stage PASS
  (6s): normal sync commit `statement_timeout=500ms` ignored/blocked
  `observed_ms=1366` on `SyncRep` (row absent before release) then
  `pg_cancel_backend` WARNING+local commit 53ms; `COMMIT PREPARED` 500ms
  WARNING+local `COMMIT PREPARED` 571ms `prepared_left=0`; `5x` 8000-savepoint
  `COMMIT PREPARED` `statement_timeout=1ms` all rc=0 WARNING+local 51..58ms,
  `hang_detected=false`, `waiters_final=0`, `prepared_final=0`;
  `pg_cancel_backend` 63ms WARNING+local; `pg_terminate_backend` rc=2 55ms
  WARNING+connection lost+local commit+backend gone; client disconnect
  backend remains waiting on `SyncRep` then replicates; pre-resume primary 9
  rows/standby 0; post-resume sync+healthy row 930; rows 920..929 checksum
  `10:fe4fcb72b2919deb7363f0e79e544b4e`, full checksum
  `18:797825775d54c5b453bf260c8d792a04` primary=standby, no silent ack.
- **Fail-closed validator/tests:** `experimental_report.py ha-multicontainer`
  now requires the `syncrep_timeout` block/step and rejects hang,
  missing/nonzero warning/rc, nonzero waiters/prepared leftovers, silent ack,
  pre-resume leakage, checksum mismatch; schema is strict (old reports
  without `syncrep_timeout` rejected), synthetic fixtures updated.
  `test_ha_multicontainer_report.py` 17 tests (+2),
  `test_replication_drills.sh` 114 passed/0 failed (+7), `verify-all.sh`
  comments updated; no workflow/Rust change; no pgrust bug reappeared.
- **Evidence/gaps:** cleanup 0/0/0 leftovers, no host ports; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w193-syncrep-timeout-drill/`
  (`report.json`, `drill-stdout.log`, `drill-stderr.log`,
  `validator-summary.txt`). Remaining: single Docker host/arm64 lab only, no
  x86_64/release/hosted CI or production HA; `statement_timeout` cannot bound
  a normal sync commit (C semantics; use cancel/terminate/clear
  `synchronous_standby_names`).

### W186 update (2026-12-24): SyncRep wait timeout/interrupt lost-wakeup fix

- **Root cause/fix:** `WaitLatch`/`WaitLatchOrSocket` drained deferred timeout
  handlers only after returning from the wait; C's SIGALRM handler runs at
  delivery. A timeout posted before a caller's `ResetLatch` had its latch
  cleared, so `SyncRepWaitForLSN` could park with no handler run. Fixed by
  draining timeout interrupts (then thread signals) at wait entry before
  parking in `crates/backend/storage/ipc/latch/src/lib.rs`; added
  `SyncRepWaitForLSN` best-effort `SyncRepCancelWait` cleanup on
  `WaitLatch`/handler error in `crates/backend/replication/syncrep/src/lib.rs`
  so a queued PGPROC cannot leak. Regression test
  `latch::tests::wait_latch_drains_timeout_delivered_before_reset_latch`
  (`cargo test -p latch -p syncrep --lib --locked`: 27+10 pass).
- **Reproduction:** old W168 arm64 artifact, sync standby stopped, 8000
  savepoint prepared transaction with `SET statement_timeout='1ms'; COMMIT
  PREPARED`: 1/8 runs hung (`rc=124`, 2003ms, `waiters=1`, row absent,
  `prepared_left=1`, no warning); fresh fixed arm64 dist artifact (postgres
  SHA-256 `c574af7f...d99e7`, tar `b12554f3...e97662`) 8/8 warned + local
  committed in 5-10ms, `waiters=0`, `prepared_left=0`.
- **Native PG18.7 matrix (`postgres:18 --network none`):** normal sync
  commit ignores `statement_timeout` (disabled before commit; blocks >1.2s
  then commits after release; pgrust matches); `pg_cancel_backend` =>
  WARNING user request + local `INSERT 0 1`; `pg_terminate_backend` =>
  WARNING admin shutdown + connection lost, local row, backend gone; client
  disconnect stays waiting then commits on release; `COMMIT PREPARED`
  timeout=500ms => WARNING user request + local `COMMIT PREPARED` (~508-512ms);
  timeout=0 blocks until cancel. Fixed matrix rows 1..7 primary=standby
  checksum `7:c7c1a24dd67927e4f4d201563fad0fb4`, no waiters/prepared left,
  no silent sync ack; normal acked RPO=0 wait unchanged.
- **Validation/docs/evidence:** `cargo check -p main_main --locked --offline`
  and security-ratchet/doc-paths/script gates pass; updated
  `docs/runbooks/replication-failover.md`,
  `docs/production/replication-live-results.md`, `GOALS.md`, `README.md`, and
  this file. Evidence + commands/logs/fresh artifact under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w186-syncrep-timeout/`.
  Remaining: single-host arm64 only, no x86_64/release/hosted CI; no
  production HA/fencing/quorum; `statement_timeout` still not a normal sync
  commit bound (C semantics).

## W184 cgroup-v2 OOM memory-pressure + core capture live drill (2026-12-23)

Local Linux arm64 Docker drill (`ubuntu:24.04` + apt systemd 255.4,
systemd-coredump, dbus, procps/psmisc, iproute2, util-linux, openssl, python3,
postgresql-client-16; `--privileged --cgroupns=private --network none`) on the
W168 pgrust 0.4-beta arm64 artifact (`f1f6ea6c2e`, tarball SHA-256
`97b6218d...825ae`). New reusable `scripts/ops/oom_coredump_drill.sh`
(**48 passed, 0 failed**, exit 0) + 55-case offline
`scripts/ops/test_oom_coredump_drill.sh` (bash 3.2 + ShellCheck clean, wired
into `verify-all.sh --lane script-dry-runs`). Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w184-oom-coredump/`.

- **Cgroup/OOM feasibility:** private cgroupns exposed delegated cgroup v2
  controllers `cpuset cpu io memory pids` and writable
  `/system.slice/pgrust.service` `memory.max/high/swap.max/oom.group/
  memory.events` (no VM-global cgroup writes). Bounded drop-in
  `MemoryMax=384M`, `MemorySwapMax=0`, `memory.high=max` (baseline fresh
  cluster peak ~250 MB; `MemoryHigh=300M<384M` was probed and rejected:
  1,490+ throttle events, 7–10 s SQL connect, ~114 s to OOM, pgrust warning
  `Set MemoryHigh equal to MemoryMax`).
- **Default pressure guard:** a 512 MB SQL allocation under `MemoryMax=384M`
  with default `pgrust.memory_cancel_threshold=90` was cancelled with SQL
  `out of memory ... memory_cancel_threshold canceled` in 0.67 s; no
  `oom_kill` increment, same MainPID, service healthy, committed rows intact.
- **Forced child-generation OOM:** with drill GUC override
  `pgrust.memory_cancel_threshold=0`, a 512 MB query hit the cgroup max:
  kernel OOM killed the server-generation child (unit `memory.events oom
  0->1`, `oom_kill 0->1`, peak 402,644,992 vs 402,653,184 max); parent
  postmaster reinitialized a new generation in **0.920 s** (systemd OOM
  notice, pgrust signal 9/reinitializing, WAL automatic recovery, ready);
  committed rows 1,2 survived, open uncommitted row 999 absent.
- **Real unit fix:** with systemd default `OOMPolicy=stop`, child OOM caused
  `deactivating/stop-sigterm`, full 90 s `TimeoutStopSec` timeout
  (`State 'stop-sigterm' timed out. Killing.`), then SIGKILL + `RestartSec=5s`
  (~95 s outage) despite fast internal recovery. `deploy/systemd/pgrust.service`
  now sets `OOMPolicy=continue`; MainPID death still fails/restarts via
  `Restart=on-failure`.
- **Forced whole-unit OOM group:** setting drill cgroup `memory.oom.group=1`
  and repeating the 512 MB query killed all unit processes (root
  `memory.events oom_kill 6->9`, `oom_group_kill 1->2`; timeline captured unit
  old-cgroup OOM counters); systemd logged OOM notice, `Main process exited,
  code=killed, status=9/KILL`, `Failed with result 'signal'`, restarted
  MainPID 6680->8413 ready in **5.798 s** (`NRestarts 0->1`), new cgroup still
  `memory.max=402653184`, `memory.oom.group=0`; committed rows 1,2,3 intact,
  uncommitted row 998 absent, WAL recovery clean.
- **Core capture / blocker:** the privileged container installed
  `systemd-coredump`; its `/usr/lib/sysctl.d/50-coredump.conf` set VM-global
  OrbStack sysctls to pipe `systemd-coredump` and `fs.suid_dumpable=2` (W63
  default `core`/`core_uses_pid=1`/`suid_dumpable=0`). Kernel refused the pipe
  handler in container namespaces: `coredump: core_pattern handlers not
  supported in namespaces`, `format_corename failed, aborting core`; despite
  active `systemd-coredump.socket`/`coredumpctl`, list was empty and
  `/var/lib/systemd/coredump` empty. Exact blocker recorded (not faked);
  sysctls restored to `core`/1/0 and proved restored via fresh container after
  removal. File-core path with restored `core_pattern=core` and drill
  `LimitCORE=infinity`: SIGSEGV MainPID (3 attempts) -> systemd
  `code=dumped, status=11/SEGV`/`Failed with result 'core-dump'`;
  `/var/lib/pgrust/core.8413` ELF `7f454c46`, mode `0600`
  `postgres:postgres`, logical 99,483,385,856 bytes (~92.7 GiB) but 12,120 KiB
  allocated (sparse), head-4KiB SHA-256 `c7702029...bc2252`, unreadable by
  `nobody`, deleted after metadata; secret-env sentinel absent from
  journal/evidence; committed row survived; offline `pg_checksums --check` rc
  0 (`Files scanned: 958`, `Blocks scanned: 2806`, `Bad checksums: 0`);
  restarted SQL OK; `healthcheck.sh --json` exit 0 healthy; cleanup restored
  baseline unit (`memory.max=max`, core soft 0/unlimited, no drop-in/env/core
  files, rows intact).
- **Supervisor boundary:** `pgrust-supervisor.sh` has no cgroup/memory cap;
  run it under the systemd unit drop-in or a container `--memory`/cgroup
  limit. No supervisor change was needed in W184.
- **Remaining gaps:** local arm64 container only; real host/VM/hardware boot
  and non-privileged systemd/AppArmor/SELinux untested; kernel pipe/
  `systemd-coredump` capture blocked in container namespaces (file core
  verified); x86_64/hosted CI; multi-node HA/quorum/fencing; native C
  extension isolation; power-loss/torn-write/fsync matrix; long soak/scheduled
  drills; no Rust changes.

## W192 userspace-NBD volatile-cache power-cut drill (2026-12-24)

- **Modelled power loss, real block faults:** `scripts/ops/powerloss_nbd_drill.sh`
  + `nbd_powerloss_server.py` (FLUSH/FUA-honouring userspace NBD server,
  ack-then-persist volatile cache) on a real kernel NBD device with real
  ext4 + pgrust (W168 arm64, `f1f6ea6c2e`) in a privileged OrbStack
  container. Three `--only` single-scenario runs PASS: drop (524288 B
  dropped), tear (3072 B torn), acked-commits-reorder (214 acked commits
  survived); committed survive / uncommitted absent / WALGEN==CURRENT /
  retry publish / offline `pg_checksums` 0 bad / `e2fsck -fn` clean.
  Offline `test_powerloss_nbd_drill.sh` (14 + 21 checks) wired into
  `script-dry-runs`. NOT physical/VM power loss (`true_power_loss=false`).
- **Remaining gaps:** no `/dev/kvm`/qemu on this host and no `dm-flakey`
  (targets striped/linear/error only), so VM-reset/hardware torn-sector
  lanes remain open; crashed ext4-mounted NBD pid never clears on the
  7.2.12-orbstack kernel (reattach fake-handshakes, 0 IO) so scenarios
  must run in fresh containers; `pg_checksums` segment-size discovery
  rejects all-zero future WAL segments (`invalid WAL page magic 0x0000`)
  — drill records+removes only future zero segments before the check,
  proper `pg_checksums` fix tracked. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w192-powerloss/`;
  detail `docs/production/fault-injection-lab.md` §9.

## W187 bundled psql client completeness (2026-12-24)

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
  fail-closed behavior at W187 (random implemented in W218 update below). `secure.rs` enables CRL flags only when CRL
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
  `load_balance_hosts=random` rejected at W187 (implemented in W218 update
  below); live two-server fixture is primary +
  read-only-session server (real streaming standby positive not live-started;
  standby positive in fake-server tests, standby rejection live);
  `connect_timeout` uses socket read/write timeouts rather than libpq async
  poll timer and does not bound DNS resolution; `sslpassword` prompt has a
  single attempt; Windows/macOS pty and Windows `pgpass.conf`/keepalive
  paths compiled but not live-tested; `-W` prompts after conninfo resolution;
  Linux arm64 fast-profile psql only (no x86_64/release artifact or hosted
  CI); `sslcompression=1` runtime behavior beyond NO_COMPRESSION unverified.

- W190 update: gated pgrust self-PITR cadence added to
  `scripts/ops/pitr_cadence.sh` (`--mode pgrust --experimental-pgrust-pitr
  --pgrust-bin DIR`, exit 3 without the gate; native mode unchanged) with
  artifact/share/library-extension validation, plain-only basebackup,
  WALGEN stamp <-> `manifest-*.pgrcm` binding (missing/corrupt/`WALGEN.tmp`/
  magic/mismatch fail closed), `.pgrc` archive-part structure/prefix
  validation, and full drills via the newly flavor-matching
  `pitr_drill.sh --offline` experimental pgrust self-restore. Reports/
  history record `experimental=true`, `production_supported=false`, gate and
  WALGEN/`.pgrc` hashes. Offline cadence tests 130 pass, drill tests 89
  pass (bash/shellcheck clean). Live Linux arm64 Docker (`postgres:18
  --network none`, W168 full artifact, pgrust ordinary+columnar source,
  official `pg_basebackup -X none`, WALGEN `2 756 / 3 756`, 5 segments):
  gated check/verify PASS (RPO 1 s), full drill PASS (RTO 2 s/recovery
  2 s) + early drill PASS (RTO 3 s), history preserved at 0600, negatives
  PASS (missing gate rc=3, corrupt WAL `pg_waldump` rejection, missing
  segment, WALGEN mismatch, wrong assertion); inline `.pgrc` parts = 0.
  Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w190-self-pitr-cadence/`.
  Still open: by-reference `.pgrc` live cadence fixture (offline synthetic
  only), production-scale/large-archive RTO/RPO SLA, external/immutable
  offsite + encryption/HSM/KMS, archive retention automation, x86_64/
  hosted CI and scheduled pgrust-mode timer firing; pgrust self-PITR
  cadence remains gated/experimental and is not production evidence.

- W196 update: by-reference `.pgrc` live self-PITR cadence closure.
  `pitr_cadence.sh` `validate_pgrc_part` structurally validates `PRCB`
  bankstats and `PRCS` sidecars in addition to `PGRC2FMT`/`PRC2` parts
  (real by-reference flushes archive sidecars/bankstats that W190 rejected
  as corrupt); new `--expect-pgrc-archive-parts N` (`--mode pgrust` only,
  env `PITR_CADENCE_EXPECT_PGRC_ARCHIVE_PARTS`, exact-count fail-closed,
  recorded in JSON/Markdown/history/dry-run). Offline `test_pitr_cadence.sh`
  141 pass (was 130), drill tests 89 unchanged. Live Linux arm64 Docker
  (`postgres:18 --network none`, W168 full artifact, by-reference source
  `pgrc_parts_in_wal=reference`/`pgrc_archive_parts=on`/
  `pgrc_ref_min_bytes=1`, 3000 pre-backup events, official
  `pg_basebackup -X none`, WALGEN `2 756 / 3 756`): 26 archived `.pgrc`
  parts (26 `FILE_REF`, 22 `TABLE_DIR_GEN`), 7 WAL segments; 9 checks and
  8 negatives PASS (verify-only RPO 1 s, full drill RTO/recovery 2 s,
  restored `pg_checksums --pgrc-archive --wal-dir` PASS, history 0600;
  negatives: missing gate rc=3, corrupt/removed part, typed `FILE_REF`
  drill failure, WALGEN mismatch, checksums corrupt/missing archive).
  Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w196-pitr-byref/`.
  Still open: production-scale/large-archive RTO/RPO SLA, external
  immutable offsite + encryption/HSM/KMS, archive retention automation,
  x86_64/hosted CI and scheduled pgrust-mode timer firing; pgrust self-PITR
  remains gated experimental (`production_supported=false`), not production
  PITR evidence.

## W199 update (2026-12-28): NBD power-cut rerun with W194-fixed pg_checksums

`scripts/ops/powerloss_nbd_drill.sh` no longer deletes all-zero future WAL
segments: with the W194-fixed `pg_checksums` (rebuilt from current main,
SHA-256 `bd1ca3fd...ba6a5b2`) it asserts retained zero-segment skip
diagnostics/count (`Columnar WAL zero segments skipped: 1`) and a
corrupt-WAL copy negative (`invalid WAL page magic`). Offline
`test_powerloss_nbd_drill.sh` 18 pass. Live on the W168 arm64 artifact in
disposable `w199-nbd-lab:local` containers (`--only`): drop 524288 B,
tear pending 2086912 B / 3072 B torn, reorder 532480 B with 141 acked
commits survived; all committed survive/uncommitted absent/WALGEN==CURRENT/
retry publish/e2fsck clean/`pg_checksums --check --wal-dir` rc=0. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w199-nbd-fixed/`. Still
modelled volatile cache (`true_power_loss=false`,
`production_supported=false`); VM-reset/KVM/dm-flakey, x86_64, crashed-NBD
pid kernel limitation remain open.

- W198 update: bundled psql `require_auth` and `requirepeer` implemented
  libpq-compatibly. `auth.rs` `AuthPolicy` parses/validates `require_auth`
  (password, md5, gss, sspi, scram-sha-256, oauth, none; negated `!method`
  forms; duplicate/mixed/invalid rejection in connectOptions2 order before
  dial, explicit empty arms an empty allowed set) and enforces
  `check_expected_areq`/SASL mechanism/channel-binding checks against the
  actual server auth request, failing before sending credentials. `main.rs`
  implements `requirepeer` on Unix sockets only via
  `pgclient::check_requirepeer_fd` (reusing pgclient's existing
  SO_PEERCRED/getpeereid + getpwuid_r implementation; zero new `unsafe`,
  security-ratchet unchanged); TCP ignores it as libpq does. Options accepted via conninfo/URI/env
  (`PGREQUIREAUTH`/`PGREQUIREPEER`). Tests: 8 new auth.rs unit tests + 1
  new integration test (`require_auth_policy_accepts_and_refuses_before_password`:
  matching policies connect, mismatches fail with libpq message and send no
  password, invalid/duplicate/mixed values fail before dial, TCP
  requirepeer ignored); `cargo test -p psql` **135 unit + 117 integration**
  pass; fmt clean; no new clippy errors in added code (pre-existing psql
  lints unchanged). Live Linux arm64 fast-profile bundled psql (SHA-256
  `a6715bd4...74e1`, built in `w168-arm64-builder:rust1.96`) in disposable
  `postgres:18 --network none`: **37/37 cases identical** (rc, stdout,
  stderr) to official PG18 psql on **both** official PG18.7 and W168 pgrust
  0.4-beta servers (`validate_require_auth.sh` logs live-pg18/live-pgrust):
  SCRAM/md5/trust allow+deny, negated/list/none mixes, empty value, invalid
  tokens, duplicates, URI/env params, Unix-socket `requirepeer` match/
  mismatch/missing/empty, TCP ignored. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w198-psql-auth/`. Remaining:
  GSSAPI/SSPI/OAuth and pass-through SCRAM keys still fail-closed
  unimplemented; x86_64/release artifact and hosted CI not run.

## W200 update (2026-12-28): real hot-standby stopped PGDATA pg_checksums

`pg_checksums` read-only `--check` (including `--wal-dir` checks) accepts
`DB_IN_ARCHIVE_RECOVERY` (state 5: immediate/crash-stopped standby) with a
`cluster is in archive recovery state` warning; mutating modes still refuse
`cluster must be shut down` byte-identically. `XactStatusOracle` trusts
explicit CLOG COMMITTED/ABORTED and keeps IN_PROGRESS fail-closed. New
`scripts/ops/standby_pgchecksums_drill.sh` builds a real primary -> physical
hot standby (official PG18 pg_basebackup/pg_verifybackup, W168 pgrust arm64
artifact) with columnar+heap committed/rolled-back/open-txn workload and
checks stopped copies: **11 checks + 7 negatives PASS** on the rebuilt
binary (`e5797c57...853f3c`): fast-stop state 2 and immediate-stop/kill
state 5 copies pass read-only `--check --wal-dir` and plain `--check` with
identical before/after hashes, 0 bad checksums/columnar/WAL generations,
state-5 warning, `--enable` refused; negatives corrupt heap/columnar/WAL
magic/truncated WAL/empty/missing `--wal-dir` fail closed. Offline
`test_standby_pgchecksums_drill.sh` 9 pass (wired into script-dry-runs);
`pg_checksums_cli` 26 unit + 74 CLI pass. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w200-standby-pgchecksums/`.
Single-host experimental small-scale evidence (`production_supported=false`);
multi-node/fencing/scale, x86_64/hosted CI and online checks remain open.

## W201 update (2026-12-28): pg_waldump live cross-verification

New `scripts/ops/pgwaldump_crossverify_drill.sh` + comparator
`scripts/ops/pgwaldump_crossverify.py` + offline
`scripts/ops/test_pgwaldump_crossverify.sh` (**22 PASS**, wired into
`verify-all.sh --lane script-dry-runs`). Live on disposable `postgres:18
--network none` with W168 pgrust arm64 artifact and current-tree candidate
`pg_waldump` (sha256 `72d9b064...b1fd53`):
- native official PG18.7 workload (heap/index hash/brin/gin/gist/spgist,
  vacuum/full, DDL, savepoints, 2PC, logical messages, tablespace, reindex):
  **15/15 probes byte-identical** (stdout/stderr/rc) across official PG18.7,
  candidate and bundled W168 `pg_waldump`; **28,333 records**; 0 diffs.
- pgrust pgrcolumnar workload (`pgrc_flush`/`pgrc_compact`/WALGEN/archive
  parts): **15/15 probes PASS**, **26,926 records**; candidate vs bundled
  byte-exact; official structural match with only declared pgrust extension
  diffs normalized: **21** total (pgrc rmid 150 18 = DIR_CREATE 1,
  ROWID_RESERVE 2, ROWID_EXTENTS 2, PUBLISH 3, FILE_REF 4, ROW_UPDATE 6;
  Storage TABLE_DIR_GEN 3), stats labels normalized, official unknowns 21
  matched / 0 unexpected.
- clean zero-tail on fresh native and pgrust initdb clusters: unbounded
  official rc=1 (`invalid record length ... got 0` at `0/1773AA8` native,
  `0/1766A98` pgrust) while candidate/bundled rc=0 with empty stderr and
  byte-identical stdout (4,412,387 / 4,479,152 bytes); bounded `--limit=1`
  all three tools identical (345 bytes, 1 record, rc=0).
- pgrust-only `-D/--pgdata/--path/--stats-only` options compared against
  `-p/--stats` (equiv PASS).
Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w201-pgwaldump-crossverify/final/`
(`report.json`, `run.env`, `native/`, `pgrust/`). Limits: not WAL replay or
data-recovery verification; official does not semantically decode pgrc/
Storage extension payloads (headers/LSN/length/tx/prev/stats compared);
not every RMGR/option; other PG minor versions, large scale, x86_64,
hosted CI remain open.


## W202 update (2026-12-28): semi-automatic replication plan apply

New standalone `scripts/ops/apply_replication_plan.sh` + offline
`scripts/ops/test_apply_replication_plan.sh` (**102 passed, 0 failed**; main
agent wires into `verify-all.sh --lane script-dry-runs`). Applies W191
redacted mode-0600 plan (`format=pgrust-migration-replication-plan-v1`)
slots then subscriptions: strict plan/conninfo-file (0600/0400, non-symlink)
parsing rejects unknown/malformed/duplicate/unexpected fields, unsafe
identifiers, non-redacted plan conninfo, temporary slots, and
missing/extra conninfo entries; subscription source conninfo is supplied
only by operator mode-0600 `--conninfo-file`, sent to psql via stdin and
redacted/no-secret in output/reports/logs; passwords refused in argv.
Preflight checks target connectivity/databases/owner roles/existing
slot+subscription compatibility before any mutation; compatible existing
objects skip idempotently, mismatches/missing target objects fail closed;
missing slots created first then subscriptions (`CREATE SUBSCRIPTION ...
WITH (slot_name, create_slot, enabled, binary, streaming)` +
`ALTER SUBSCRIPTION ... OWNER TO`; `create_slot=false` when plan slot name
matches subscription slotname else true); `--check`/`--dry-run` write
nothing (dry-run prints masked `CONNECTION 'REDACTED'` SQL), `--report-json`
writes atomic mode-0600 counts/status no secrets. Live in disposable
`postgres:18 --network none` (native PG18.7 publisher+target arm64, both
`wal_level=logical`, trust): dry-run/check exit 0; apply #1 created physical
+ logical (`test_decoding`) slots and enabled `w202_sub` (owner `app_owner`,
slot `w202_sub_slot`, publication `w202_pub`, stream parallel), active
`pg_stat_subscription` pid, publisher `pgoutput` slot, initial 3 rows
synced + streamed row 4 replicated; apply #2 applied 0/skipped 3 with
reports mode 0600 PASS; negatives insecure conninfo, wrong format, existing
slot plugin mismatch (FAIL report), missing owner all exit 1 with no
mutation; secret scan clean. Real W191 plan fixture `--check` PASS.
Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w202-replication-plan/`.
Still open: semi-automatic apply requires operator secrets file,
publisher-side old subscription/slot cleanup and subscriber resync (LSN
reset); target must already have `wal_level=logical`, roles, databases and
tables; apply does not wait for initial sync/subscription worker health (an
ad-hoc non-superuser owner probe left the worker inactive while creation
succeeded; grant privileges/verify `pg_stat_subscription`); live validation
is native PG18.7 arm64 Docker small fixture only (no W168 pgrust-target live
apply, x86_64/release/hosted CI), not production cutover/TLS certification.

## W205 update (2026-12-28): extension boundary + cutover drill

Product boundary documented in `docs/production/extension-support-boundary.md`
(no C ABI/dlopen; bundled in-tree `share/extension/*.control` only;
PostGIS/TimescaleDB/Citus/pg_partman/PL/Python/third-party `.so` unsupported;
no runtime loading promise). `logical_upgrade.sh` and `native_pg_migrate.sh`
now fail-closed on missing target extension controls by default and via
`--extension-preflight` (source `pg_extension` vs target controls before
dump/target incl. `--dry-run`; `--allow-missing-extension NAME` explicit
unsafe override; malformed metadata refused; version mismatch warn +
`--update-extensions`; `extensions_preflight_ok/missing` counters).
`scripts/ops/test_native_pg_migrate.sh` **97 passed** (was 86).

New experimental `scripts/ops/cutover_drill.sh` + offline
`scripts/ops/test_cutover_drill.sh` (**20 passed**) orchestrate existing
migration scripts for a small-scale cutover drill: preflight, no-active-
writer verification, source snapshot (row counts/checksums/sequences/
extensions), migration, independent target verification, source-unchanged
proof, simulated switch writes on target, rollback probes, JSON/Markdown
evidence with RTO/RPO/downtime (`production_supported=false`; dry-run creates
nothing; `--simulate-verification-failure` exercises rollback). Live in
disposable `postgres:18 --network none` with W168/W199 pgrust arm64 artifact
(48 controls): native PG18.7 -> pgrust 0.4 clean cutover PASS (4
tables/checksums, 1 sequence, 3 extensions, source unchanged, switch write
visible on target, rollback probe OK; RTO/downtime 5s, migration 4s, total
6s, RPO rows=0 frozen drill); extension preflight supported PASS both
scripts; synthetic `postgis` control refused (`extunsupported:postgis=3.4`,
no target/dump) by `logical_upgrade.sh` and `cutover_drill.sh --dry-run`;
active-writer open-transaction negative exit 1 no target/dump; simulated
verification-failure rollback exit 1 source byte-identical/serviceable,
switch SQL not executed. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w205-cutover-extension/`.
Remaining: synthetic (not real PostGIS/TimescaleDB/Citus) unsupported
extension fixture; single DB native->pgrust only (no live
pgrust->native cutover_drill run); whole-second timings; RPO=0 only for
frozen drill; check-time quiescence not fencing; production
config/TLS/DNS/service switch, large-scale/x86_64/hosted CI open;
production_supported=false (small-scale procedural evidence, not production
certification).

### W206 update (2026-12-28): external fencing provider hook + failure-detector/RTO/RPO SLA reporting (experimental single-host)

- **Code seam:** `scripts/replication/ha_multicontainer_drill.sh` gains
  optional `--fencing-command CMD` + `--fencing-timeout S` (1..120, default
  10) replacing built-in `docker stop` in positive fencing and negative-C
  injected failure. Safe validated env contract (`PGRUST_FENCE_NODE`,
  `PGRUST_FENCE_EPOCH`, `PGRUST_FENCE_TARGET`, `PGRUST_FENCE_TARGET_IP`,
  `PGRUST_FENCE_ROLE`, `PGRUST_FENCE_REASON`); exit 0 within timeout =
  confirmed fence (still followed by bounded write probe); nonzero/timeout/
  missing/spawn failure => fail-closed `FENCE_UNCONFIRMED` no promotion. Raw
  command never logged/in report; stdout/stderr captured bounded (<=1024 B +
  truncation) and redacted. Default container_stop unchanged. Adds bounded
  `--probe-interval-ms` (50..10000, default 200), `--failure-threshold`
  (1..10, default 1, timeout-bounded), `--promote-timeout-ms` (100..600000,
  default derived from `--timeout`). Report records `fencing_provider`,
  `fencing_command_configured`, fence timeout/result/timed_out/
  evidence_captured/durations_ms/output_excerpt + negative equivalents,
  failure detected -> fence start/confirm -> promote -> first successful client
  write/read timestamps, `rto_rpo.rto_ms` (detected -> client success row 904),
  legacy `failover_rto_ms`, and `rpo` (acked 2/lost 0/local-only 902 excluded/
  unacked 903 not committed/`rpo_rows_lost=0`). Optional `--sla-rto-ms`/
  `--sla-rpo-rows` produce PASS/FAIL/NOT_CONFIGURED report-only checks;
  `--enforce-sla` requires a threshold and aborts fail-closed (exit 1, FAIL).
- **Validator/tests:** `experimental_report.py ha-multicontainer` validates new
  optional fields fail-closed (external-provider consistency/evidence/
  redaction-bounded excerpt, failure-detector config, RTO/RPO timestamp/
  definition/rpo consistency, SLA check/enforce/report_only consistency,
  rejects enforced-FAIL PASS) while keeping legacy W193/W181 reports without
  W206 fields valid. `test_ha_multicontainer_report.py` 24 tests (+7),
  `test_replication_drills.sh` 122 passed/0 failed (+8); bash -n/shellcheck
  clean; no workflow/verify-all/Rust edits.
- **Live validation:** W186-fixed arm64 artifact tar
  `b12554f36e31eac7dc7e67a443adfb1ad89707520bd70f551c28e49e46e97662` on
  macOS arm64 OrbStack Docker 29.8.2 + official postgres:18: (1) external
  fencing stub exit-1 negative PASS — positive fence confirmed before promote,
  timeline 1->2, `rto_ms=5711`, `failover_rto_ms=7708`, `rpo_rows_lost=0`,
  SLA 30000ms/0 rows PASS with `--enforce-sla`, fake `SUPERSECRET`/`abc123`
  absent with `password=[REDACTED]`/`token=[REDACTED]`, negative C
  FENCE_UNCONFIRMED no promote/timeline bump; (2) external timeout negative
  (`--fencing-timeout 2`, rc=124 timed_out=true) FENCE_UNCONFIRMED PASS,
  `rto_ms=5774`; (3) default container_stop regression PASS with report-only
  SLA FAIL accepted (`rto_ms=5564`, overall=FAIL report_only=true);
  (4) `--enforce-sla` rto limit 1ms fail-closed exit 1 status FAIL, validator
  exit 1; cleanup 0/0/0 each run. Note `/w199-nbd-fixed/art` is W168 artifact
  (postgres `f360a123...`) without W186 SyncRep fix; it timed out in existing
  syncrep_timeout iteration 5 (log preserved in evidence); validation used
  W186-fixed artifact.
- **Remaining open:** still single Docker host/local bridge experimental
  (`production_supported=false`, `multi_host=false`, `stonith_proof=false`,
  `production_fencing=false`, `consensus_simulation=true`); no built-in
  IPMI/cloud/power STONITH provider or consensus implementation; external
  hook is operator-supplied integration seam only; no multi-host network/
  high-load validation, production failure detector/autonomous HA manager,
  or production multi-host RTO/RPO SLA. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w206-ha-fencing-sla/`.

### W220 update (2026-12-28): external fencing hook + failure-detector/RTO/RPO/SLA parity for experimental auto-failover/quorum drills

- **Code seam:** `scripts/replication/ha_auto_failover_drill.sh` and
  `ha_quorum_drill.sh` gain optional `--fencing-command CMD` +
  `--fencing-timeout S` (1..120, default 10) replacing built-in local
  process-stop / manual SIGSTOP in positive fence and negative
  injection/refusal phases. Contract matches W206: `bash -c CMD` with
  validated safe env `PGRUST_FENCE_NODE`, `PGRUST_FENCE_EPOCH`,
  `PGRUST_FENCE_TARGET`, `PGRUST_FENCE_TARGET_IP`, `PGRUST_FENCE_ROLE`,
  `PGRUST_FENCE_REASON`; exit 0 within timeout = confirmed fence (still
  followed by bounded write-probe rejection), nonzero/timeout/missing =>
  fail-closed `FENCE_UNCONFIRMED` with no promotion; raw command never
  logged/in report; stdout/stderr captured in own process group, bounded
  (<=1024 B) and redacted. Default preserves local process-stop
  (`fencing_provider=local_process_stop`) / manual SIGSTOP
  (`fencing_provider=manual_sigstop`, `automatic_failover=false`,
  `automatic_fencing=false`); quorum adds explicit negative
  fence-unconfirmed refusal (`negative_fence_failure` +
  `negative_fence_unconfirmed_refusal` step). Reports add provider/scope/
  command_configured, fence `timeout_seconds/result/timed_out/evidence_captured/
  durations_ms/output_excerpt/exit_code` + negative equivalents,
  `failure_detection` timing, `rto_rpo.rto_ms` (failure detected -> first
  successful client write/read on promoted primary row 904), phase
  timestamps, `rpo` (acked 2/lost 0/local-only 902 excluded/unacked 0), and
  `sla` from `--sla-rto-ms N` (1..600000) / `--sla-rpo-rows N` (0..1000000)
  PASS/FAIL/NOT_CONFIGURED checks: report-only default, `--enforce-sla`
  requires a threshold and aborts fail-closed (exit 1, status FAIL).
- **Validator/tests:** `experimental_report.py ha-auto-failover` and
  `ha-quorum` validate W220 optional fields fail-closed (external provider,
  redacted bounded evidence, negative fence refusal, timing/ordering/rpo,
  SLA checks/enforce/reject enforced-FAIL PASS) while keeping legacy reports
  valid. Python report tests quorum 20 (+7), auto 23 (+6), multicontainer 24
  unchanged; `test_replication_drills.sh` 136 passed/0 failed (+14);
  bash -n/shellcheck clean; no workflow/verify-all/Rust edit.
- **Live validation:** macOS arm64 OrbStack Docker 29.8.2 + official
  `postgres:18 --network none` + W186-fixed arm64 artifact
  `b12554f36e31eac7dc7e67a443adfb1ad89707520bd70f551c28e49e46e97662`: 8/8
  drill runs (external hook exit-1 negative + enforce SLA PASS; external hook
  timeout negative `--fencing-timeout 2` rc=124 `unconfirmed_timeout` PASS;
  default local process-stop / manual SIGSTOP regression with report-only SLA
  FAIL accepted (`rto_ms=1851` auto / `4423` quorum); `--enforce-sla` rto 1ms
  fail-closed exit 1 status FAIL + validator exit 1 for both); fake secrets
  `SUPERSECRET`/`abc123` absent from reports/logs with `[REDACTED]` excerpts;
  all reports validated (PASS cases) and cleanup left no containers/work
  dirs. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w220-ha-fencing-parity/`.
- **Remaining open:** still single-host experimental witness/process-stop
  simulation (`production_supported=false`, `stonith_proof=false`,
  `production_fencing=false`, `consensus_simulation=true`; quorum
  `automatic_failover=false`, `automatic_fencing=false`), not multi-host/
  STONITH/out-of-band/storage fencing or production failure detector/
  consensus/HA manager; external hook is operator-supplied integration seam
  only (no built-in IPMI/cloud/power provider); RTO/RPO/SLA are disposable lab
  observations/operator lab checks, not production SLA; x86_64/release/
  hosted CI remain open.

## W204 update (2026-12-28): CI matrix, sanitizer wrapper, live-drill matrix

- Added `scripts/ci/workspace-tests-full.sh` (deterministic offline `cargo
  metadata` enumeration, sorted round-robin `--shard N/M`, `fuzzgen` excluded
  per AGENTS broad compile gate, `--kind check|test`, `--plan`/`--dry-run`,
  `--check`, portable per-invocation `--timeout` exit 124) and a
  `workspace-tests-full` lane in `scripts/ci/verify-all.sh` plus an 8-shard
  nightly job pinned to Rust 1.96.0. Offline tests:
  `scripts/ci/test_workspace_tests_full.sh` (wired into `script-dry-runs`).
- Added `scripts/ci/sanitizers.sh` with `--plan`, `--check`, digest-pinned
  Docker image validation, lanes for existing ASan/TSan/pagepool TSan and
  Miri (pinned `nightly-2026-12-21`), and explicit fail-closed `ubsan` GAP
  (exit 78; rustc 1.96.0 rejects `-Zsanitizer=undefined`; no fake PASS).
  Offline tests: `scripts/ci/test_sanitizers.sh` (wired into
  `script-dry-runs`). Wired into `quality-gates.yml` (miri + sanitizers jobs)
  and `nightly.yml` (sanitizers job); hosted runs pending.
- Added `scripts/ci/live-crash-fuzz-modes.sh` offline scaffold: assert
  `verify-all.sh --lane crash-simulator` and `--lane fuzzgen` offline lanes,
  and fail closed (exit 78) for `--live crash-simulator` / `--live fuzzgen`
  because live-server crash-simulator/fuzzgen live modes need a DUT or two
  live servers and the absent `scripts/sitediff-cell.sh`. `nightly.yml` keeps the
  offline `crash-simulator`/`fuzzgen` jobs and adds an explicit
  `crash-fuzz-live-gap` job asserting exit 78. Offline tests:
  `scripts/ci/test_live_crash_fuzz_wiring.sh` (wired into `script-dry-runs`).
- Added `scripts/ci/live-drill-matrix.sh` for platforms `linux/amd64` and
  `linux/arm64` and modes `build, smoke, sql, isolation, upgrade, backup,
  benchmark, soak, observability` with `--check`, `--plan`, `--dry-run`, and
  fail-closed live refusals: build/smoke/sql/isolation delegate
  `linux-full-regress.sh --platform`; benchmark/observability delegate with
  `DOCKER_DEFAULT_PLATFORM` and require `--artifacts-dir`; upgrade, backup, and
  soak live matrix execution are explicit GAPs (exit 78) because scripts exist
  but matrix orchestration/artifacts are not wired. Offline tests:
  `scripts/ci/test_live_drill_matrix.sh` (wired into `script-dry-runs`).
  Wired as offline `live-drill-matrix-plan` in `nightly.yml` and
  `full-matrix-plan` / opt-in `full-matrix` (`linux/amd64`+`linux/arm64`,
  build/smoke/sql/isolation) in `experimental-live-drills.yml`.
- Added `scripts/ci/test_workflow_matrix.py` workflow drift/guard tests
  (YAML parse, pinned toolchains/images, legacy bare `postgres:18` allowlist,
  required jobs/lanes/docs; actionlint runs if locally available and skips
  explicitly otherwise), wired into `verify-all.sh --lane script-lint`.
- New documentation: `docs/ci-matrix.md`. Local validation was offline only:
  lanes `script-lint`, `script-dry-runs`, `doc-paths`, `security-ratchet`, new
  test scripts, and local actionlint. **Hosted Actions remain disabled (HTTP
  422); no hosted run is claimed.** Not run locally: real full-workspace
  compile/test, live sanitizer/Miri execution, live drill matrix, and the
  documented live crash/fuzz and upgrade/backup/soak GAP modes.


## W208 update (2026-12-28): SQL divergence register + enforced hunk-level semantic gate

- Added machine-readable `scripts/regress/sql_divergence_register.json`
  (`pgrust-sql-divergence-register/v1`) recording owner dispositions for the 13
  Linux SQL regression divergences: 4 tie/unordered baseline countersigns, 7
  accepted result-neutral plan-shape entries (non-blocking planner-parity
  follow-ups), `aggregates` parallel/Gather carve and `sysviews` Gravity
  memory-context carve (`docs/design/carve-ratifications.md` §12/§13).
- `scripts/regress/analyze_sql_divergences.py` validates register
  schema/coverage/status/allowed labels/hunk budgets and fails closed on
  mismatch; `scripts/ci/linux-full-regress.sh` now always enforces this
  hunk-level semantic gate after the raw policy summary (`--semantic-report`
  legacy no-op). Raw 99 PASS / 13 FAIL remains separately visible; expected
  outputs/SQL unmodified.
- Tests: analyzer **30 pass** (23 -> 30); `test_linux_full_regress.sh` **42
  passed**; preserved W175 evidence re-analyzed with register exits 0,
  `register_issue_count=0`, 118 classified hunks, 0 real mismatches. Not a new
  live `pg_regress` Docker run; hosted CI remains disabled. Remaining: broader
  upstream regression corpus beyond the 112-test selection and planner-parity
  performance follow-ups.

## W209 update (2026-12-28): workflow action SHA pinning + strict gate

All 155 `.github/workflows/` `uses:` references are pinned to full 40-hex
commit SHAs (with tag comments); `check_action_pins.sh --strict --check` is
enforced in `verify-all.sh --lane script-lint` and `supply-chain.yml` comment
references the check. Dependabot config added previously updates pins weekly.
Hosted Actions dispatch remains blocked (HTTP 422, owner action).

## W213 update (2026-12-28): owner-gated release container path + hosted action-pin check

`release.yml` now wires `container-release-plan` (owner gate
`vars.ENABLE_CONTAINER_RELEASE == 'true'` + `CONTAINER_REGISTRY`/
`CONTAINER_REPOSITORY`/`CONTAINER_SIGN_MODE` + registry/cosign secrets/tools;
disabled skips with notice, enabled misconfiguration fails closed),
`container-build` (Linux x86_64/aarch64 matrix: validated release tarballs ->
digest-pinned-base reproducible OCI archive + pinned syft 1.58.0 container
SBOM -> `container-image-<platform>` artifacts; no secrets/push/sign) and
`container-release` (immutable-tag refusal, `v<version>-amd64`/`-arm64`
push via `--password-stdin`, digest resolution/cross-check, pinned cosign
2.4.1 sign/attest/verify with keyless OIDC or 0600 base64 key temp files,
`container-release-evidence` report + SBOMs/metadata/logs; never `latest`,
no combined multi-arch index). `supply-chain.yml` adds offline `action-pins`
running `check_action_pins.sh --strict --check`; all 164 workflow `uses:`
refs remain full-SHA pinned. Offline `test_release_container_workflow.py`
(54 assertions) is invoked by `test_container_signing.sh` (29 cases, existing
`script-dry-runs` lane; no `verify-all.sh` edit). Local validation: YAML
parse/actionlint, test_container_signing/workflow test, shellcheck/bash -n/
py_compile, `doc-paths`, `script-lint`, `security-ratchet`; evidence under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w213-release-container-signing/`.
**Remaining gaps/blockers:** no hosted container build/push/signature/
attestation or hosted `supply-chain.yml` action-pins run exists; owner must
approve registry, configure protected `release` env vars/secrets, and enable
GitHub Actions (currently disabled, HTTP 422); container digest/SBOM is not
auto-attached to the draft release/MANIFEST, no combined multi-arch index,
and AGPL/source-offer + base-image policy reviews remain open.

## W225 update (2026-12-28): extended SQL batch4 (non-gating)

- Extended `scripts/regress/run-extended-sql-regression.sh` with
  `--profile batch4` (default `all` = batch1+batch2+batch3+batch4, 23 batches /
  **101 selected extended tests** + 20 baseline prerequisite runs = 121
  requested; bounds 10..110 extended / 130 total, per-batch max 20) and a final
  7-batch / **14-test** selection disjoint from the 112-test baseline and
  W212/W216/W221's 87: `copy_io` (`copy copyselect copydml copyencoding`),
  `copy2_lobj` (`copy2 largeobject`), `plpgsql`, `psql` (prereq
  `create_index,create_am`), `event_triggers` (prereq `create_index,create_am`:
  `event_trigger event_trigger_login`), `pubsub` (`publication subscription`),
  and `numa_tablespace` (`numa tablespace`). `create_am` needs `create_index`
  fixtures (`fast_emp4000`/`grect2ind`); its x2 prerequisites pass, while
  `create_index` x2 remains the known accepted baseline tie-order divergence.
- Added static `explicit_excluded_spec` table with reasons for the 5 remaining
  non-runnable upstream tests: `collate.icu.utf8` (ICU provider/locales),
  `collate.linux.utf8` (Linux/glibc locale output), `collate.windows.win1252`
  (Windows-only), `opr_sanity` (C `regress.so` `binary_coercible` helper),
  `select_views` (depends on harness-excluded `create_view` C-lib fixture).
  `--plan`/`--check` now enforce full corpus accounting: **112 baseline + 101
  selected extended + 15 built-in harness exclusions (`test_setup` + 14 C
  `regress.so`) + 5 explicit exclusions = 233/233**, remaining 0; live
  evidence also records `env/excluded-tests.tsv`.
- Offline `scripts/regress/test_extended_sql_regression.sh` **208 passed, 0
  failed** (was 158; batch4 plans/checks/dry-run/live filtering, explicit
  exclusion overlap/duplicate/corpus-accounting negatives, updated counts);
  `bash -n`/shellcheck clean.
- Live Linux aarch64 disposable `postgres:18` (same digest, Debian 13,
  `postgresql-server-dev-18=18.7-1.pgdg13+5`, pinned libpq 18.7; same
  W199/W168 `main_main/full` artifact, hashes recorded) profile all: harness
  OK, 0 timeouts/missing TAP/internal errors/skips; extended **81 PASS / 20
  FAIL / 0 SKIP** (W212 29/6 + W216 24/8 + W221 16/4 + W225 12/2),
  prerequisites **14 PASS / 6 FAIL** (accepted baseline `create_index` x5 +
  `geometry` tie-order), total **95 PASS / 26 FAIL / 0 SKIP**. Profile batch4
  alone: extended **12 PASS / 2 FAIL / 0 SKIP**, prerequisite **2 PASS / 2
  FAIL**, total **14 PASS / 4 FAIL / 0 SKIP**.
- Batch4 failures: `copy2` (1 diff hunk; `CREATE TABLE hard_err(foo widget)`
  fails because `widget` comes from harness-excluded C `create_type`; not a
  copy2 engine bug) and `plpgsql` (1 EXPLAIN-only `Gather` vs `Result` hunk
  under `debug_parallel_query=on`; all PL/pgSQL execution output matches).
  `psql` passed byte-for-byte in both final runs; a reconnaissance run with
  incomplete `create_am` prerequisite observed one timing-sensitive
  rows-before-error hunk at `select 1/(15-unique2) ... limit 19` (upstream
  comment notes timing-dependence). No new value/error bug, timeout, or
  unsupported-feature crash; no Rust fix or SQL/expected/allowlist/register
  change. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w225-sql-extended-batch4/`
  (root profile all + `profile-batch4/`); profile all report JSON SHA-256
  `3881fb537a99b2f5261f33bbaa145c9d73414d8b4dc9f42b0f4d9f3274223cd8`, batch4
  JSON `e16d45e63d9c682cecc4baab2f2a8488b96a20d8d73bf84ac37bf7ea1e86d7c8`.
  Docs updated (`sql-regression-extended-results.md`, GOALS/README/
  `docs/production/README.md`/this doc/`regression-divergence-policy.md`).
- Remaining gaps: extended lane still non-gating and not wired into
  `verify-all.sh`/workflows; local arm64 Docker only (no x86_64 live run/
  hosted Actions); planner/parallel/ordering-fixture follow-ups, `copy2`
  C-fixture `widget` gap, `psql` timing-sensitive rows-before-error streaming,
  and existing baseline `create_index`/`geometry` tie-order divergences.

## W221 update (2026-12-28): extended SQL batch3 (non-gating)

- Extended `scripts/regress/run-extended-sql-regression.sh` with
  `--profile batch3` (default `all` now batch1+batch2+batch3) and a third
  curated 6-batch / **20-test** selection disjoint from the 112-test baseline
  and W212/W216's 67 (87 extended total; bounds 15..100 extended / 120
  requested; 16 baseline prerequisite runs, 103 requested; per-batch max 20):
  `numeric_window` (prereq `numeric`: `numeric_big window temp matview
  compression`), `queries_cte` (prereq `create_misc`: `with insert
  foreign_key`), `security` (`privileges rowsecurity`), `alter_table` (prereq
  `create_index`: `alter_table`), `parallel` (prereq `create_misc`:
  `select_parallel write_parallel vacuum_parallel maintain_every`),
  `catalog_ts` (`stats_import tsearch tsdicts psql_crosstab psql_pipeline`).
  `opr_sanity` was evaluated and deliberately left unselected because it needs
  the C `regress.so` `binary_coercible` helper from `test_setup` (14
  missing-function errors).
- Offline `scripts/regress/test_extended_sql_regression.sh` **158 passed,
  0 failed** (was 130; batch3 profile/checks/dry-run/live filtering, duplicate
  prerequisite negative, updated bounds/counts); `bash -n`/shellcheck clean.
- Live Linux aarch64 disposable `postgres:18` (same digest, Debian 13,
  `postgresql-server-dev-18=18.7-1.pgdg13+5`, pinned libpq 18.7; same
  W199/W168 `main_main/full` artifact, hashes recorded) profile all: harness
  OK, 0 timeouts/missing TAP/internal errors/skips; extended **69 PASS /
  18 FAIL / 0 SKIP** (W212 29/6 + W216 24/8 + W221 16/4), prerequisites
  **12 PASS / 4 FAIL** (unchanged accepted baseline `create_index` x3 +
  `geometry` tie-order), total **81 PASS / 22 FAIL / 0 SKIP**. Profile batch3
  alone: extended **16 PASS / 4 FAIL / 0 SKIP**, prerequisite 3/1, total **19
  PASS / 5 FAIL / 0 SKIP**. New batch3 failures are plan-shape (`with`: 3
  EXPLAIN hunks; `write_parallel`: 4 parallel-plan hunks), unordered/tie-order
  fixture + 4 plan-shape hunks (`window`: 63 ordering + 4 EXPLAIN hunks), or
  parallel/Gather carve + plan-shape + parallel stats/context
  (`select_parallel`: 44 EXPLAIN hunks, 1 missing `parallel worker` context,
  1 `pg_stat_database` launch count `t|t` vs `f|f`; query values match); 0 new
  `+ERROR:` lines, no value bug, no fix/allowlist/register/SQL/expected
  changes. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w221-sql-extended-batch3/`
  (root profile all + `profile-batch3/`); profile all report JSON SHA-256
  `97a93cb120114f4a95d3dafa85689d7a9c6ece570394ab36788973d9d5def161`.
  Docs updated (`sql-regression-extended-results.md`,
  GOALS/README/this doc/`regression-divergence-policy.md`).
- Remaining gaps: **19 of 233** upstream SQL tests unselected (ICU/Linux/
  Windows collation, copy*, event_trigger*, largeobject, numa, opr_sanity
  C-helper dependency, plpgsql, psql, publication/subscription,
  select_views, tablespace); extended lane remains non-gating and not wired
  into `verify-all.sh`/workflows; planner/parallel parity + ordering-fixture
  and parallel instrumentation follow-ups; local arm64 Docker only (no x86_64
  live run or hosted Actions); `verify-all.sh` still has stale inline
  comments/description for the extended lane (not edited per W221 scope).

## W216 update (2026-12-28): extended SQL batch2 + profiles (non-gating)

- Extended `scripts/regress/run-extended-sql-regression.sh` with
  `--profile {all,batch1,batch2}` (default all), a second curated 5-batch /
  **32-test** selection disjoint from the 112-test baseline and W212's 35
  (67 extended total), bounded 15..80 extended / 80 requested (79 requested:
  67 extended + 12 baseline prerequisite runs; `create_index` reused across
  fresh-cluster `brin`/`catalog_xml` batches, duplicate within batch rejected).
  `catalog_xml` prerequisite chain
  (`create_index line lseg box path polygon circle geometry hash_index
  create_index_spgist brin`) provides full fixtures for `geometry`/`amutils`
  and runs `stats_ext` before `stats` (both pass).
- Offline `scripts/regress/test_extended_sql_regression.sh` **130 passed,
  0 failed** (was 88; profiles plan/check/dry-run/live filtering, duplicate
  prerequisite negative, updated counts); `bash -n`/shellcheck clean.
- Live Linux aarch64 disposable `postgres:18` (same digest, Debian 13,
  `postgresql-server-dev-18=18.7-1.pgdg13+5`, pinned libpq 18.7; same
  W199/W168 `main_main/full` artifact, hashes recorded) profile all: harness
  OK, 0 timeouts/missing TAP/skips; extended **53 PASS / 14 FAIL / 0 SKIP**
  (W212 29/6 + W216 batch2 24/8), prerequisites **9 PASS / 3 FAIL** (known
  baseline tie-order `create_index` x2 + `geometry`), total **62 PASS / 17
  FAIL / 0 SKIP**. New batch2 failures: `merge` (unordered trigger/RETURNING +
  EXPLAIN instrumentation), `rowtypes` (plan-shape + unordered two-row output),
  `partition_aggregate`/`partition_join`/`partition_prune` (EXPLAIN/parallel
  plan shape), `explain` (EXPLAIN format/shape), `memoize` (plan shape),
  `join_hash` (plan/parallel + hash-batching stats; query results match); no
  new value/error/unsupported bug, no fix/allowlist/register/SQL/expected
  changes. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w216-sql-extended-batch2/`
  (`README.md`, `env/`, `logs/`, `reports/extended-sql-report.{json,md}`,
  `sql/<batch>/`, 186 hashed files); report JSON SHA-256
  `c42840b7e6c63893f3e2b501c0e658f9a534fc56f0eabd3486378a7e6850a517`.
  Docs updated (`sql-regression-extended-results.md`, GOALS/README/this doc/
  `regression-divergence-policy.md`).
- Remaining gaps: 39 of 233 upstream SQL tests unselected (heavy COPY/INSERT/
  plpgsql/privileges/rowsecurity/window/with/alter_table/foreign_key,
  largeobject/tablespace/event_trigger/publication/subscription, ICU/Linux/
  Windows collation, psql/tsearch/stats_import/parallel/planner suites,
  etc.); extended lane remains non-gating and not wired into
  `verify-all.sh`/workflows; planner/parallel parity + EXPLAIN/hash-batching
  instrumentation follow-ups; local arm64 Docker only (no x86_64 live run or
  hosted Actions); `verify-all.sh` W212 comment still mentions 88 offline
  cases (not edited per W216 scope).

## W212 update (2026-12-28): extended SQL regression coverage lane (non-gating)

- Added `scripts/regress/run-extended-sql-regression.sh` with `--help`,
  `--plan`, `--check`, `--dry-run` and live disposable-Docker mode using
  existing `scripts/regress/run-sql-regression.sh`; curated 35 additional
  upstream 18.6 tests in 5 batches plus baseline prerequisite `create_index`
  (all extended tests disjoint from the 112-test policy baseline; no C
  `regress.so` or `test_setup`; bounds 15-40). Raw `sql/<batch>/` results/diffs/
  logs preserved; JSON/Markdown reports include per-test pass/fail/skip and
  SHA-256 hashes; harness errors/timeouts/missing TAP/report fail closed.
  Offline test `scripts/regress/test_extended_sql_regression.sh` **88 passed,
  0 failed** (fake Docker stub, selection/bounds/overlap/unknown-test
  negatives, report pass/fail/skip and fail-closed cases; no Docker daemon).
- Live validation in disposable `postgres:18` (digest
  `5bf055c7...fae579`, Debian 13 aarch64, `postgresql-server-dev-18=18.7-1.pgdg13+5`,
  pinned `libpq5`/`libpq-dev=18.7-1.pgdg13+5`) against W199/W168 arm64
  `main_main/full` artifact (`postgres` `f360a123...`): harness OK, extended
  **29 PASS / 6 FAIL / 0 SKIP** + prerequisite 0/1 (`create_index` known
  tie-order) = **29 PASS / 7 FAIL / 0 SKIP**. Failures: plan-shape
  (`generated_virtual`, `limit`, `incremental_sort`, `groupingsets`) and
  unspecified-order fixtures (`sqljson` window aggregate, `tsrf` `DISTINCT ON`
  without `ORDER BY`); no new value bug/error/timeout/C-extension failure. No
  fixes, no expected/SQL edits, no allowlist/register changes. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w212-sql-extended/`; doc
  `docs/production/sql-regression-extended-results.md`.
- Remaining gaps: extended lane is non-gating and not wired into
  `verify-all.sh`/workflows; 71 of 233 upstream SQL tests remain unselected
  (heavy load/copy/insert/plpgsql/window/with/alter_table/privileges/foreign
  key, extensions/tablespace/largeobject/event_trigger/publication/
  subscription, ICU/Windows collation, partition/stats/planner suites);
  planner-parity follow-ups remain; local arm64 Docker only (no x86_64 live
  run, no hosted Actions).

## W211 update (2026-12-28): upgrade completeness (pgrust->native cutover, pgrust plan apply, extension preflight)

- **Cutover drill:** W211 closes the W205 direction gap: pgrust 0.4 -> native
  PG18.7 live small-scale cutover drill PASS on `postgres:18 --network none`
  with a heap+`pgrcolumnar` fixture via new
  `cutover_drill.sh --convert-columnar-to-heap` forwarding (report field
  `convert_columnar_to_heap`, usage-refused for pgrust target), 5
  tables/checksums, sequence/roles/extensions, target switch write visible,
  source unchanged/serviceable/rollback_ready=1, RTO 5s/RPO 0 frozen; plus
  columnar-without-convert, active-writer (`failed_preflight`) and
  simulation-verification-failure rollback negatives. Native->pgrust remains
  W205 live. Offline `test_cutover_drill.sh` **23 passed** (was 20).
- **Apply replication plan:** live-validated `apply_replication_plan.sh`
  against a **pgrust 0.4 target** with a native PG18.7 publisher: physical and
  logical slots, subscription with `slot_name`/`create_slot`/`enabled`/
  `binary`/`streaming=parallel` + owner, active `pg_stat_subscription`, initial
  3-row sync + streamed 4th row, idempotent rerun (applied 0 skipped 3), four
  fail-closed negatives, no secret leak. Native PG18.7 target+source remains
  W202; 102 offline tests unchanged.
- **Extension preflight:** compared stock postgres:18 controls (46) vs pgrust
  0.4 share (48): native-only = none (pgrust adds `pg_cron`, `vector`), so no
  real stock missing control exists in that image; a clearly labelled
  synthetic SQL-only fixture `scripts/ops/fixtures/w211-test-share/extension/
  w211_fixture_ext` exercises missing-target refusal. Live:
  `logical_upgrade.sh`/`cutover_drill.sh` refuse with
  `extensions_preflight_missing=1` naming `w211_fixture_ext=1.0` (dry-run and
  live; no target/dump), `--allow-missing-extension` unsafe override warning
  works, and `pgcrypto`/`hstore`/`uuid-ossp` pass preflight ok=4 plus a live
  logical migration with target extension inspection (`uuid_generate_v4()`
  works on pgrust). `test_native_pg_migrate.sh` **97 passed** (counter
  assertions); refusal messages now carry `extensions_preflight_missing`.
- **Still open:** local arm64 Docker small-scale only, trust auth, no
  TLS/SCRAM/DNS/service switch, no production cutover certification, large
  scale, x86_64 or hosted CI; synthetic fixture is not real PostGIS/plpython/
  C-extension install evidence; apply pgrust-target fixture uses superuser
  owner and does not verify worker health/lag or long streaming; quiescence is
  check-time only; cutover timings whole seconds/RPO=0 frozen drill only.
  Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/
  w211-upgrade-completeness/`; details `docs/production/upgrade-live-results.md`
  W211.

## W217 monitoring dashboards (2026-12-28)

Static validation only (no live Grafana server/datasource provisioning/render).
Added `deploy/monitoring/dashboards/pgrust-overview.json` (`uid=pgrust-overview`,
`schemaVersion` 39, 53 panel entries = 5 rows + 48 stat/timeseries panels, 78
PromQL targets, no duplicate/overlapping gridPos), `dashboards-provisioning.yaml`
(no credentials) and `dashboards/README.md` (job-label assumptions matching
`job=pgrust`, `node_job=node`, `aux_job=pgrust-aux`/bridge `node`,
`mountpoint=/var/lib/pgrust`; variables, metric/panel/alert mapping,
provisioning/import, limits). Covers all 10 SQL contract metrics, all 29 native
`pgrust_instance_aux_*` gauges, all 26 watcher textfile metrics, 2 aux bridge
timestamps, host `node_*`/`up`, with thresholds mirroring `alerts.yml`.
`scripts/ops/test_monitoring_dashboards.py` (stdlib; `--self-test` 9/9 mutation
rejects) validates JSON/schema/layout, datasource `${datasource}` and template
references, secret-like content, parsed metric contracts from `alerts.yml`,
`postgres_exporter.yml`/`metrics_queries.sql`, `instaux/src/metrics.rs`,
`pgrust_aux_bridge.py`, `pgrust_metrics_watcher.py`, full contract coverage,
and optional `promtool check rules` (SKIP explicitly when locally absent;
optional cached digest-pinned container `promtool check rules` SUCCESS: 78
rules found); run PASS `sql=10 native_aux=29 bridge_only=2 watcher=26
alert_exprs=39 allowed=75`, dashboard `panels=53 targets=78 metrics=75`; new
`deploy/monitoring/tests/test_dashboards.py` 3 unittest cases run by existing
discovery; `bash scripts/ops/test_observability_live_drill.sh` 13/13;
`doc-paths`/`script-lint`/`security-ratchet` pass; docs updated
(`docs/runbooks/observability.md`, `deploy/monitoring/README.md`,
`docs/production/observability-live-results.md`,
`docs/production/{GOALS,README,verification-gaps}.md`); evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w217-monitoring-dashboards/`.
Remaining: live Grafana server/datasource provisioning/render/screenshot,
recording rules, optional `queries.sql` extension/memory-broker panels,
multi-host/clean-host deployment, real notification receivers, x86_64/hosted
CI; main agent to wire `python3 scripts/ops/test_monitoring_dashboards.py`
into `script-dry-runs` (`verify-all.sh` not edited here).

## W215 update (2026-12-28): pgrcolumnar MERGE and ON CONFLICT DO NOTHING

- **Code:** removed the typed `pgrcolumnar does not support MERGE` refusal
  (`pgrc_am::dml::TrickleOp::Merge`/`trickle_unsupported` deleted; stale
  `pgrc_am` lib/dml module docs updated) and admitted `CMD_MERGE` in
  `pgrc_front::dml::admit`. Gravity MERGE admission now accepts `Member::TargetAm`
  on the rows road (`r.am != Heap && !r.rows` still refuses other AMs),
  `merge/lower.rs` handles target `tableoid` for `TargetKind::Am`, and the
  write host accepts `Cmd::Merge` for a writable non-heap AM and arms refetch
  cache for `Cmd::Merge`. `INSERT ... ON CONFLICT DO NOTHING` is admitted via
  `OnConflictAction` threaded through `table_modify_admit`/`admit_target`
  (typed `0A000` fallback remains for `ON CONFLICT DO UPDATE`; PG natural
  42601/42P10/42704 errors apply for invalid/missing targets); the pgrcolumnar
  speculative tableam arms are safe no-op wrappers (no unique/exclusion index
  can exist, normal insert + success no-op; unreachable conflict -> `XX000`).
- **Rust tests:** `pgrc_front` dml/route admit tests updated
  (`dml_and_on_conflict_do_nothing_admitted_do_update_refuses`,
  `on_conflict_do_nothing_admitted_do_update_refuses_and_typed_triggers_need_positions`),
  `tableam` tests
  (`pgrc_modify_admit_serves_dml_and_do_nothing_conflict_only`,
  `pgrc_speculative_completion_is_a_noop_on_success_only`), stale `pgrc_am`
  trickle refusal pin removed. Host run:
  `cargo check` on touched crates PASS; `cargo test --lib` pgrc_front 96 pass,
  pgrc_am 222 pass/6 ignored, tableam 16 pass, gravity_hosts 141 pass/1
  ignored, gravity_lowerv4 641 pass, gravity_exec `ops::modifytable` 4 pass;
  `clippy --no-deps ... -D warnings` PASS; `copy_cmd --lib` 83 pass + 2
  pre-existing Parquet-fixture failures (`cases run: 0`, unrelated);
  `security-ratchet`, `cargo xtask check workspace-deps --enforce`,
  rustfmt/git diff check clean.
- **Build + live SQL differential:** fresh Linux arm64 `dist` binary built in
  existing `w168-arm64-builder:rust1.96` (isolated external cargo home/target,
  no host cargo write; build log kept; caches deleted after evidence) —
  `postgres` SHA-256
  `4e7f63b9eb574d847d8aa84c5954b37946d8e9e59ebd892f6baa4b7ede7771d1`
  (`initdb` `d7344798...`, `psql` `4472267d...`, share manifest
  `a496a972...`). Disposable `postgres:18 --network none --user postgres`
  runs on official PG18.7 heap, pgrust heap and pgrust pgrcolumnar twins:
  **`RESULT: MATCH`** for official heap vs pgrust pgrcolumnar (and
  official heap vs pgrust heap) over empty/plain-target MERGE matched
  UPDATE/DELETE/DO NOTHING, multiple WHEN, NOT MATCHED INSERT/DO NOTHING,
  source SELECT, duplicate NOT MATCHED rows and matched 21000 error, direct
  MERGE RETURNING (`merge_action()`, OLD/new rows) and `tableoid::regclass`,
  transaction commit/rollback/savepoint, and `pgrc_flush` / `pgrc_compact`
  (`concat`) / `VACUUM` / `CHECKPOINT` visibility; and ON CONFLICT DO NOTHING
  bare single/multi/SELECT/RETURNING on fresh and populated targets, no-unique
  duplicate insert, expected target/constraint/DO UPDATE errors, rollback,
  non-unique-index speculative path (INSERT + index-scan read) and
  maintenance visibility. Server logs had no PANIC/assert/crash. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w215-columnar-dml/`
  (`README.md`, `env/`, `logs/linux-build.log`, `sql/`, `runs/`, `art/`).
- **Remaining:** `ON CONFLICT DO UPDATE`/real arbiters need unique/exclusion
  indexes (still refused at DDL); MERGE only validated/admitted for single
  plain pgrcolumnar targets (routed/partitioned/inheritance, triggers, and
  indexed target update shapes keep existing refusals); concurrent
  MVCC/EPQ/locking isolation not live-tested (overlay runner absent); local
  arm64 Docker only, no x86_64/hosted CI.

## W218 update (2026-12-28): bundled psql `load_balance_hosts=random`

- **Code:** `crates/bin/psql/src/conninfo.rs` accepts libpq
  `load_balance_hosts=disable|random` (compiled default `disable`), rejects
  invalid values including wrong case and explicit empty with `invalid
  load_balance_hosts value: "<v>"` before dialing, and resolves
  conninfo/URI/service/`PGLOADBALANCEHOSTS` through the existing options
  ladder. `main.rs` mirrors `connectOptions2`: seeds `pg_prng` from
  `pg_strong_random` (time/PID/address fallback), shuffles whole
  host/hostaddr/port `HostTarget` tuples once per connection attempt with
  libpq's inside-out Fisher-Yates shuffle, reuses that order for the
  `prefer-standby` second pass and password-prompt retries, keeps
  `target_session_attrs` failover, shuffles resolved TCP address order, and
  keeps active host/port/`\conninfo` reporting correct. Adds only existing
  workspace `pg_prng`/`pg_strong_random` deps; zero new `unsafe`.
- **Tests:** `cargo test --offline --locked -p psql` **137 unit + 118
  integration** pass (2 new main.rs unit tests for seeded shuffle
  bijection/tuple pairing/determinism + disable order and host/hostaddr/port
  pairing, conninfo parse/URI/env-default/invalid-empty assertions, 1 new
  integration test `load_balance_hosts_random_permutes_hosts_and_forms`
  covering disable identity, 32-attempt explicit/env/URI random reaching both
  healthy fake hosts, hostaddr+host pairing, random+prefer-standby two-pass
  with/without standby, unreachable-host failover, invalid/empty pre-dial
  errors). fmt clean; clippy no new warnings in added code; security ratchet
  passes. Live Linux arm64 fast-profile bundled psql (SHA-256
  `4ba214976d71f0df502f06de9a45ae02323ae27ecb5ba46bbc3f748f20b619e3`) in
  disposable `postgres:18 --network none` against two real PG18.7 clusters
  (read-write + read-only), compared with official PG18.7 psql: **24/24
  PASS** (disable first-port 5 each; random conninfo 60/env 40/URI 40/
  hostaddr-list 30 each with both ports reached, zero errors/stderr;
  `target_session_attrs=read-only|read-write` + random 24 each always
  matching port; down-port failover 12 each; invalid bogus/case/empty
  conninfo+URI/env errors byte-identical rc/stdout/stderr). Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w218-psql-load-random/`;
  containers removed, build caches deleted. Remaining: GSSAPI/SSPI/OAuth and
  pass-through SCRAM keys fail-closed; real streaming-standby and multi-A DNS
  live fixtures not run; x86_64/release artifact and hosted CI not run.

## W223 Hearth memory observability (2026-12-28)

Read-only code path + unit/static validation only (no live Linux server run):
added `pagepool::accounting()`/`PoolAccounting` (`crates/_support/pagepool/src/accounting.rs`,
no allocation/syscall/mutation), `pgrust: memctx` bounded `memctx: pool ...`
lines, `pgrust_memory_settings` `pool_idle_tail`/`pool_peak_release` rows, and
optional `pgrust_memory_pool` SQL view/function (OID 9082 in
`crates/gravity/hosts/src/membroker/pool.rs`, `scripts/memory-broker-views.sql`,
§11 of `deploy/monitoring/queries.sql`). Tests: `cargo test --locked --offline
-p pagepool --lib` (17 pass; 5 accounting off/on/tag/env tests), gravity_hosts
c11 pool/settings rows, `python3 scripts/ops/test_memory_views.py` (89 checks),
plus doc-paths/script-lint/security-ratchet; evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w223-hearth-memory-observability/`.
Remaining gaps: no live Linux SQL view/memctx execution or `postgres_exporter`
metric/dashboard panel (optional SQL view only); Hearth ≤1 MB/conn target still
unmet (~1.08–1.26 MB/conn W123/W128); no per-connection live/stack reduction;
`memctx` stack `high_water_kb` pin distortion and broker `thread_stacks`/
`allocator_retained` coarse term remain; mimalloc fields remain mimalloc-specific.


## W224 update (2026-12-28): replication plan apply sync/health wait

- **Closed (code + offline + live small fixture):**
  `scripts/ops/apply_replication_plan.sh` now supports opt-in
  `--wait-sync-timeout SECONDS` (0 default legacy), `--require-worker-healthy`
  (requires timeout>0; rejects `enabled=false` before target connection/
  mutation), and `--max-lag-bytes N` (requires wait; bounds best-effort
  target-side receive lag). Enabled created/skipped subscriptions are polled
  (0.2s) for active leader worker `pid` (`pg_stat_subscription` relid IS
  NULL), all `pg_subscription_rel` states `r` (zero tables passes), and
  bounded lag; timeout/unsupported/malformed health queries fail closed with
  exit 1 and FAIL report carrying `sync`/`subscription_sync` (`status`,
  `waited_ms`, worker, table counts, `lag_bytes`, pid/LSNs; no secrets).
  Disabled plan subscriptions report `status=disabled` and are not waited
  without `--require-worker-healthy`. pgrust 0.4 gravity rejects the original
  combined multi-subquery health SELECT (D2129); the implementation uses two
  simple stats queries compatible with native PG18.7 and pgrust 0.4 and fails
  closed on errors. Live native PG18.7 and pgrust 0.4 small fixtures:
  sync-before-return, streamed row, idempotent rerun with wait, disabled/
  strict rejection, native negative timeout (target CHECK constraint) FAIL
  report then idempotent recovery; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w224-apply-plan-health/`.
  Offline `test_apply_replication_plan.sh` **148 passed, 0 failed** (was 102);
  `bash -n`/`shellcheck`, doc-paths/script-lint/security-ratchet clean.
- **Remaining:** publisher-side old subscription/slot cleanup and resync,
  TLS/SCRAM/DNS/production cutover and service switching, `lag_bytes` is a
  target-side receive estimate (not publisher retained WAL/commit lag) and
  waits are apply-time only (no continuous monitoring or long-running load/
  stress), large-scale/x86_64/hosted CI, superuser subscription-owner fixture.

## W229 Hearth memory-pool metrics + dashboard (2026-12-28)

Static validation only (no live Linux server/postgres_exporter/Prometheus/
Grafana scrape in this round): added 26 diagnostic `pgrust_memory_pool_*`
gauges via `deploy/monitoring/postgres_exporter.yml`/`metrics_queries.sql`
reading the optional `pgrust_memory_pool` view (pool bytes/flags, warm split
by `part`, in-use by `tag`, idle-tail flags/counters, resident bytes/age with
non-NULL guard, allocator info; 10 alert-contract SQL metrics preserved; no
new alert rule/threshold); added Hearth memory-pool row (10 panels, ids 55-64;
dashboard 64 entries / 6 rows / 58 panels / 105 targets / 101 metrics) and
updated validator/test contracts (36 SQL = 10 alert + 26 diagnostics, 10th
self-test mutation, mirror checks). Results: validator PASS, self-test 10/0,
unittest discovery 16 OK, offline `test_observability_live_drill.sh` 13/13,
`test_memory_views.py` 89 checks OK, cached digest-pinned `promtool check
rules` on 105 generated expressions `SUCCESS: 105 rules found`, native PG18
disposable SQL smoke over the extracted queries/mock W223 table
(`SQL_SMOKE_ON_OK`/`SQL_SMOKE_OFF_OK`), doc-paths/script-lint/security-ratchet
PASS. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w229-memory-pool-metrics/`.
Remaining gaps: no live SQL view/exporter/Prometheus/Grafana scrape or render;
optional view must be applied by superuser before pool metrics appear; pool
panels diagnostic only; no ≤1 MB/conn reduction (W123/W128 ~1.08–1.26 MB/conn)
or per-connection live/stack reduction; mimalloc-specific fields remain
limited; non-pool memory views not dashboarded; multi-host/clean-host/x86_64/
hosted CI remain open.

## W228 update (2026-12-28): TLS/SCRAM migration/apply/encrypted backup validation

- **Closed (scripts + offline + live loopback):** established a disposable
  `postgres:18 --network none` loopback TLS/SCRAM topology (ephemeral CA/server
  cert CN=localhost SAN DNS:localhost/IP:127.0.0.1, `ssl=on`,
  `hostssl ... scram-sha-256`, `hostnossl ... reject`, SCRAM roles, mode-0600
  `PGPASSFILE`, `verify-full`) and live-validated: native PG18.7 TLS/SCRAM
  source -> pgrust 0.4 (`logical_upgrade.sh --globals --metadata
  --test-role-login`, `cutover_drill.sh`), pgrust 0.4 TLS/SCRAM source ->
  native PG18.7 (`native_pg_migrate.sh --convert-columnar-to-heap`,
  `cutover_drill.sh`), 7 migration/cutover fail-closed negatives (wrong
  CA/wrong password/`PGSSLMODE=disable`, no targets/dumps),
  `apply_replication_plan.sh` TLS/SCRAM target+publisher (slots+subscription
  created/synced with wait/health, idempotent rerun, publisher walsender
  TLSv1.3, 6 fail-closed negatives, no secret leak), and encrypted
  basebackup+WAL+`pitr_encrypted_cadence.sh` from a TLS/SCRAM native PG18.7
  source (`basebackup_crypt.sh backup --offsite-immutable`, 3 fail-closed
  negatives, full T1 cadence PASS, offsite immutable fallback + direct PITR
  T2 PASS, secret sweeps; apply target server log evidence is
  password-redacted because PostgreSQL logs failed `CREATE SUBSCRIPTION`
  conninfo text under default `log_min_error_statement=error`, so production
  should restrict/redact target logs or use a target-owned `passfile=`
  conninfo option). **Fixed real bug:** `basebackup_crypt.sh`
  restore/verify rejected inherited `PGHOST`/`PGPORT`/`PGUSER` from the shell
  as if CLI connection options; now explicit CLI args are tracked separately
  so local restore/verify ignore inherited libpq env while backup honors it
  (and explicit CLI args outside backup are still refused). Hardened
  `apply_replication_plan.sh` target psql with `-w` (no prompt), target/
  restore postgres processes in migration/cutover/PITR scripts unset
  `PGPASSWORD`/`PGPASSFILE`, help documents TLS/SCRAM env. Offline:
  `test_basebackup_crypt.sh` **261** (was 254), `test_native_pg_migrate.sh`
  **98** (was 97), `test_pitr_encrypted_cadence.sh` **212** (2 new),
  `test_apply_replication_plan.sh` 148, `test_cutover_drill.sh` 23; bash -n/
  shellcheck clean. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w228-tls-scram-migration/`;
  docs `upgrade.md`, `upgrade-live-results.md`, `backup-restore-pitr.md`,
  `README.md`, `GOALS.md`.
- **Remaining:** single-container loopback small fixture only (`--network
  none`); no DNS/service switch, production cutover certification, multi-host
  network, large scale, x86_64, or hosted CI. Temporary migration/cutover
  target and PITR restore target remain private Unix-socket trust auth (no
  target TLS listener); production target TLS/HBA install remains manual.
  Apply live TLS target was native PG18.7 (pgrust target TLS apply/outbound
  TLS subscription worker not separately run). Encrypted-backup TLS source
  was native PG18.7 (pgrust TLS source encrypted backup/PITR not separately
  run; W219 used trust socket). No external PKI/CRL/mTLS/cert rotation, no
  AEAD/KMS/rotation, local 0444 offsite not cloud WORM/remote transport, timer
  not fired.

## W231 Hearth memory observability + W229 metrics: live validation (2026-12-28)

Closed (live small single-host): fresh Linux arm64 fast-profile pgrust
artifact from current main `adece599da` (`postgres` SHA-256 `d92fb1bb...`,
built in `w168-arm64-builder:rust1.96`) live-validated in disposable
`postgres:18 --network none --user postgres`: superuser-applied
`scripts/memory-broker-views.sql`; `pgrust: memctx` preserved existing lines
and emitted four bounded `memctx: pool ...` lines (hearth pool on,
claimed/warm/in-use/resident/idle-tail coherent; non-superuser rejected);
`pgrust_memory_pool` 50 rows/6 kinds and `pgrust_memory_settings` 163 rows
including `pool_idle_tail`/`pool_peak_release`; function EXECUTE/view SELECT
grant semantics verified; pool stats moved coherently under workload/concurrent
sessions; five W229 queries from `deploy/monitoring/metrics_queries.sql`
returned expected shapes as superuser and least-privilege role; real cached
`postgres_exporter` 0.21.1 emitted `pg_up 1`, load-error 0, all 26
`pgrust_memory_pool_*` names / 48 series plus existing alert SQL metrics;
mimalloc leg confirmed pool-off zeros/off and NULL resident query 0 rows.
716/716 checks PASS; evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w231-live-memory-observability/`.
Remaining gaps: one local arm64 Docker host, non-root fast-profile single
server; no live Prometheus scrape/Grafana datasource/render/browser run,
Alertmanager or node_exporter in W231; no x86_64/clean-host/multi-host/hosted
CI; optional view still requires superuser apply; pool gauges diagnostic only
(no alert rule); mimalloc Hearth fields zero/off by design; exporter default
`wal` collector `pg_ls_waldir` permission denial under least privilege and
promtool naming-style lints (`_total` gauges, `_ns`/`_ms` abbreviations)
remain open (pre-existing/unrelated to custom SQL); observability only —
≤1 MB/conn target still unmet (~1.08–1.26 MB/conn W123/W128), no
per-connection live/stack reduction; `memctx` stack high-water and broker
`thread_stacks`/`allocator_retained` gaps remain.

## W233 update (2026-12-28): post-cutover replication plan cleanup

- **Closed (code + offline + live small fixture):** new standalone
  `scripts/ops/cleanup_replication_plan.sh` cleans target plan subscriptions
  and stale publisher slots from the W191/W202/W224 redacted
  `pgrust-migration-replication-plan-v1` plan. Destructive behavior requires
  explicit scope (`--drop-slots`/`--drop-subscriptions`/`--mode
  slots|subscriptions|all`) + `--apply` + `--confirm-cutover`; without
  `--apply` it is dry-run only (`--check` validate only, no connection/files);
  `--report-json` atomic mode 0600 status/counts/per-object/redacted errors
  (no secrets/conninfo). Preflights all objects before first mutation:
  target subscription attributes match plan (owner/slotname/publications/
  binary/stream; enabled may be true/false, idle enabled disabled before DROP;
  missing target DB fails closed), source publisher slot candidates are plan
  slots plus subscription `slotname`s deduped. Missing objects skip
  idempotently. Active subscription workers/active DB transactions/active
  slots/wal senders refused without termination; bounded `--wait-timeout`
  polls 0.2s and fails closed on timeout with last state; runtime temporary/
  metadata-mismatched slots refused. `--mode all` drops subscriptions first,
  handles/rechecks publisher slots auto-dropped by DROP SUBSCRIPTION, verifies
  deletion. `psql -w`; passwords rejected in argv; libpq env/`PGPASSFILE`/
  `PGSSLMODE=verify-full`/`PGSSLROOTCERT` passed through for source and target.
- **Live arm64 `postgres:18 --network none` native PG18.7 TLS/SCRAM
  source+target:** apply via existing `apply_replication_plan.sh` (synced,
  rows=3, streamed id=4, TLSv1.3+SCRAM); cleanup check/dry-run PASS;
  fail-closed negatives (no `--confirm-cutover`, active subscription, active
  slot, bounded 1s wait timeout, wrong CA, wrong password, `sslmode=disable`,
  source wrong CA) all exit 1 FAIL reports no mutation/termination; simulated
  cutover disable + idle wait; cleanup all PASS (subscription dropped,
  auto-dropped source slot recheck skipped, 2 plan slots dropped, target
  subscriptions=0/source slots=0/rows=4 retained); idempotent rerun PASS
  dropped=0 skipped=4; secret sweep clean; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w233-replication-plan-cleanup/`.
  Offline `test_cleanup_replication_plan.sh` **134 passed, 0 failed** (also
  inside container); `bash -n`/`shellcheck`, doc-paths/script-lint/
  security-ratchet clean. `verify-all.sh` wired (main integration): new test in `script-dry-runs` (original worker note:
  `script-dry-runs` in this worktree; manual/container runs recorded).
- **Remaining:** small single-container loopback fixture only; operator
  `--confirm-cutover` guard required (tool cannot verify promotion/cutover);
  no automatic subscriber resync, publication/target-side slot/WAL retention/
  archive/old data dir cleanup, or backend termination; pgrust-target cleanup
  not separately live-run; DROP SUBSCRIPTION depends on target catalog conninfo
  reaching old publisher for auto slot drop (source slot phase then rechecks/
  skips); no multi-host/DNS/service switch/production cutover certification,
  large scale, x86_64, hosted CI.

## W240 update (2026-12-28): pgrust 0.4 target cleanup live validation

- **Closed (W233 follow-up, no cleanup script behavior change):**
  `cleanup_replication_plan.sh` live-validated against a pgrust 0.4 TLS/SCRAM
  target with a native PG18.7 TLS/SCRAM publisher in one disposable arm64
  `postgres:18 --network none --user postgres` container (official PG18 `psql`
  as TLS client; ephemeral CA/server cert SAN localhost/127.0.0.1, `ssl=on`,
  `hostssl ... scram-sha-256`, `hostnossl ... reject`, mode-0600 `PGPASSFILE`,
  `verify-full`). pgrust exposed all required catalogs (`pg_subscription` 8
  columns incl. char `substream`, `pg_stat_subscription(pid,subname,relid)`,
  `pg_stat_activity.xact_start`) and supported `ALTER SUBSCRIPTION ...
  DISABLE`/`DROP SUBSCRIPTION` with publisher-slot auto-drop; no real script
  bug exposed. Existing `apply_replication_plan.sh --wait-sync-timeout 90
  --require-worker-healthy --max-lag-bytes 104857600` PASS (synced
  waited_ms=264 worker=active rows=3, streamed row 4, idempotent apply rerun
  skipped=3). Cleanup check/dry-run PASS no mutation/secret; fail-closed
  negatives (no `--confirm-cutover`, active pgrust subscription worker,
  active publisher slot, bounded `--wait-timeout 1` elapsed 1s, wrong CA,
  wrong password, `sslmode=disable`, source wrong CA) all exit 1 FAIL reports
  mode 0600 no mutation/termination. Simulated cutover (publisher writes
  frozen read-only + pgrust `ALTER SUBSCRIPTION ... DISABLE`, worker pids=0,
  publisher slot inactive) then `--mode all --apply --confirm-cutover
  --wait-timeout 30` PASS: subscription dropped, DROP auto-dropped publisher
  slot rechecked/skipped, 2 plan slots dropped, target subscriptions=0,
  publisher slots=0, target rows=4 retained, report PASS. Idempotent rerun
  PASS dropped=0 skipped=4. Secret sweep clean. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w240-pgrust-target-cleanup/`.
  Offline `test_cleanup_replication_plan.sh` **136 passed, 0 failed** host+
  container (2 new regression cases: PG18/pgrust `substream` char `'p'`;
  disabled post-cutover pgrust target auto-drop + TLS env/argv both sides);
  `bash -n`/`shellcheck`, doc-paths/script-lint/security-ratchet clean;
  `verify-all.sh` wired (main integration): suite in `script-dry-runs` (original worker note:
  worktree).
- **Remaining:** single-container loopback small fixture only; explicit
  operator `--confirm-cutover` guard required (tool cannot verify promotion/
  cutover); no auto resync/new subscriptions, publication/target-side slot/WAL
  retention/archive/old data-dir cleanup or backend termination; pgrust beta;
  no multi-host/DNS/production cutover/large scale/x86_64/hosted CI; W199
  bundled pgrust `psql` lacks client TLS so official PG18 `psql` used over TLS;
  DROP SUBSCRIPTION relies on target catalog conninfo reaching old publisher
  for auto slot drop (source slot phase rechecks/skips).

## W232 update (2026-12-28): pgrust 0.4 TLS/SCRAM target/source follow-ups

- **Closed (live loopback + offline tests; no script behavior changes):**
  W228 follow-ups are closed for small fixtures. (1) `apply_replication_plan.sh`
  targeted a pgrust 0.4 TLS/SCRAM target (port 55812, `ssl=on`, `hostssl ...
  scram-sha-256`, `hostnossl ... reject`, SCRAM role, `verify-full` +
  `PGPASSFILE`) and its subscription/outbound apply worker connected over
  TLSv1.3 + SCRAM to a native PG18.7 TLS/SCRAM publisher: 2 slots + 1
  subscription applied/synced with wait/health/lag (`waited_ms=297
  lag_bytes=0`), streamed row 4, idempotent rerun skipped=3, publisher
  walsender `appdb|w232_sub|true|TLSv1.3|app_owner`, 6 wrong-CA/wrong-password/
  `sslmode=disable` negatives rc=1 with no mutation, publisher log SCRAM=8/
  TLS=8, pgrust target log bad-CA=2/wrong-password=3/no-encryption=3, secret
  sweep PASS (public server logs password-redacted; raw logs can contain
  failed CREATE SUBSCRIPTION conninfo under default
  `log_min_error_statement=error`). Official PG18 `psql` is the TLS target
  client; the W199 bundled pgrust `psql` predates W183 client TLS. (2) pgrust
  0.4 TLS/SCRAM source (`hostssl replication`/`hostssl all`, SCRAM
  `migrator`/`repl`, encrypted `archive_command`) validated encrypted
  basebackup 32,778,272 B (local 0600/offsite immutable 0444, W226 v2 HMAC
  manifests, local+offsite verify with inherited TLS env, wrong-passphrase MAC
  refusal, 3 TLS basebackup negatives rc=1 no publish), encrypted WAL archive
  27 entries (4 segments + 1 `.backup` + 22 `.pgrc`, W226 v2 MAC local/offsite
  verify + wrong-passphrase refusal), and gated `pitr_encrypted_cadence.sh
  --mode pgrust --experimental-pgrust-pitr`: no-gate rc3, verify-only PASS,
  T1/T2 PASS (markers, items=20, events 4000/5000 checksum match, timeline 2,
  pgrust target + `pg_checksums --check`, RTO 3s), inherited TLS env, reports/
  history 0600 `experimental=true`/`production_supported=false`/
  `source_flavor=pgrust`, immutable offsite restore fallback +
  `pg_verifybackup`, secret sweep. Offline tests: `test_apply_replication_plan.sh`
  **151**, `test_basebackup_crypt.sh` **278**, `test_pitr_encrypted_cadence.sh`
  **304**, `test_wal_archive_crypt.sh` 146; bash -n/shellcheck/doc-paths/
  script-lint/security-ratchet PASS. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w232-pgrust-tls-followup/`;
  docs `upgrade.md`, `backup-restore-pitr.md`, `upgrade-live-results.md`,
  `pitr-pgrust-live-results.md`, `{GOALS,README,verification-gaps}.md`.
- **Still open:** single-container loopback (`--network none`) small fixtures
  only; temporary migration/cutover targets and encrypted PITR restore target
  remain private 0700 Unix-socket trust auth (no target TLS listener);
  pgrust remains beta and gated pgrust-source encrypted PITR is
  `experimental=true`/`production_supported=false` (native PG18 remains the
  production PITR path); no multi-host network/DNS/service switch/cutover
  certification/large scale/x86_64/hosted CI/external PKI/CRL/mTLS/cert
  rotation; passphrase-only AES-256-CBC/PBKDF2 + W226 encrypt-then-MAC
  HMAC-SHA256 (no AEAD/GCM, separate KMS/HSM MAC key or automatic rotation);
  local 0444/append-only offsite is not cloud WORM/remote transport; timer not
  fired; promoted-target `--wal-dir` checksum binding open.

## W234 live Prometheus scrape, PromQL + Grafana validation (2026-12-28)

Closed (live small single-host): the W229 monitoring stack was run live on one
local arm64 Docker host with the fresh W231 pgrust artifact (`postgres`
SHA-256 `d92fb1bb...`) in a disposable private bridge: real
`postgres_exporter` 0.21.1 using repo `deploy/monitoring/postgres_exporter.yml`
emitted `pg_up 1`, load-error 0, all 26 `pgrust_memory_pool_*` names / 48
series with nonzero claimed/warm/in-use/resident values, and the 8 present
alert-contract SQL metrics; real Prometheus 3.17.0 scraped `pgrust`+`node`
targets, loaded all 39 repo alert rules (names match YAML, 0 firing healthy
baseline, Alertmanager active); all 105 dashboard target expressions (101
metric tokens) and 39 alert expressions passed Prometheus API instant/range
validation with 0 parse/type errors (41 dashboard targets non-empty; 64
legitimately empty without aux mTLS/watcher/standby/systemd/TLS-report
fixtures); freshly pulled Grafana 13.4.1 provisioned Prometheus datasource +
`pgrust-overview` (64 panels, 105 targets exact match repo) and 7/7 live
`/api/ds/query` queries returned data; image render SKIP (no renderer plugin).
No code/monitoring defect found; offline gates dashboard self-test 10/0,
validator PASS, unittest 16, memory-views 89, drill 13/13, doc-paths/
script-lint/security-ratchet PASS. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w234-live-prometheus-metrics/`.
Remaining gaps: single local arm64 Docker host/one server instance; no
Grafana image render/screenshot/browser UI (API/datasource query only); no
Alertmanager notification delivery retest; node_exporter container has no
systemd and only container mountpoints; aux/watcher/standby fixtures not
deployed; optional view still requires superuser apply; pool gauges
diagnostic only (no alert rule); no multi-host/clean-host/x86_64/hosted CI;
exporter default `wal` collector `pg_ls_waldir` permission denial and
promtool naming-style lints remain open (pre-existing/unrelated);
observability only — ≤1 MB/conn target still unmet (~1.08–1.26 MB/conn
W123/W128), no per-connection live/stack reduction; `memctx` stack high-water
and broker `thread_stacks`/`allocator_retained` gaps remain.

## W236 update (2026-12-28): local encrypted basebackup/WAL retention pruning

- **Closed (code + offline + live small fixture):** new
  `scripts/ops/prune_backup_stores.sh` safely prunes local mutable
  `basebackup_crypt.sh` encrypted basebackup stores (manifest v2/v3) and
  `wal_archive_crypt.sh` encrypted WAL archives (manifest v2/v3). Default
  without `--apply` and `--check`/`--dry-run` are report-only (no store
  mutation, no DB connection, no passphrase/MAC key); `--apply` requires
  `--confirm-retention`. Full preflight validates every local manifest
  schema/field, regular non-symlink entries, label/manifest consistency and
  ciphertext SHA-256/byte size before any mutation. Basebackup policy:
  `--keep-last N` (default 1; newest always kept), `--max-age-seconds S`,
  repeatable `--protect-label LABEL`/`--protect-labels FILE`. WAL policy:
  requires `--basebackup-dir` (WAL-only prune refused); boundary =
  `min(oldest retained basebackup recorded_at_utc - --wal-safety-margin-seconds
  (default 3600), --wal-protect-since-time)`; keep WAL entries with
  `received_at_utc >= boundary`, all timeline `*.history`, newest `*.backup`,
  and `*.pgrc` whose 24-hex prefix names a kept segment; refuse to prune all
  WAL entries. Apply quarantines selected basebackup label dirs and WAL
  objects by atomic rename under the same store root, atomically rewrites the
  WAL manifest with kept records, then deletes quarantine (pre-commit failures
  roll back; leftover `.prune-quarantine.*` fails closed). Immutable/offsite
  stores (`immutable-manifest.tsv`, mode-0444/read-only files, `--offsite-dir`,
  `--offsite-prune`/`--offsite-immutable`) are explicitly refused and never
  modified; cloud WORM/remote/object-store lifecycle retention remains
  operator-managed. `--report-json FILE` writes atomic mode-0600 schema
  `pgrust-backup-store-prune-report-v1` (no secrets; must be outside stores).
- **Tests/live:** offline `test_prune_backup_stores.sh` **121 passed, 0
  failed** (host macOS + disposable Linux container; `bash -n`/shellcheck
  clean), covering help/usage, destructive guard, dry-run no writes, report
  mode/atomic/schema, keep-last/max-age/protect labels, WAL restore-window
  boundary + safety margin/protect-since/.history/latest .backup/.pgrc,
  apply/quarantine cleanup + idempotent rerun, malformed/schema/MAC-field/
  symlink/read-only/immutable/sha+byte mismatch fail-closed no mutation,
  offsite/WAL-only refusal, leftover quarantine. Disposable arm64
  `postgres:18 --network none --user postgres` live (PostgreSQL 18.7,
  OpenSSL 3.5.10, Perl 5.40.1): real archive_command encrypted WAL archive
  with immutable offsite companion (10 entries), 3 real encrypted basebackups
  (b1 also immutable 0444 offsite + manifest), dry-run plan keep b2/b3 +
  6 WAL/prune 4 old WAL; apply pruned b1 + 4 WAL (manifest rewritten to 6
  entries, no quarantine/temp leftovers); retained basebackup verify (MAC)
  PASS, local + immutable offsite WAL verify PASS (offsite hash unchanged),
  restore retained b2 + PITR through `wal_archive_crypt.sh fetch` from pruned
  archive promoted timeline 2 with all markers, explicit kept-WAL fetch +
  plaintext hash PASS, secret sweep PASS; tampered basebackup object/manifest,
  tampered WAL object/manifest, immutable offsite apply refusals,
  `--offsite-dir`, WAL-only all failed closed with no mutation. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w236-backup-retention/`;
  docs `docs/runbooks/backup-restore-pitr.md` §3.4/§5.1.4/§5.5/§9,
  `README.md`, `docs/production/{GOALS,README,verification-gaps}.md`.
  `verify-all.sh` not edited (main agent wires test into `script-dry-runs`).
- **Remaining:** local mutable stores only; no cloud WORM/object-store
  lifecycle/remote transport; no automatic periodic schedule/timer firing; no
  MAC-HMAC recomputation without passphrase/MAC key (structural + ciphertext
  integrity only; run `basebackup_crypt.sh verify` / `wal_archive_crypt.sh
  verify` with keys separately); no logical dump pruning (backup_logical.sh);
  no immutable offsite retention/deletion; single-host arm64 live fixture
  small scale only; no x86_64/hosted CI; prior gaps unchanged.

## W235 update (2026-12-28): real systemd PID1 encrypted PITR timer live-fire

- **Closed (live container/systemd fire + offline tests):** fixed a noexec-`/tmp` `restore_command` bug (`pitr_encrypted_cadence.sh` now invokes `restore_wal.sh` via `/bin/sh`; `test_pitr_encrypted_cadence.sh` 325/325) and fired the installed repo service/timer under real systemd 257 PID1 in a disposable privileged arm64 `postgres:18` container (native PG18.7 fixture with encrypted WAL/basebackup + local immutable 0444 offsites, ephemeral passphrase never logged; container-only rapid-fire timer drop-in, static `OnCalendar=*-*-* 04:10:00`/`Persistent=true` unchanged): timer-triggered PASS #1 (report/history 0600, full drill, timeline 2, RTO 1s/recovery 1s, age 11s/RPO 3s) + auto rerun PASS #2 + manual start PASS #3; wrong-passphrase and corrupt-basebackup timer runs failed closed exit 1 with FAIL report/history, timer stayed active/rescheduled (auto retry #5), no fixture mutation/secret leak; gated pgrust-source env (`--mode pgrust --experimental-pgrust-pitr --pgrust-bin ...`, W199 pgrust 0.4, 22 `.pgrc` parts, events=4000) also fired PASS #1/#2 (`experimental=true`, `production_supported=false`, RTO 4s/recovery 2s); evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w235-systemd-pitr-timer/`; limits: disposable privileged container/systemd not real host/VM, rapid-fire drop-in only in container, single-host arm64, no x86_64/hosted CI; passphrase-only AES-CBC/PBKDF2+W226 MAC no AEAD/KMS/cloud WORM; pgrust beta/gated experimental `production_supported=false`, native PG18 remains production.
- **Still open:** real host/VM boot and non-privileged systemd/AppArmor/SELinux systemd host; true default daily `OnCalendar=*-*-* 04:10:00`/`Persistent=true` missed-run firing (rapid-fire drop-in used in container only); multi-host/x86_64/hosted CI/large-scale RTO-RPO SLA; passphrase-only AES-256-CBC/PBKDF2 + W226 encrypt-then-MAC HMAC-SHA256 (no AEAD/GCM, built-in external KMS/HSM or automatic rotation), local 0444/append-only offsites (not cloud WORM/remote transport), reports/history local files; gated pgrust mode beta/experimental `production_supported=false` and promoted-target `--wal-dir` checksum binding.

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

## W238 update (2026-12-28): scheduled encrypted backup/WAL prune systemd timer

- **Closed (units/wrapper/offline tests + live container/systemd fire):** added
  hardened `deploy/backup/pgrust-backup-prune.service` + `.timer` (weekly
  `OnCalendar=Sun *-*-* 05:15:00`, `RandomizedDelaySec=15m`,
  `Persistent=true`, `User/Group=postgres`, `ProtectSystem=strict`,
  `PrivateTmp`/`PrivateDevices`/`NoNewPrivileges`, empty caps,
  `RestrictAddressFamilies=AF_UNIX`, `ReadWritePaths` only local mutable
  basebackup/WAL store dirs + report dir, `TimeoutStartSec=2h`) and
  `scripts/ops/prune_backup_stores_systemd.sh` wrapper:
  validates non-secret `PRUNE_*` env knobs (`PRUNE_BASEBACKUP_DIR`,
  `PRUNE_WAL_ARCHIVE_DIR`, `PRUNE_KEEP_LAST`, `PRUNE_MAX_AGE_SECONDS`,
  `PRUNE_WAL_SAFETY_MARGIN_SECONDS`, `PRUNE_PROTECT_LABEL(S)`,
  `PRUNE_REPORT_JSON`; base/keep/report required, WAL dir optional
  empty=basebackup-only; no eval/shell splitting/secrets;
  `PRUNE_EXTRA_ARGS`/`PRUNE_NOW_EPOCH`/`PRUNE_*OFFSITE*` fail closed) and
  executes W236 `prune_backup_stores.sh` with fixed
  `--apply --confirm-retention`. Failure policy: wrapper config errors exit 2,
  prune validation/tamper/immutable errors exit 1 (`ActiveState=failed`,
  timer stays `active/waiting`, no mutation; optional mode-0600 error report).
  Offline `scripts/ops/test_prune_backup_systemd_units.sh` **206 passed** host
  / **205 passed** container (no shellcheck), W236 suite still 121;
  `bash -n`/shellcheck clean. Live-fire in disposable privileged arm64
  `postgres:18` real systemd 257 PID1 container (`is-system-running=running`,
  0 failed units, repo units verbatim, env example with only container fixture
  retention policy overrides keep 2/max-age 0/margin 5, container-only
  rapid-fire timer drop-in): timer-triggered unset `PRUNE_BASEBACKUP_DIR`
  (rc2), invalid `PRUNE_KEEP_LAST=abc` (rc2), and immutable offsite basebackup
  target (rc1, mode-0600 `status=error` report) all failed closed with timer
  active/waiting and unchanged local+offsite hashes; valid timer pass #1
  pruned b1 + 4 old WAL entries (report 0600 applied, no quarantine/temp
  leftovers), automatic rerun #2 idempotent `pruned=0`; retained b2/b3 verify
  PASS, local+immutable offsite WAL verify PASS, offsite hashes unchanged,
  restore b2 + encrypted-WAL PITR via pruned archive timeline 2 all 4 markers
  PASS, kept-WAL fetch/plaintext SHA PASS, secret sweep PASS (host evidence +
  journal 0 matches). Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w238-systemd-prune-timer/`.
  Docs `docs/runbooks/backup-restore-pitr.md` §3.4/§5.1.4/§5.5/§9,
  `deploy/backup/pgrust-backup.env.example`, `README.md`,
  `docs/production/{README,GOALS,verification-gaps}.md`. `verify-all.sh` not
  edited (main agent wires new test into script-dry-runs).
- **Still open:** disposable privileged container/systemd 257 only, not real
  host/VM boot or non-privileged systemd/AppArmor/SELinux host; rapid-fire
  timer drop-in only in container (no real weekly wall-clock wait); local
  mutable stores only (no cloud WORM/remote transport/immutable offsite
  retention/automatic key rotation); MAC HMAC verification still requires
  separate verify tools with operator key; single-host arm64 small fixture;
  no x86_64/hosted CI/multi-host.

## W241 update (2026-12-28): independent MAC/KMS hook with pgrust 0.4 TLS/SCRAM source and gated PITR

- **Closed (live loopback + offline regression tests; no script bug exposed):**
  integration validation of W230 independent MAC key/KMS hook + W226 auth +
  W228/W232 TLS/SCRAM + W227 gated pgrust PITR in a disposable arm64
  `postgres:18 --network none --user postgres` container (official PG18.7,
  OpenSSL 3.5.10, W199 pgrust 0.4-beta artifact). pgrust 0.4 TLS/SCRAM source
  (`ssl=on`, `hostssl replication`/`hostssl all` `scram-sha-256`, `hostnossl
  reject`, SCRAM roles, by-reference columnar settings) with random 64-byte raw
  independent MAC key file (0600, `--mac-key-id w241-independent-mac-1`) and
  KMS MAC-unwrap hook (envelope stdin, `MAC_KEY_ID` env, key bytes only on
  stdout/private temp) produced encrypted basebackup 32,778,272 B (local 0600/
  offsite immutable 0444, `pgrust-basebackup-manifest-v3` 15 fields + immutable
  v3 12 fields) and 27 encrypted WAL entries at quiescence / 30 final (6
  segments + 2 `.backup` + 22 `.pgrc` 95,450 B after the KMS basebackup leg,
  WAL v3 14 fields + immutable v3 12 fields); local/offsite/
  immutable verify, restore, fetch and offsite fallback PASS via CLI and
  `BASEBACKUP_MAC_*`/`PITR_ENCRYPTED_MAC_*` env; KMS hook basebackup backup/
  verify/restore and cadence verify-only (`mac_kms_hook=true`) PASS. Gated
  `pitr_encrypted_cadence.sh --mode pgrust --experimental-pgrust-pitr` no-gate
  rc3 + verify-only PASS + T1/T2 PASS with source TLS env inherited (markers
  2/3, items=20, events 4000/5000 checksums match, timeline 2, pgrust target +
  stopped `pg_checksums --check`, RTO 3s/recovery 2s T1 + 4s/3s T2;
  reports/history 0600
  `encryption.mac_key_source=independent`/`mac_key_id`/`authenticated=true`/
  `mac_alg=hmac-sha256`/`pgrc_archive_parts=22`, `experimental=true`/
  `production_supported=false`, history MAC fields). 58 fail-closed negatives:
  missing/wrong/short/0644/loose MAC key, tampered `mac_key_source`/
  `mac_key_id`/metadata/ciphertext/v3 header/v3 immutable manifest, wrong
  CA/password/`sslmode=disable` backup no publish, wrong passphrase
  restore/fetch/full cadence drill, KMS hook exit-1/short output, cadence
  wrong/missing key and tamper, no target/partial publish, no workdir left;
  secret sweep clean (MAC key/passphrase never argv/logs/reports; public server
  log password-redacted). Offline regression tests added:
  `test_basebackup_crypt.sh` **317** (was 308), `test_wal_archive_crypt.sh`
  **182** (was 175), `test_pitr_encrypted_cadence.sh` **341** (was 325) covering
  independent-MAC env propagation, verify-only no-decrypt observation, restore/
  fetch wrong passphrase fail-closed target absent, tampered v3 immutable
  manifest cross-check preserving 0444, and cadence env verify-only/full-drill
  restore/fetch MAC arg propagation; bash -n/shellcheck/doc-paths/script-lint/
  security-ratchet PASS. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w241-independent-mac-tls-pgrust/`;
  docs `runbooks/backup-restore-pitr.md`, `production/pitr-pgrust-live-results.md`,
  `production/{GOALS,README,verification-gaps}.md`, root `README.md`.
- **Still open / honest limits:** small-scale arm64 single-container loopback
  experimental gated pgrust (`production_supported=false`; pgrust beta; native
  PG18 remains the production PITR path); passphrase-only AES-256-CBC/PBKDF2 +
  W230 independent MAC/KMS operator hook (no AEAD/GCM, no built-in external
  KMS/HSM/cloud client, no cloud WORM, no automatic rotation); temporary
  restore target private Unix-socket trust auth; independent-MAC verify/
  verify-only authenticates ciphertext with independent key and does not
  decrypt, so wrong passphrase is not detected by verify-only and fails closed
  at restore/fetch/full drill; no multi-host/DNS/x86_64/hosted CI/scale
  RTO-RPO SLA; no promoted-target `--wal-dir` checksum binding; timer not
  fired.

## W243 update (2026-12-29): offsite/WORM provider contract, manager, local reference + fake stub provider

- **Closed (contract + manager + local reference/fake stub providers + offline
  tests + live disposable container):** added
  `docs/production/offsite-worm-provider-contract.md`,
  `scripts/ops/offsite_worm.sh`, `scripts/ops/offsite_worm_local_provider.sh`,
  `scripts/ops/test_offsite_worm_fixture_provider.sh`,
  `scripts/ops/offsite_worm_lib.sh`, `scripts/ops/offsite_worm_json.pl`,
  `scripts/ops/test_offsite_worm.sh`, and docs
  (`docs/runbooks/backup-restore-pitr.md` §3.4, root `README.md`,
  `docs/production/{README,GOALS,verification-gaps}.md`). Provider contract v1
  fixes `<provider-cmd> <subcommand> --config FILE` CLI, exact result schema
  `pgrust-offsite-worm-provider-result-v1`, config/credential handling
  (mode-0600 non-symlink config, non-secret settings + credential refs/env
  chains never argv/logs/stdout), `--provider-command PATH` or explicit
  `--provider-command-arg` argv list without eval, timeout/bounded output,
  write-once/idempotent/conflict/version/retention proof rules, journal/report/
  status schemas, and revocation/delete/rotation boundaries. Manager validates
  W203/W210/W214/W230 immutable offsite directories (immutable manifest v2/v3
  for logical/WAL/basebackup + objects/sidecars/companions, no symlinks/unsafe/
  extra/write bits), defaults ship to dry-run, applies sorted recursive keys,
  validates proof fields/retention (300s tolerance), appends fsynced mode-0600
  JSONL journal preserving lines, writes atomic mode-0600 reports, fails closed
  on partial/conflicting/malformed/tampered results; verify is read-only
  stat+get+sha/bytes/private temp cleanup/proof; `--require-worm` rejects local
  0444/non-WORM/expired/short proofs. Local reference always reports
  `worm_proven=false`/`mode:none`/`retain:null`; fake WORM fixture is a local
  test stub only. Offline `test_offsite_worm.sh` **300 passed** host + container
  (bash -n/shellcheck clean), covering dry-run no calls/writes, source/config/
  command/journal/report security, local provider contract, fake WORM
  COMPLIANCE/GOVERNANCE/require-worm/idempotent/conflict/partial-failure/expired/
  short/false-proof/mode-none/null-retention/malformed/extra-stdout/missing-field/
  nonzero/corrupt-get/secret-stderr/argv/timeout and verify negatives. Live
  disposable arm64 `postgres:18 --network none --user postgres` (PG18.7/OpenSSL
  3.5.10/Perl 5.40.1) generated real W203/W210/W214/W230 encrypted immutable
  offsites (basebackup 24,606,752 B v3, WAL 5 objects incl `.backup`, logical
  1,616 B, independent MAC key `w243-live-mac-1`), native offsite verify PASS,
  dry-run no writes, local-reference ship/verify PASS (`worm_proven=false`
  warning), **local fake/stub WORM** COMPLIANCE+30d ship/verify PASS with
  `--require-worm`, tampered/missing/mode_none/expired/short/false_proof/
  malformed/overwrite-conflict/partial-failure negatives fail closed (remote
  unchanged, partial journal run FAIL), modes 0600 and secret sweep PASS
  (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w243-offsite-worm-contract/`).
- **Still open / honest limits:** only contract + local reference provider +
  local fake/stub WORM fixture; no real AWS S3 Object Lock provider adapter
  code merged here (W244), no owner cloud credentials, no live cloud/S3 run,
  no cloud WORM certification; backup generators still have no remote transport
  (manager operates on local immutable offsite spool); no deletes/retention
  expiry/legal-hold automation/automatic re-upload/rotation; no `verify-all.sh`
  edit or new test wiring in W243 (standalone `test_offsite_worm.sh`); prior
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

## W244 update (2026-12-28): AWS S3 Object Lock WORM provider adapter (fake aws only)

- **Delivered:** `scripts/ops/offsite_worm_s3_provider.sh` reference provider
  (`put`/`stat`/`get`/`list`; result schema
  `pgrust-offsite-worm-provider-result-v1`; provider `aws-s3-object-lock`),
  `scripts/ops/fixtures/fake_aws_s3api.pl`, and
  `scripts/ops/test_offsite_worm_s3_provider.sh` **272 passed, 0 failed** on
  macOS host and disposable arm64 `postgres:18 --network none --user postgres`
  (`bash -n`/`shellcheck`/`perl -c` clean). Config is owner-only mode-0600
  non-symlink JSON or key=value (bucket/retention_days required; optional
  prefix/region/endpoint_url/object_lock_mode/kms_key_id/aws_cli/
  storage_class; unknown/duplicate/traversal/bad mode/bad values rejected);
  runtime uses bash 3.2+ and Perl core JSON::PP/Time::Local/IO::Handle because
  official `postgres:18` lacks python3/jq/aws. Credentials come only from the
  inherited `aws` chain; canary env values never appear in stdout/stderr/
  argv/config/store. `put` verifies local regular non-symlink file SHA-256/
  bytes before AWS, checks `head-object` first (identical bytes/metadata/mode
  + adequate future retention -> `exists` no write; differing/expired/shorter/
  mode mismatch -> fail closed no overwrite), conditionally creates with
  `--if-none-match '*'`, Object Lock mode/retain-until,
  `--checksum-algorithm SHA256`, `pgrust-sha256`/`pgrust-bytes`/
  `pgrust-schema` metadata, optional SSE-KMS/storage class, and verifies
  `head-object` proof (`worm_proven:true` only with mode/VersionId/future
  requested retention/ContentLength/sha+bytes; bucket/missing lock proof fails
  closed). `stat` reports present actual proof; `get` pins VersionId, private
  0600 temp in output parent, verifies expected sha/bytes + metadata, fsync +
  no-overwrite hardlink (`present`, diff/symlink refused, temp
  cleanup); `list` list-objects-v2 bounded pagination (100 pages; repeated/
  missing tokens fail). Docs `docs/production/offsite-worm-s3-provider.md`,
  `docs/runbooks/backup-restore-pitr.md`, root `README.md`,
  `docs/production/{GOALS,README,verification-gaps}.md`.
- **Live stub only:** disposable arm64 `postgres:18 --network none --user
  postgres` (PG18.7, OpenSSL 3.5.10, Perl 5.40) fake AWS store + real
  131104-byte OpenSSL AES-256-CBC/PBKDF2 encrypted artifact: put/idempotent
  exists/stat worm_proven true/get downloaded+decrypted plaintext match/
  repeat get exists/list+pagination; overwrite differing, missing-lock put +
  unlocked stat false, expired stat false, expected mismatch no publish,
  differing target unchanged, missing object nonzero all blocked; secret
  sweep clean. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w244-offsite-s3-provider/`.
- **Still open / honest limits:** **no real AWS S3/Object Lock bucket, IAM,
  KMS, endpoint, network, or cloud WORM validation** — only fake `aws` CLI/
  local store was exercised; operator must run the real-bucket drill in
  `docs/production/offsite-worm-s3-provider.md` before claiming cloud WORM.
  No W243 manager live integration yet (`verify-all.sh`/workflows untouched;
  main wires the offline test into `script-dry-runs`); no credential
  provisioning/rotation/CRL, no bucket/Object Lock creation, no lifecycle/
  deletion/retention monitoring, no multipart upload (single 5 GiB PUT limit),
  no retry/backoff or non-atomic conditional fallback, no clock override (NTP
  and 60s retention tolerance), no SSE-C/DSSE-KMS/legal hold/ACL/tagging/
  replication checks, `list` does not fetch per-object head proof (head-only
  fields null/false), single local arm64 stub container only.

## W242 update (2026-12-29): KMS/HSM keyring rotation lifecycle

- **Closed (tooling + offline tests + live validation):** added
  `scripts/ops/backup_keyring.sh` and `scripts/ops/test_backup_keyring.sh`
  (**145 passed, 0 failed**; `bash -n`/shellcheck clean) for manual
  KMS/HSM keyring/key-epoch rotation across encrypted logical, WAL archive and
  basebackup stores. Contract: non-secret references-only owner-only `0600`
  TSV keyring `pgrust-backup-keyring-v1` (fields `key_id role provider_type
  file wrap_command unwrap_command envelope_file status created_at_utc
  retire_after_utc notes`; roles `encryption-passphrase`/`kms-envelope`/
  `mac-key`/`mac-kms`; statuses `active`/`retiring`/`retired`; file refs
  non-symlink owner-only no traversal, command refs non-empty, optional
  mac-kms envelope; rejects secret-looking fields/duplicates/loose refs;
  commands never executed by `check`/`status`/dry-run; multiple encryption+MAC
  keys supported). Subcommands: `check`; read-only `status` (artifact
  classification by type/encryption/format/recorded key ids/source, unknown/
  retired refs, active/retiring key counts, immutable/offsite counts, atomic
  0600 `pgrust-backup-keyring-status-v1` no secrets); fail-closed `verify-all`
  (tries active/retiring passphrase entries for unrecorded v2 keys, exact
  `kms_key_id`/`mac_key_id` match, invokes `basebackup_crypt.sh verify` per
  label, `wal_archive_crypt.sh verify` per archive, `backup_logical.sh
  --offsite-verify-immutable` where uniform plus read-only local logical
  verification; read-only decrypt-to-`/dev/null` key checks; rejects
  missing/unknown/retired/wrong-role/ambiguous/tampered/v2-v3 mismatch/mixed
  WAL MAC configs/malformed immutable manifests/modes/accounting; atomic 0600
  `pgrust-backup-keyring-verify-v1` per-artifact `key_used`/`mac_key_used`);
  batch local logical `kms-envelope` `rekey-logical` via
  `rekey_backup_envelope.sh` (dry-run default no commands/no mutations,
  `--apply --confirm-rotation`, keyring KMS old-unwrap/new-wrap + optional
  independent MAC file/KMS-hook rotation, immutable/offsite refused,
  already-new idempotent, ciphertext/.sha256 unchanged, post-verify + atomic
  batch `.meta` rollback on failure, `pgrust-backup-keyring-rekey-v1`); safe
  `retire` (requires stores, verifies all artifacts, refuses if any artifact
  refs/needs/verifies/decrypts with key or any verification fails, dry-run
  default plan, `--apply --confirm-retire` atomically rewrites keyring status
  to `retired` mode 0600 fsync preserving comments/order, never deletes key
  files/commands, idempotent already-retired, `pgrust-backup-keyring-retire-v1`).
  Docs: new `docs/production/kms-hsm-key-rotation.md` (schema, lifecycle,
  dual-key manual epochs, retire checklist, operator hook contract, rotation
  interval/audit/tamper caveats) and updates to
  `docs/runbooks/backup-restore-pitr.md`, `{GOALS,README,verification-gaps}.md`,
  root `README.md`.
- **Live validation:** one disposable arm64 `postgres:18 --network none --user
  postgres` container (PG18.7, OpenSSL 3.5.10, Perl 5.40.1 with core JSON::PP,
  no python3; worktree `scripts/ops` read-only; container removed). Real
  encrypted logical `kms-envelope` (stub KMS wrap/unwrap), real WAL archive via
  PostgreSQL `archive_command` and real basebackup produced epoch1 artifacts
  with passphrase/independent MAC `mac-1` (W230 v3 manifests, local immutable
  offsites incl. logical 0444); keyring rotated to epoch2 active
  (`pass-2`/`kms-2`/`mac-2`/`mac-hook-2`) with epoch1 retiring; new epoch2
  logical/basebackup/WAL+immutable offsite created under new keys (mixed
  basebackup labels in one store, separate WAL epoch archive dir, KMS/MAC hook
  commands). `status` mixed 0 unknown/retired refs; `rekey-logical` dry-run
  PLANNED no commands/mutation, apply PASS `kms-1->kms-2` + `mac-1->mac-2`
  (ciphertext/.sha256 unchanged, wrapped_dek replaced, meta 0600), idempotent
  `already_new` PASS, immutable logical offsite rekey refused (0444/hashes
  unchanged); `verify-all` mixed epochs **21/21 artifacts verified PASS**
  (old/new keys correctly attributed, immutable offsite base/WAL/logical
  validated, per-artifact JSON mode 0600 JSON::PP-valid); `retire` refused for
  `kms-1`/`pass-1`/`mac-1` refs (keyring hash unchanged), separate safe-retire
  fixture plan+apply PASS (keyring mode 0600, `kms-1` retired, key file
  retained, retired-key verify-all fail closed); wrong/missing key verify-all
  FAIL reports mode 0600 verified=false; 7 fail-closed negatives; secret sweep
  PASS over evidence/work; sanitized keyring sample mode 0600. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w242-keyring-rotation/`.
- **Still open / honest limits:** manual operator-managed keyring/rotation
  (no automatic scheduler/timer, no `retire_after_utc` expiry enforcement, no
  automatic rewrap-on-write); no built-in external KMS/HSM/cloud client
  (operator hook commands/key files only; hook correctness/key custody/dual
  control/audit remain operator responsibility; keyring file integrity is
  OS-permission based and not authenticated/HSM-backed); encryption remains
  AES-256-CBC/PBKDF2-HMAC-SHA256 (200000) + W226/W230 encrypt-then-MAC
  HMAC-SHA256 (no AEAD/GCM); immutable/offsite WORM artifacts cannot be
  rekeyed in place (forward epoch rotation; retain old keys until retention
  expires); basebackup/WAL remain passphrase-based and need separate WAL epoch
  directories per MAC key id; no cloud WORM/object-lock/remote transport or
  real HSM validation; single arm64 small-fixture container run, no x86_64/
  hosted CI; prior W203/W210/W214/W226/W230/W236/W241 gaps unchanged.

## W245 update (2026-12-29): real 3-VPS multi-host HA/fencing/rejoin lab

- Extended HA evidence beyond single Docker host to three dedicated KVM x86_64
  VPS (Ubuntu 22.04/24.04) using a fresh locally cross-built x86_64 artifact
  from main `2e28f540c6` (`postgres` SHA-256 `826de9ed...`, dist
  `main_main/full`), official PG18.7 client tools, TLSv1.3 + SCRAM, dedicated
  unprivileged `pgrustlab`, peer-restricted high ports 56432/56440. VPS1 =
  pgrust primary + witness1, VPS2 = synchronous pgrust standby + witness2,
  VPS3 = coordinator/client + witness3.
- Live PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w245-vps-multihost/evidence/`):
  sync `vps2|streaming|quorum|1` + acked rows 900/901 md5
  `aadcda34a1d70607ee6d582eab6c26a4`; real iptables high-port partition of
  VPS1 -> coordinator SQL timeout, W1 unavailable, W2+W3 epoch2 2/3; local-only
  902 committed, sync 903 timed out rc124 row absent; negative unreachable
  fence hook rc255 => FENCE_UNCONFIRMED with standby recovery=true/timeline 1;
  real remote SSH process fence `FENCE_CONFIRMED` then `pg_promote` VPS2
  (post-promotion checkpoint timeline 2), acked rows preserved/RPO 0, TLS/SCRAM
  client retry row 904 (57.23 s operator-in-loop observation); partition
  restore + witness epoch2 3/3 + stale epoch1 refused 3/3; NO_MAJORITY with
  W2/W3 stopped (W1 grants 1/3, majority false); VPS1 rebuilt via official
  PG18 `pg_basebackup` TLS/SCRAM as timeline-2 standby with new sync
  `ANY 1 (vps1)` and rows 905/906 matching checksum
  `b1c06468bf313b01fd07b4162bd5da41`; offline stopped `pg_checksums --check`
  on both nodes 954 files / 2882 blocks / 0 bad.
- **Remaining gaps:** simplified Perl witness quorum (`quorum_witness.pl`, no
  Raft/Paxos/Byzantine consensus), remote SSH process-kill fencing (not
  STONITH/hardware/cloud fence), management SSH port 22 not partitioned, small
  deterministic fixture, no high-load/24-72h HA soak, no multi-region/latency/
  DNS/service switch/p99/RTO-RPO SLA, no real power loss/VM reset, no hosted
  CI; temporary VPS firewall rules/witnesses/data/copied SSH key removed after
  run; pgrust HA remains `production_supported=false`, native PG18 remains
  source of truth.

## W247 update (2026-12-29): built-in HA leader-lease + fencing data-plane enforcement

- Added opt-in `pgrust.ha_lease_file` (PGC_POSTMASTER, absolute path, empty
  off) and `pgrust.ha_lease_safety_margin_ms` (default 500, 0..60000), with
  fail-closed startup refusal unless `pgrust.instance_aux=on`, strict
  `pgrust-ha-lease-v1` parser (complete fields, schema/term/epoch/role/leader/
  ttl/remaining validation, atomic owner-only regular non-symlink file), and
  aux-loop monitor polling <=100ms with monotonic `now + remaining - margin`
  deadline and renewal/term/epoch tracking. Missing/invalid/expired/margin/
  stale/standby-role leases fence a local primary via existing fenced state,
  state persistence, SIGTERM to client/walsender sessions, and typed data-plane
  rejection at PostgresMain statement entry plus xact commit/prepare
  (SQLSTATE 57P03, `the database system is fenced`, deadline checked against
  monotonic clock to catch races). Renewals never auto-unfence; supervisor
  must write a valid primary lease and explicitly call `/v1/fence
  {"fenced":false,...}`. Standbys stay readable with invalid leases but
  promotion refuses; `/v1/status`/`/v1/role` report lease `term` when HA is
  configured and promotion `expected_term` validates fresh lease role/term.
  HA-unset behavior (`term` null, `no_term_source`) and frozen status schema
  are preserved.
- Tests: instaux unit tests for parser, tracker deadline/renewal/expiry/
  margin/stale/missing/invalid/fence policy, file type/permission refusal,
  startup check, runtime fresh-read promote precheck; init_small write-gate
  tests; postmaster/xact/postgres/guc_tables/init_small existing unit suites;
  e2e test source added for primary term/fence/existing-session commit
  rollback/new-term-before-explicit-unfence, primary startup without lease,
  and standby promotion with matching/mismatching expected_term (requires a
  built `PGRUST_BIN`/`PGBIN` to execute live).
- **Still open / honest limits:** no in-tree etcd supervisor/watchdog (W248
  integration), no consensus/quorum/STONITH/external fencing provider, no
  multi-host live/soak/failure-detector qualification of the lease-file path,
  no storage-level fencing; lease file depends on supervisor atomic writes and
  local read permissions; pgrust HA remains `production_supported=false`,
  native PG18 remains source of truth.

## W248 update (2026-12-29): etcd-backed HA supervisor (`pgrust-ha`)

- Added new workspace crate `crates/bin/ha_supervisor` (bin `pgrust-ha`,
  package `pgrust_ha_supervisor`) with strict owner-only JSON config,
  minimal etcd v3 HTTP/JSON client, mTLS aux control client, atomic mode-0600
  lease-state writer, direct-argv fencing runner, systemd watchdog notifier,
  structured JSON logging, SIGTERM/SIGINT cooperative shutdown (small safe
  stop-handler helper in `libpq_pqsignal`), and docs
  `docs/production/etcd-ha-supervisor.md`.
- Offline validation: `cargo test --locked --offline -p
  pgrust_ha_supervisor` **27/27 integration tests pass**; `cargo clippy
  --locked --offline -p pgrust_ha_supervisor --all-targets -- -D warnings`,
  `cargo fmt --check`, `cargo xtask check workspace-deps --enforce`, and
  `security-ratchet --check` pass (new crate adds 0 counted tokens; net unsafe
  count -1 in `libpq_pqsignal`). Tests use an in-process fake etcd HTTP server,
  fake mTLS aux TLS server with generated certificates, mock aux/fence traits,
  real script-based fencing commands, and a watch-dog Unix socket receiver.
- JSON gateway field shapes (grant/keepalive chunked `result`, revoke, range,
  CAS txn, auth token) were manually probed against a disposable real etcd
  **v3.5.17** container including an authenticated `EtcdClient` smoke; the
  automated offline suite does not run etcd/Docker.
- Remaining gaps: **not production_supported**; no real hardware/cloud/STONITH
  fence provider or SI validation; no live multi-node pgrust + real etcd
  failover/network-partition/24-72h soak/dedicated-host/x86_64/hosted CI
  evidence; offline tests do not exercise a real etcd TLS cluster; fencing
  command correctness/credentials/audit are operator-owned; `last_leader`
  restore on `FENCE_UNCONFIRMED` is a CAS attempt while the lease/key exists and
  is best-effort if etcd becomes unreachable at that instant; W247 lease-state
  consumer integration is by documented contract.

## W249 update (2026-12-29): real 3-node etcd v3.5.37 HA lab (TLS/mTLS + auth)

- **Delivered:** official etcd v3.5.37 Linux x86_64 release from GitHub,
  tarball `etcd-v3.5.37-linux-amd64.tar.gz` size 23,437,162 B SHA-256
  `0efac60d0d5546b1745a52856fd7d3317b1485a2b5f4abbed0f45a2d39cd8974`
  verified against release `SHA256SUMS`; `etcd` (`03446c3e...`) and
  `etcdctl` (`d06209fc...`) installed under `/opt/pgrust-lab/etcd/bin`
  owned `pgrustlab` on VPS1/VPS2/VPS3 (no apt/system service), run via
  `setsid`/`runuser` with data/logs under `/opt/pgrust-lab/etcd/{data,logs}`.
  New repo scripts `scripts/ha/etcd_lab_setup.sh` (idempotent node-local
  install/checksum, CA/cert issuance, config rendering, start/stop/status,
  iptables/ufw apply/cleanup, auth bootstrap, cleanup; `bash -n`/`shellcheck`
  clean, offline dry-run/CA/cert/config temp-dir checks) and
  `scripts/ha/etcd_lab_validate.sh` (24-check JSON gateway/lease/txn/watch
  validation, sanitized output; `bash -n`/`shellcheck` clean); docs
  `docs/production/etcd-ha-lab.md`, remote runbook
  `/opt/pgrust-lab/etcd/README.lab.md` on all 3 nodes, `{GOALS,README}.md`
  rows; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w249-etcd-lab/`
  (README, version-hashes, sanitized configs, public certs only, TLS
  inspection, health/status, JSON gateway transcripts, auth negatives,
  quorum log, firewall rules/probes, inventory, remote README; secrets
  sweep clean: no passwords/private keys/tokens). VPS4 not accessed;
  `/opt/pgrust-lab/{art,pg18}` untouched.
- **Topology/security:** VPS1/VPS2/VPS3 3 voting members (`vps1` leader,
  cluster ID `13619485818383021850`, token `pgrust-etcd-ha-lab-w249-20261229`);
  per-node server/peer certs signed by lab CA with SANs `localhost`,
  `127.0.0.1`, all 3 public IPs; `client-cert-auth=true` +
  `peer-client-cert-auth=true`; auth/RBAC enabled (AuthRevision 11): `root`
  admin, `pgrust` (random password only remote `secrets/pgrust.pw` 0600) role
  `pgrust-ha` readwrite prefix `/pgrust/` (`[/pgrust/, /pgrust0)`),
  `pgrust-controller` (`--no-password`, CN `client.crt`) same role, root
  password only remote `secrets/root.pw` 0600 (never printed/copied);
  `probe.crt` CN `w249-probe` valid mTLS with no etcd user. Firewall:
  VPS1/2 iptables `PGRUST_ETCD_GUARD` on INPUT dports 2379,2380 (ACCEPT lo +
  3 peer IPs, DROP rest; existing `IN_BT`/SSH untouched); VPS3 ufw active
  default deny + 6 allow rules 2379/2380 from 3 peer IPs (existing rules
  untouched; ufw rules persist). Peer VPS3 TCP connects all OK; non-peer
  local probes timed out at TLS handshake with VPS1/VPS2 DROP counters
  4->10 / 2->8; SSH 22 works.
- **Validation:** from VPS3 JSON gateway `/v3/*` via gateway-client empty-CN
  cert + token **24/24 PASS** (auth token; put/range exact base64; txn CAS
  create existing fail/fresh success + term mod_revision success/stale fail;
  lease grant/keepalive/expiry deletion after 8s/revoke deletion; watch PUT
  events; outside `/pgrust/` and `/pgrust2/` HTTP 403; no-token HTTP 400;
  wrong password HTTP 400; no client cert TLS rc56; non-empty CN HTTP 400;
  root admin outside prefix). Documented/adjusted etcd v3.5.37 behavior:
  auth + client-cert-auth + gateway rejects non-empty-CN client certs on
  `/v3/` with HTTP 400 `CommonName ... ignored` (hence separate empty-CN
  `gateway-client.crt`), and gateway self-dial needs server cert EKU
  `serverAuth,clientAuth` (otherwise HTTP 503 `tls: bad certificate`);
  rolling restart with reissued server certs kept cluster healthy. gRPC/
  etcdctl auth matrix PASS (CN-only inside allowed/outside denied, token
  inside allowed/outside denied, wrong password invalid, probe cert denied,
  no cert TLS required, root CRUD outside OK); TLSv1.3 client/peer verify 0
  ok, missing client cert alert 116; tokens observed accepted cross-node,
  default simple tokens TTL 300s unsigned (transient `invalid auth token`
  once after member restart => re-auth on 401). Quorum: stopped only VPS3
  etcd (SIGTERM, SSH stayed up) -> VPS1+VPS2 healthy, linearizable JSON
  put via VPS1 HTTP 200 + read via VPS2 exact, lease grant via VPS1 +
  attached put via VPS2 + keepalive via VPS1 + revoke via VPS2 OK; VPS3
  etcdctl rc2 connection refused, gateway curl rc7; restart VPS3 caught up
  key written while down + new write read via VPS1/VPS2, 3/3 healthy.
  Test keys cleaned (`/pgrust/` empty); cluster left running for pgrust HA
  integration with remote README cleanup commands.
- **Honest limits:** lab only on 3 VPS (no multi-region/latency/DNS
  switchover, no high-load/24h soak, no reboot/power-loss persistence: no
  systemd unit, VPS1/2 iptables runtime-only while VPS3 ufw rules persist
  until cleanup); only one-node process stop quorum-tested (no 2-node-loss/
  no-quorum test, no firewall-partition quorum test); default `--auth-token`
  simple tokens (unsigned, 300s TTL, no JWT shared-key config); no cert
  rotation/CRL/revocation, CA key stored on VPS1 filesystem (0600) not
  HSM/KMS; JSON gateway requires empty-CN cert + token and server
  `clientAuth` EKU; supervisor/pgrust live integration against this cluster
  not yet run (left running for follow-up); etcd is coordination dependency,
  not pgrust consensus; pgrust HA remains `production_supported=false`,
  native PG18 remains source of truth; prior gaps unchanged.

## W250 update (2026-12-29): live pgrust HA lease gate + etcd supervisor integration

- **Delivered / realized:** connected W247 in-tree lease gate + W248 `pgrust-ha`
  supervisor to the real W249 3-node etcd v3.5.37 cluster (TLS/mTLS + auth/RBAC,
  prefix `/pgrust/`). Built a fresh x86_64 `dist` + `main_main/full` artifact
  locally from `main = 770d52d88d` in the cached Docker builder (803 s;
  `postgres` SHA-256 `08a2f2ad...`, `pgrust-ha` SHA-256 `4272101f...`), with
  official PG18.7 `psql`/`pg_basebackup` clients. Data nodes VPS1/VPS2 on
  PG port 56432 with TLSv1.3+SCRAM, mTLS `instance_aux` on 127.0.0.1:9432,
  `pgrust.ha_lease_file=/opt/pgrust-lab/ha-live/lease/<node>.state`,
  safety margin 500 ms; supervisor owner-only 0600 config, etcd JSON gateway
  (empty-CN gateway cert + `pgrust` token), TTL 8 s / renew 2 s, fencing
  command ssh to peer running `pkill -KILL -u pgrustlab -x postgres` and
  verifying no postgres remains.
- **Live results:** vps2 standby (basebackup rows 900/901, no lease file)
  readable/fenced=false/term null; supervisor acquired term 1 epoch 1
  `no_previous_leader`, wrote mode-0600 `pgrust-ha-lease-v1` primary state,
  aux unfence + promote `expected_term=1` -> `role=primary term=1 timeline=2`,
  TLS/SCRAM insert row 902. vps1 rebuilt by `pg_basebackup` TLS/SCRAM from
  vps2 timeline 2, streaming; supervisor observed term 1 leader vps2 and wrote
  standby lease state; aux `standby fenced=false`. Failover: `SIGKILL` vps2
  supervisor at T0 `1798536877894` (postgres kept running); vps2 local lease
  probe succeeded until `1798536883430`, first rejected at `1798536883680`
  (+5.79 s) with `FATAL: the database system is fenced` (before etcd expiry
  and remote fence; no successful stale writes after), then `Connection
  refused` from `1798536885632` after remote fence. vps1: `acquired term=2
  old_leader=vps2` `+6.60 s`, `fence_old_leader confirmed` `+8.30 s`,
  `leader_ready epoch=2 term=2` `+8.83 s`; aux fence/unfence/promote, timeline
  3, archive recovery complete; etcd `term=2`, `leader={"node_id":"vps1",
  "term":2,...}`, `last_leader={"node_id":"vps2","term":1}`; TLS/SCRAM insert
  row 903, rows 900–903 intact (RPO 0 for acked 902), timeline 3. Rejoin:
  vps2 rebuilt by `pg_basebackup` from vps1 timeline 3; supervisor observed
  term 2 leader vps1; lease `role=standby term=2 leader=vps1 remaining=0`;
  aux identity vps2 `standby fenced=false`; reads 4 rows (max 903), write
  rejected `read-only transaction`; negative `POST /v1/promote
  expected_term=2` HTTP 409 `term_mismatch`; vps1 continued renewing term 2.
  Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w250-ha-etcd-live/`
  (sanitized logs/configs/public certs/artifact hashes; no secrets).
- **Honest limits:** fencing provider is a lab SSH `pkill postgres` via shared
  root key on peers, not cloud/IPMI/Redfish/STONITH or hardware watchdog; no
  live fence-failure scenario (unit-only `FENCE_UNCONFIRMED`); both data nodes
  share the same 3 VPS as etcd (no separate witness/AZ/region); no network
  partition/packet-loss/clock-skew/2-node etcd loss injection; no systemd
  units/reboot persistence, cert rotation/CRL, HA write-load soak or hosted CI;
  standby aux status reports `term=null` while only standby lease state exists
  (fail-closed by design); rejoin basebackup copies primary `postgresql.conf`
  so aux identity/lease path must be rewritten (fixed before validated run).
  VPS4 24 h 3000-connection clean soak was untouched and still running.
  pgrust HA remains `production_supported=false`; native PG18 remains source of
  truth.

## W251 update (2026-12-29): production-oriented HA deployment artifacts (systemd + config/GUC)

- **Delivered:** hardened `deploy/ha/pgrust-ha.service` (`Type=notify`,
  `NotifyAccess=main`, `WatchdogSec=45s` chosen for 500 ms poll/2 s renew/2500 ms
  request timeout/3 s fence budget across 3 endpoints, `Restart=on-failure`
  `RestartSec=5s` with 10-start/300 s limit, `TimeoutStart/StopSec=30s`,
  `User/Group=postgres`, `ProtectSystem=strict`, `ProtectHome`, `PrivateTmp`,
  `PrivateDevices`, `NoNewPrivileges`, empty caps, `RestrictAddressFamilies=AF_UNIX
  AF_INET AF_INET6`, `MemoryDenyWriteExecute`, `ReadOnlyPaths=/etc/pgrust
  /opt/pgrust`, `ReadWritePaths=/var/lib/pgrust-ha` only, `StateDirectory=pgrust-ha`
  0700, explicit `ExecStart=/opt/pgrust/bin/pgrust-ha run --config
  /etc/pgrust/ha-supervisor.json`, no secrets inline), exact-schema
  `deploy/ha/pgrust-ha-supervisor.json.example` (`pgrust-ha-supervisor-config-v1`;
  13 root/8 etcd/5 aux fields, TTL 10 s, renew 2000 ms, request 2500 ms, fence
  3 s, poll 500 ms, auth password file path only, fencing placeholder), and
  `deploy/ha/pgrust.ha.conf.example` (`instance_aux=on` mTLS, cluster/instance/
  incarnation, `ha_lease_file=/var/lib/pgrust-ha/lease.state`, safety margin
  500 ms, 0600/0700 ownership and `include_if_exists` guidance). Added
  `deploy/ha/README.md` fencing-command contract and hardware
  `RuntimeWatchdogSec`/`RebootWatchdogSec` guidance (lab SSH pkill explicitly
  not production fencing; fencing provider implementations remain W252 scope),
  `scripts/ha/check_ha_units.sh` (static schema/unit/GUC validation,
  installed-state perms/owner/placeholder checks, dry-run-friendly install that
  never creates active config), `scripts/ha/test_ha_systemd_units.sh`, and
  `docs/runbooks/ha-production-deployment.md` (install order, etcd/PKI
  dependency, systemd behavior, fencing contract, upgrade, cert rotation,
  rejoin, failure modes, monitoring, cleanup, honest gaps).
- **Validation:** offline `test_ha_systemd_units.sh` **145 passed / 0 failed**
  host (**152 passed** with real `pgrust-ha check` against generated
  fixtures); `bash -n`/shellcheck clean; helper static + installed permission
  negatives pass. Live disposable privileged arm64 Docker
  `w238-systemd-prune:local` (systemd 257) with current-worktree arm64
  `pgrust-ha` (loopback endpoint port 1; no etcd/aux/fence execution):
  `systemd-analyze verify` PASS, `systemd-analyze security --offline=yes` PASS,
  enable/start active with READY/WATCHDOG stable 3 s and `NRestarts=0`,
  mode-0600 postgres standby `pgrust-ha-lease-v1` lease state, `/proc`
  `NoNewPrivs=1`/zero caps, graceful stop `STOPPING=1` exit 0
  `shutdown_complete`, SIGKILL restart via `Restart=on-failure` (`NRestarts=1`
  ~5 s), secret sweep clean (**190 passed / 0 failed** live combined run).
- **Still open:** disposable container/systemd 257 with loopback-only supervisor
  loop, not a real host/VM boot or live etcd/aux/failover/fence-failure drill in
  this worker; no real BMC/IPMI/Redfish/cloud STONITH provider or destructive
  fence/hardware-watchdog power-cycle validation (W252 owns providers);
  multi-fault-domain etcd/data placement, cert rotation/CRL, HA load/partition
  soak, SI certification and hosted CI remain open. `verify-all.sh`/workflows
  untouched (main agent wires the new test); pgrust HA remains
  `production_supported=false`, native PG18 remains source of truth.
## W252 update (2026-12-29): external fencing provider contract + hardened adapters

- **Delivered:** `docs/production/ha-fencing-providers.md` (contract v1:
  direct-argv/no-shell/env_clear supervisor hook with exactly
  `PGRUST_FENCE_CLUSTER/NODE/TERM/NEW_TERM/REASON`, strict owner-only 0600
  non-symlink JSON/key=value config with node/cluster mapping and credential
  file references only, TLS verification requirements, explicit lab-only
  `insecure_tls` opt-in default false, credential handling/rotation, and
  operator-owned fencing/dual-control/audit/STONITH/SI caveats).
  `scripts/ha/fence_provider_lib.sh` plus reference adapters
  `fence_provider_redfish.sh` (curl `-K -` stdin basic-auth config, CA/system
  trust or explicit insecure lab flag, idempotent GET `PowerState=Off`, POST
  `ComputerSystem.Reset` `ForceOff`/`PowerOff`, bounded GET verification),
  `fence_provider_ipmi.sh` (`ipmitool -I lanplus -C N -E` with child-only
  `IPMI_PASSWORD`, status/power off/verify `Chassis Power is off`), and
  `fence_provider_ssh.sh` (strict `-F /dev/null`, `StrictHostKeyChecking=yes`,
  required non-symlink known_hosts, 0600 identity, `BatchMode=yes`,
  `IdentitiesOnly=yes`, `ConnectTimeout`/`ServerAliveInterval`, allowlist
  validated `pkill -KILL -u`/`pgrep` absent verification); placeholder examples
  `scripts/ha/fence-providers.example.json` and
  `scripts/ha/fence-providers.example.conf`; fake stubs under
  `scripts/ha/fixtures/`. Offline `scripts/ha/test_fence_providers.sh`:
  **188 passed / 0 failed** host and disposable `postgres:18 --network none` container (bash 3.2+/Perl core JSON::PP; env contract
  including `env -i`, unknown node/cluster, config/secret/CA/identity/
  known_hosts 0644/0666/symlink/missing negatives, JSON/key=value parsing,
  injection rejection, Redfish/IPMI/SSH success/failure/timeout/indeterminate/
  idempotent logic, strict SSH options, auth stdin/env SHA-256 checks, secret
  canary sweep); `bash -n`/`shellcheck` clean; `doc-paths`, `script-lint`,
  `security-ratchet`, `git diff --check` validated locally.
- **Honest limits / remaining gaps:** fake stubs only — **no real
  Redfish/BMC/IPMI/SSH/cloud/power hardware validation** (W252 performs no live
  fence against real hardware and does not modify the W250 lab); no cloud
  provider adapters (AWS/GCP/Azure/OpenStack/PDU operator-owned); SSH adapter
  is hardened process fencing, not node power/STONITH; no live `pgrust-ha`
  Rust integration rerun in W252 (crate tests already cover the supervisor
  runner); fencing provider correctness, dual control/authorization, audit
  sink/log retention, management-network isolation, credential lifecycle, and
  STONITH/SI certification are operator-owned; `insecure_tls=true` is lab-only;
  `verify-all.sh`/workflows untouched (main agent wires the new test lane);
  pgrust HA remains `production_supported=false`; native PG18 remains the
  source of truth.

## W254 update (2026-12-29/30): live etcd HA fault injection + last_leader safety fix

- **Delivered / realized:** fresh real 3-node etcd v3.5.37 lab (VPS1/2/3;
  VPS4 untouched) with TLS/mTLS + auth/RBAC and peer firewall; W250 x86_64
  `postgres` + W252 hardened `fence_provider_ssh.sh` (strict `known_hosts`,
  dedicated owner-only key, `pkill`+`pgrep` verify) driven by fixed x86_64
  `pgrust-ha` (SHA-256 `504c783c...`). Also fixed `scripts/ha/etcd_lab_setup.sh`
  install EXIT trap `tmpdir` unbound under `set -u` and re-validated install.
- **Scenario A (etcd quorum loss):** stopped etcd on VPS2 (T
  `1798562652324`) and VPS3 (`1798562656740`) -> VPS2 supervisor
  `leader_verify_failed` (`1798562660981`), `leadership_lost`/`fence_local
  confirmed` (`1798562661177`), aux `fenced=true` reason
  `leader_verify_failed`; write attempt `1798562701569` got
  `FATAL: the database system is fenced` (row 911 absent); VPS1 `fail_closed
  etcd_unavailable`, no promote. Restart quorum -> VPS2 `acquired
  old_leader=vps2 old_term=1 term=2` (`1798562716070`),
  `fencing_old_leader_self`, `leader_ready epoch=2 term=2` (`1798562716970`);
  row 912 written, rows 900/901/910/912 present.
- **Scenario C (fence-failure negative + safety bug):** first run with
  VPS1→VPS2 SSH:22 dropped + SIGKILL VPS2 supervisor exposed a real bug: the
  acquire txn wrote `last_leader=self/term3`; the fence provider timed out
  ~13 s (>8 s lease TTL); restore CAS failed (`restore_last_leader_failed
  compare_failed`); next term4 read `last_leader=vps1` as self and promoted
  without confirming the real old leader (VPS2 was already locally fenced by
  W247, so no dual write). **Fix:** acquire txn writes only term/leader;
  `last_leader` is CAS-updated to the candidate only after confirmed fencing
  (or self/none) + keepalive/leader/term/aux status verification;
  `FENCE_UNCONFIRMED` leaves old `last_leader` intact; added regression test
  `fence_failure_with_lease_expiry_keeps_old_leader_and_retries_fence_never_promotes`
  (`cargo test --locked --offline -p pgrust_ha_supervisor` 28 integration tests
  pass; clippy/fmt pass). Fixed rerun: terms 2–8 all `fence_unconfirmed`
  with `old_leader=vps2 old_term=1`, aux standby, no `leader_ready`
  (pre-fix logs kept as `logs/bug-prefix-*`); unblock SSH -> term9 fence
  confirmed via W252 provider (`1798563656442`), `leader_ready epoch=9 term=9`
  (`1798563656978`), aux primary fenced=false timeline 3; sync-acked rows
  920/921 preserved + row 922 written (RPO 0 small fixture), VPS2 postgres
  killed, etcd term=9 leader=vps1.
- **Scenario B (primary isolated from etcd):** VPS2 rebuilt standby via PG18
  `pg_basebackup` TLS/SCRAM timeline 3; VPS1 local etcd stopped + OUTPUT drop
  2379/2380 at T0 `1798563836829` (VPS2+VPS3 kept 2/3 quorum). VPS1 probe:
  first fenced at `1798563842006` (+5.18 s), 21 fenced results, first
  `Connection refused` `1798563847517`; VPS1 supervisor `keepalive_failed`
  (`1798563846062`), `leadership_lost`, `fence_local confirmed`
  (`1798563846131`), then `fail_closed etcd_unavailable`; VPS1 postgres gone.
  VPS2 supervisor `acquired old_leader=vps1 old_term=9 term=10`
  (`1798563845683`), `fence_old_leader confirmed` (`1798563848903`),
  `leader_ready epoch=10 term=10` (`1798563849657`), aux primary timeline 4;
  row 923 written, rows 900–923 intact; etcd term=10 leader=vps2.
- **Evidence:** `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w254-ha-fault-injection/`
  (sanitized logs/config mention/public hashes; no secrets); doc
  `docs/production/ha-fault-injection-live.md`; updated
  `docs/production/etcd-ha-supervisor.md`, `docs/architecture/ha-safety-adr.md`,
  `docs/production/ha-qualification-checklist.md`, GOALS/README rows.
- **Honest limits:** fencing is W252 hardened SSH `pkill` on lab hosts, not
  BMC/IPMI/Redfish/cloud STONITH or hardware power-off; no hardware
  watchdog/power-loss, separate witness/AZ/region, etcd disk-loss/snapshot
  restore/member join/cert rotation/CRL, packet-loss/latency/clock-skew, HA
  write-load soak or hosted CI; lease TTL 8 s < blocked fence ~13 s causes
  repeated higher-term fail-closed retries (liveness; size TTL above fence
  budget); fixed Scenario C VPS2 probe file was overwritten during Scenario B
  rebuild (VPS1 supervisor log retained); Scenario A probe script failed due
  transient SSH setup timeout so only direct fenced write timestamp captured;
  pgrust HA remains `production_supported=false`; native PG18 source of truth.

## W255 update (2026-12-30): real macOS hardware power-loss lab + stale-lease restart safety fix

- **Delivered / realized:** native macOS arm64 pgrust debug build from
  `main = 3bb81cf` (Homebrew OpenSSL4 dylibs copied to `bin/lib` with
  `install_name_tool` `@loader_path` + ad-hoc `codesign`), running on a real
  Mac mini (`192.168.31.150`, Mac16,10 Apple M4 10c/16GB, macOS 27.2.1, no
  battery); controller MacBook Pro (battery) ran three `quay.io/coreos/etcd:v3.5.37`
  arm64 Docker containers (ports 2379/2381/2383, TLS/mTLS + auth/RBAC),
  pgrust sync standby, client/writer, and a lab-only operator-attested
  manual-confirm fence provider (no smart plug/PDU; `--marker`/`--node`, 80 s
  wait inside 90 s supervisor fence timeout, 30 s lease TTL/3 s renew/6 s
  request). Mac mini ad-hoc binaries got outbound LAN `No route to host (65)`
  (system python/curl/nc worked), so etcd and replication traffic used
  controller→Mac mini SSH loopback tunnels (re-established after reboot).
  Unrelated pre-existing Homebrew PostgreSQL service on Mac mini untouched.
- **Power-cut cycle 1:** before cut Mac mini primary term 23 timeline 2,
  controller `streaming|quorum`, writer acked seq 2..1091 (seed row 1; two
  pre-cut transient seq 1084 timeout retries succeeded). User physically
  unplugged/power-button-off the Mac mini (no graceful shutdown); writer
  seq 1092 failed continuously (timeout/refused), no post-cut ack. Operator
  marker @`unix_ms=1798601895586`; controller supervisor acquired term 24
  `old_leader=mac-mini old_term=23` @`1798601900809`, `fence_old_leader
  confirmed` @`1798601901112`, `leader_ready epoch=24 term=24`
  @`1798601901387`; pgrust selected timeline 3, ready 11:38:21.427 CST; rows
  `count=1107 min=1 max=1107`, missing in `1..1091` = 0; post-promote writer2
  acked 1092..1107 with 0 fails; etcd `term=24` leader/last_leader controller
  term 24. RPO 0 for the 1091 acked pre-cut rows (small synchronous fixture).
- **Recovery / checksum:** after user re-powered Mac mini, no pgrust
  auto-started; stale `postmaster.pid` (dead PID 86437) and `pg_controldata`
  state `in production`; `pg_checksums --check` refused `cluster must be shut
  down`; old pgrust crashed-recovered WAL and cleanly stopped; offline
  `pg_checksums --check` **955 files / 2844 blocks / 0 bad**; old data
  `count=1091 max=1091` timeline 2, no unacked/new-primary rows 1092–1107.
- **Safety bug + fix (stale lease after crash restart):** pre-fix pgrust
  started alone on locked-stale `lease.state` (`term=23 role=primary
  remaining=30000 updated_unix_ms=1798601871193`, aux state `fenced 0`) while
  controller was term 24 primary: it accepted a client connection, returned
  `count=1091 max=1091`, and allowed `BEGIN; INSERT ...; ROLLBACK;`
  (rolled back) — a real split-brain write window because local monotonic
  deadline ignored `updated_unix_ms` after clock reset. Fixed
  `instaux/src/ha.rs` + `shared.rs`: wall-clock `updated_unix_ms` check
  (future >1 s invalid, age >= remaining Expired, subtract age from remaining
  before deriving monotonic deadline; wall deadline checked on unchanged
  content for frozen/suspended monotonic clocks); added unit test
  `ha_tracker_wall_clock_rejects_stale_future_and_suspend_leases`;
  `instaux` lib **26 passed / 0 failed**, `init_small` lib **22 passed**,
  clippy lib `-D warnings`/fmt clean. Rebuilt/uploaded fixed macOS postgres;
  same stale lease startup logged `instance aux: fenced by HA lease monitor:
  HA lease expired (term=0 epoch=0)`, persisted aux `fenced 1`, rejected both
  read and write with `FATAL: the database system is fenced`; checksums again
  0 bad.
- **Rejoin:** old PGDATA preserved as `pgdata-powerloss-old`; fresh
  `pg_basebackup` from controller timeline 3 transferred to Mac mini; fixed
  pgrust started as hot standby streaming timeline 3, rows `1107|1107`; write
  rejected `read-only transaction`; aux `role=standby fenced=false term=null
  timeline=3`; supervisor observed term 24 leader controller, lease standby
  term 24 leader controller remaining 0; negative `POST /v1/promote
  expected_term=24` HTTP 409 `term_mismatch`; controller remained primary
  term 24 timeline 3.
- **Evidence:** `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w255-macos-powerloss/`
  (sanitized logs/configs; no secrets); doc
  `docs/production/ha-macos-powerloss-live.md`; updated
  `docs/runbooks/{operations,replication-failover}.md`, HA ADR,
  `docs/production/ha-qualification-checklist.md`, GOALS/README/root README.
- **Honest limits:** one manual power-cut cycle only (no checkpoint/large-DB/
  stress matrix); no smart plug/PDU/BMC/IPMI/Redfish/cloud STONITH (manual
  marker is operator-attested, not production fencing); macOS/APFS native
  filesystem not Linux production FS; debug build + manual OpenSSL dylib
  patch; all three etcd containers on one controller host; Mac mini
  local-network permission workaround; no hardware watchdog, packet
  loss/clock skew, cert rotation/CRL, HA load soak, hosted CI or external
  audit; pgrust HA remains `production_supported=false`; native PG18 source of
  truth.

## W256 update: HA data-plane wall-deadline gate + supervisor cleanup

- **Delivered:** `init_small::instaux` now stores/publishes `wall_deadline_ms`
  alongside the monotonic deadline from `instaux/src/ha.rs`; connection
  admission, statement/commit/prepare gates and `ha_primary_lease_block` check
  both `pg_clock::mono_ms()` and `pg_clock::wall_us()/1000` (a clock jump or
  frozen monotonic clock cannot leave primary writes open until the next aux
  tick). Lease parser bounds: `lease_ttl_ms <= 3_600_000`, `updated_unix_ms >=
  0`; stale primary lease adopts parsed term/epoch after the within-margin
  check so fence reason shows real `term/epoch` (e.g. `HA lease expired
  (term=3 epoch=2)`) while standby `remaining=0` still reports `term=null`.
  New e2e test `ha_primary_starting_with_stale_lease_is_immediately_fenced`
  (updated_unix_ms 2 min old, remaining 60 s -> immediately fenced, read/write
  rejected with SQLSTATE 57P03). `pgrust-ha check` adds
  `fencing_timeout_may_outlive_lease_ttl` + plan warning when fencing timeout
  >= lease TTL; `on_acquired` pre-`record_last_leader` failure paths (11 call
  sites) now pass `restore=false` (no redundant restore CAS before last_leader
  is written); config/lease test asserts both warning values.
- **Validation:** instaux lib **26 passed**; init_small lib **22 passed**;
  pgrust_ha_supervisor **28 integration passed** (config/lease 5, etcd 4,
  fencing/watchdog 4, leadership 11, tls/aux/cli 4); instaux e2e **14/14
  passed** on macOS arm64 debug binary + Homebrew PG18.7 initdb/psql; clippy
  `-D warnings` on touched crates, fmt, doc-paths, script-lint,
  security-ratchet.
- **Honest limits:** code/e2e-only hardening on top of W255's single manual
  macOS/APFS power-cut cycle; no live VM suspend/clock-jump fault injection;
  runtime etcd lease keepalive during blocking fence not implemented (only
  check liveness warning; safety remains higher-term fail-closed retries); no
  new hardware/BMC/cloud fence or Linux filesystem power-loss, HA soak,
  hosted CI or external audit; pgrust HA remains `production_supported=false`.


## W257 update: HA lease observability (instance aux metrics/alerts/dashboard)

- **Delivered:** `instaux/src/ha.rs` now exposes a read-only `LeaseStatus`
  snapshot (`valid`, `block`, `role`, `term`, `epoch`, `remaining_ms`,
  `wall_remaining_ms`) and `status_at` returns `Problem::Expired` on wall
  deadline; `/v1/status` `ext.ha_lease_*` and native `/metrics`
  `pgrust_instance_aux_ha_lease_{valid,remaining_ms,wall_remaining_ms,term,epoch,role_info,block_info}`
  are emitted only when `pgrust.ha_lease_file` is configured (golden
  status_v1/non-HA behavior unchanged). `deploy/monitoring/pgrust_aux_bridge.py`
  emits the same seven gauges from `ext.ha_lease_*`. Alerts
  `PgrustHALeaseInvalid` (valid==0 for 1m, critical) and
  `PgrustHALeaseExpiring` (valid==1 and remaining_ms<2000 for 30s, warning)
  added (41 rules / 7 groups) with promtool unit tests + healthy baseline.
  Dashboard gets row 65 and panels 66-67 (67 panels, 112 targets, 36 native
  aux / 36 SQL / 26 watcher / 2 bridge contract). Docs updated: monitoring
  README, dashboard README, `docs/runbooks/observability.md` (alert response +
  §8.3 bridged sources), `docs/runbooks/ha-production-deployment.md` monitoring
  checklist, HA qualification checklist, `docs/production/etcd-ha-supervisor.md`,
  and new `docs/production/ha-observability-w257.md`.
- **Validation:** instaux lib **27 passed**; init_small lib 22; ha_supervisor
  28 integration; monitoring unittest **17 passed** (new
  `test_ha_lease_ext_metrics_and_absent_when_unconfigured`); dashboard validator
  PASS (`--self-test` 10 passed); `test_observability_live_drill.sh` 13
  passed; promtool 3.17.0 `check rules` (41 rules found) and `test rules`
  SUCCESS via local Docker; clippy `-D warnings` (instaux/init_small/
  ha_supervisor), fmt, doc-paths, script-lint, security-ratchet clean.
- **Honest limits:** fixture/static/unit/promtool validation only; no new live
  Prometheus/Grafana scrape, Alertmanager firing, or HA end-to-end live drill
  in W257; supervisor/etcd metrics/alerts not shipped; no new VM suspend/
  clock-jump injection or hardware run; runtime keepalive during blocking
  fence and `pgrust-ha status` CLI remain open; pgrust HA remains
  `production_supported=false`.

## W246 update: clean 24 h 3,000-connection Linux x86_64 VPS soak (2026-12-30)

- **Delivered/evidence:** `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w246-vps-clean-soak/`
  (`README.md`, `evidence/soak-run-24h/{container-meta,run-meta,long-soak-meta,summary}.json`,
  `samples.csv`, 289 checkpoints, `soak-long.driver.log`, `server.log`,
  `server-stop.log`, `soak-launch.log`, `initdb.log`, `BUILD_INFO.txt`,
  `SHA256SUMS`, `reanalysis-summary.json`). Local x86_64 `dist`/full artifact
  from `2e28f540c6` (`postgres` SHA-256 `826de9ed...`), Ubuntu 24.04.3 VPS
  (2 vCPU ~3.8 GiB RAM, unprivileged `pgrustlab`), fresh data-checksum
  `initdb` on loopback, PG18.7 `pgbench`, `soak_long.sh` 3,000 idle / 0
  active / 10×30s ramp / 24h hold / 30s samples / 300s checkpoints with default
  thresholds unchanged.
- **Result:** PASS all 7 checks; 2,892 rows / 86,676 s; cadence `max_gap_s=31`
  `gap_count=0` `missed_intervals=0`; 289 checkpoints; 3,000 connections,
  server alive; 0 errors/timeouts/cancels/sampler/server errors; RSS baseline
  387.121 MB / peak 3,154.344 MB / steady 2,566.438 MB / end 2,187.988 MB;
  0.7264 MB/conn (peak-delta 0.9224, limit 1.0); slope −3.428 MB/h (R² 0.0860,
  2,881 hold points, limit 1.0); PSS baseline 367.366 / peak 3,145.363 MB;
  clean shutdown (`cleanup_rc=0`). Local `soak_report.py` re-analysis matches
  `summary.json` on all keys except `generated_at`. Host
  `tcp_max_syn_backlog=256` warning recorded/not tuned. VPS4 temporary soak
  data/artifact and temporary authorized key removed; no VPS1–VPS3 or other
  services touched.
- **Honest limits:** one 24h 3,000-idle run on a single 2-vCPU/4-GiB cloud VPS
  over loopback; **not** the 72h G3 gate, not 5k connections, not active/OLTP,
  no p99 latency, no passivated-floor/reconnect-storm, no native PG18
  comparison, no multi-run variance, no HA/power-loss/hosted CI, and the
  artifact is a local dist/full build not a signed release tarball. Prior
  W133/W139 gap-tainted/incomplete runs remain documented; thresholds
  unchanged.

## W258 update: HA acquisition lease keepalive + pre-`leader_ready` re-verify

- **Delivered:** `crates/bin/ha_supervisor/src/engine.rs` now starts an
  `Engine`-owned `LeaseKeepalive` thread immediately after the acquisition log
  entry, covering external fencing, aux status/unfence, `POST /v1/promote`, and
  the aux promotion poll wait. The thread uses its own
  `EtcdClient::from_config` and only calls candidate lease
  `/v3/lease/keepalive` every `renew_interval_ms`; it never writes the
  lease-state file, calls aux, or mutates etcd keys. `LeaseKeepalive` provides
  explicit stop+join and an RAII `Drop` fallback, with bounded stats logging
  (`acquire_keepalive`: `role=standby`, exact `term`, `renewals`, `failures`,
  `last_ttl_seconds`, optional bounded `last_error`; no secrets/fence output).
  Spawn/client-init failure logs `acquire_keepalive_unavailable` and retains the
  existing fail-closed paths.
- **Pre-`leader_ready` final re-verify:** after stopping/joining the background
  thread and before writing the final primary lease state/`leader_ready`, the
  supervisor performs a synchronous final `/v3/lease/keepalive` (returned TTL
  must be > 0; final remaining TTL derived from returned TTL and capped to
  `lease_ttl_ms`) and linearizable `verify_leader_and_term`. Failures route
  through `fail_acquired` (`lease_expired_before_leader_ready`,
  `lease_lost_before_leader_ready`, `leader_key_lost_before_leader_ready`,
  `leader_verify_failed`, existing state write failure): standby state, local
  pgrust fence, lease revoke, no `leader_ready`; `last_leader` restore remains
  best-effort where applicable. External fence failure/timeout/nonzero still
  yields `FENCE_UNCONFIRMED` and preserves the old leader.
- **Tests:** `tests/common/mod.rs` `MockAux::with_promote_hook`; `tests/leadership.rs`
  `Node::new_with_lease_ttl` and five new regressions:
  `fencing_keeps_candidate_lease_alive_without_publishing_primary`,
  `fencing_timeout_stops_keepalive_and_fails_closed`,
  `promotion_wait_keeps_candidate_lease_alive`,
  `lease_loss_during_promotion_fails_closed_before_leader_ready`,
  `leader_key_loss_before_leader_ready_fails_closed`.
- **Validation (local macOS arm64, offline):** `cargo fmt -p
  pgrust_ha_supervisor -- --check`; `cargo clippy -p pgrust_ha_supervisor
  --all-targets --locked --offline -- -D warnings`; `cargo test -p
  pgrust_ha_supervisor --locked --offline` **33 integration passed**
  (config/lease 5, etcd client 4, fencing/watchdog 4, leadership **16**, aux
  TLS/CLI 4; unit binaries 0 tests); `doc-paths`, `script-lint`,
  `cargo xtask check workspace-deps --enforce`, `security-ratchet`, `git diff
  --check`. No dependency/lockfile/config/lease-file/etcd-key/aux-API changes.
- **Honest limits:** offline fake-etcd/mock-aux integration tests only; no new
  live slow-fence/slow-promote/etcd-partition/hardware power-loss run (W254/
  W255 live labs predate W258); acquisition-scoped keepalive only — no
  separate steady-state leader keepalive thread, no supervisor/etcd metrics or
  alerts, no read-only `pgrust-ha status` CLI, no etcd systemd/backup-restore/
  member-change/cert-rotation/CRL/JWT work; stop/join can wait up to the
  configured etcd request timeout (bounded <= lease TTL/2 by config validation);
  if etcd is unreachable/partitioned until lease expiry, acquisition still
  fails closed and retries at a higher term; check-time
  `fencing_timeout_may_outlive_lease_ttl` warning remains; pgrust HA remains
  `production_supported=false`. Details:
  `docs/production/ha-acquisition-keepalive-w258.md`.

## W259 update: single-node support matrix + read-only preflight (2026-12-31)

- **Delivered:** `docs/production/single-node-support-matrix.md` freezes the
  v0.4-beta single-node deployment shape/non-scope (PG18.6 compat,
  `PGRUST_FORMAT` v1, UTF8-only, systemd/supervisor baseline,
  `io_method=sync`/`max_stack_depth=60000`, bundled extensions/no C extension
  ABI, pgrcolumnar limits, native PG18 backup/PITR path, HA/standby excluded,
  release-tarball W260 gap). `scripts/ops/single_node_preflight.sh` is a
  read-only static check: six pgrust binaries/share + exact `postgres
  --version`, official PG18 tool majors/no `pgrust`, systemd and five backup
  service/timer/env baselines (rejects `WatchdogSec`, non-false
  `MemoryDenyWriteExecute`, inline secret `Environment=`, experimental pgrust
  PITR flags), optional `--backup-env` line-by-line parse (no source/exec;
  file/secret owner+mode metadata; active secret-value keys rejected; secret
  values/contents never printed) and read-only `--data-dir` metadata
  (`PG_VERSION` major `18` — W259 originally expected `18.6`, corrected in
  W265; `PGRUST_FORMAT` fields incl. `pg_compat_version=18.6`, non-empty
  `global/pg_control`, `base/`/`pg_wal/`/`global/`, `standby.signal`/HA lease
  FAIL, `recovery.signal`/`postmaster.pid` WARN; no table/WAL/catalog data
  content reads). Supports `--strict`, `--json`, `--help`; exits 0/1/2.
- **Validation:** offline `scripts/ops/test_single_node_preflight.sh`
  **238 passed / 0 failed** (help, baseline PASS/strict/JSON/read-only
  snapshot, omitted optional inputs WARN, artifact/tool versions/missing
  binaries, deploy/unit/env baseline and unsupported directives, backup env
  permissions/owner/symlink/secret-value rejections and canary non-disclosure,
  PGDATA format/signal/HA-lease cases, usage errors); wired into
  `scripts/ci/verify-all.sh --lane script-dry-runs`; `bash -n`,
  `shellcheck -S warning`, `doc-paths`, `script-lint`, `git diff --check`;
  backup/PITR runbook reconciled with shipped pgrust
  `pg_checksums`/`pg_controldata`/`pg_waldump` binaries.
- **Not proven / still open:** preflight does not verify online server
  encoding (UTF8-only; requires `psql`/`preflight_upgrade.sh`), installed
  extension behavior, backup/restore/PITR success or RTO/RPO, true power-loss/
  fsync/EIO/ENOSPC, active workload/soak, audit/signing, or HA/fencing.
  Release tarballs still omit `scripts/ops`, `deploy`, `docs/runbooks` and
  official PG18 backup/restore tools (W260); G0/G1/G2/G4 exit gates remain
  open; pgrust remains `v0.4-beta` and not recommended for production.

## W260 update: release tarball operator payload (2026-12-31)

- **Delivered:** `scripts/release/build_release.sh` stages `scripts/ops/`
  (74 files), `deploy/` (43 files), and `docs/runbooks/` (7 files) alongside
  six binaries, `bin/share/`, and top-level docs; rejects payload symlinks and
  missing required preflight/systemd/backup/runbook files; normalizes
  directories 0755, executable files 0755, other files 0644; records
  `payload_dirs: ["deploy", "docs/runbooks", "scripts/ops"]` and layout
  `bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}, deploy/, docs/runbooks/, scripts/ops/`
  in `BUILD_INFO.json`; in-tarball `SHA256SUMS` covers every packaged file.
  `scripts/release/smoke_release_tarball.sh` and both inline
  `.github/workflows/release.yml` smoke steps verify payload directories/key
  files, `BUILD_INFO` layout/payload_dirs, payload checksum entries, absence
  of official PostgreSQL 18 tools (`bin/pg_dump`, `pg_restore`,
  `pg_basebackup`, `pg_verifybackup`), packaged
  `scripts/ops/single_node_preflight.sh --help`, and
  `--json --pgrust-dir <missing>` exit 1 with `tool: single_node_preflight.sh`
  and `metadata.deploy_dir` resolving the unpacked `<root>/deploy`.
  `scripts/release/assemble_release_assets.sh` validates `payload_dirs`/new
  layout and `MANIFEST.txt` notes operator payload plus non-bundled official
  PG18 tools; `test_assemble_release_assets.sh` and
  `test_build_container_image.sh` fixtures updated; container runtime images
  still do not copy payload dirs. New `scripts/release/test_build_release.sh`
  covers offline fixture packaging from a temporary git repo copied from the
  real payload dirs with synthetic binaries/share (layout/modes/file
  counts/bytes, SHA256SUMS verification, BUILD_INFO metadata, packaged
  preflight default tarball `deploy/` resolution, byte-identical rerun, and
  missing-file/symlink/missing-directory negative cases) and is wired into
  `scripts/ci/verify-all.sh --lane script-dry-runs`, `release.yml`, and
  `release-dry-run.yml`. Docs updated (`README.md`, `RELEASE_CHECKLIST.md`,
  `docs/release/{process,release-artifact-validation,supply-chain-baseline,container-signing}.md`,
  `docs/runbooks/operations.md`, `docs/production/{single-node-support-matrix,README,GOALS,verification-gaps}.md`).
- **Validation:** `scripts/release/test_build_release.sh` **87 passed /
  0 failed**; `scripts/release/test_assemble_release_assets.sh` OK;
  `scripts/release/test_build_container_image.sh` 40 checks OK;
  `scripts/release/test_release_container_workflow.py` 54 passed;
  `scripts/release/test_container_signing.sh` 29 passed;
  `scripts/ops/test_single_node_preflight.sh` 238 passed;
  `verify-all.sh --lane script-dry-runs` PASS (new release tests included;
  WALGEN fault shim SKIP on macOS without `/proc/self/fd`); `--lane
  script-lint` PASS (213 scripts `bash -n`, 123 shellcheck, 13 workflow YAML
  + actionlint, 8 workflow-matrix tests, 164/164 action pins, 135 Python
  `py_compile`); `--lane doc-paths` PASS (99 files / 6,457 citations / 6,300
  exist / 157 allowlisted / 0 missing); `--lane security-ratchet` PASS
  (4,476 files / 946 crates, no increase); `git diff --check` clean.
- **Not proven / still open:** offline fixture-only evidence — no real full
  `dist` tarball was rebuilt, uploaded, or live-smoke-tested under the W260
  layout, and no hosted workflow ran. Historical W57/W157/W160/W166 tarball
  measurements are pre-W260 six-binary artifacts without payload and are not
  reused as validation of the new layout. Official PostgreSQL 18
  backup/restore/client tools, `docs/production/`, and repo-only trees
  (`scripts/replication`, `scripts/ci`, `crates/`) are not packaged; some
  packaged `scripts/ops` helpers still expect repo-only paths. Preflight does
  not prove online encoding, backup/RTO/PITR, fsync/power-loss, soak,
  audit/signing, or HA; pgrust remains `v0.4-beta`, `production_supported=false`,
  not recommended for production, with G0/G1/G2/G4 gates open.


## W261 update: real macOS arm64 rebuild + live smoke of the W260 tarball layout (2026-12-31)

- **Delivered / run:** on clean `32d7a0a702ba4290cd8087e6a1041d3947812057`
  (W261 changes only docs on branch `swarm/w261-w260-tarball-live`), ran a
  native macOS arm64 `dist` `main_main/full` build of all six binaries
  (`cargo build --profile dist --locked --offline --target
  aarch64-apple-darwin -p main_main -p initdb -p psql -p pg_controldata_cli
  -p pg_checksums_cli -p pg_waldump_cli --features main_main/full`,
  `PGRUST_BUILD_ID=32d7a0a`, isolated `CARGO_TARGET_DIR`/`TMPDIR`, static RE2
  2021-11-01 prefix + local `pkg-config` shim, `CARGO_INCREMENTAL=0`), finished
  in 6m 46s (`real 406.52 s`), rc 0. Target dir was seeded from a copy-on-write
  clone of the W166 `target/` cache, so this was not a cold build.
- **Packaging / layout:** `scripts/release/build_release.sh` (no
  `--allow-dirty`, `dirty: false`, `source_date_epoch` 1798692037) produced
  `pgrust-0.4-beta-macos-arm64.tar.gz` of **35,358,482 B**, SHA-256
  `b21b44effc6c5dcead761f4ea8672defc6ae4dc374ffd8086edd36f33f8c8e94`, with a
  byte-identical second run (`cmp` OK). `BUILD_INFO.json` is 748 B (SHA-256
  `b54db98a6b82e9f09b46856e26abef38fdc7e9a7ebd7707e5e52a1a44674a936`)
  with `payload_dirs` and the W260 layout. Tar has 1,056 members, single
  top-level root, 1,013 extracted files (1,012 `SHA256SUMS` entries verified
  OK), 43 dirs, 876 `bin/share/` files, payload 124 files (`scripts/ops` 74,
  `deploy` 43, `docs/runbooks` 7), 79 executable files, all dirs 0755 / other
  files 0644, no symlinks, and no official PG18 tools. All six binaries are
  Mach-O arm64 linking only system dylibs (`libc++`, `libiconv`, `libSystem`).
- **Live smoke + standalone preflight:** packaged
  `scripts/release/smoke_release_tarball.sh --version 0.4-beta --platform
  macos-arm64 --build-id 32d7a0a` exited 0 (`SMOKE_OK`): layout/payload/
  checksums/packaged preflight default-deploy/official-tool-absence checks,
  six binaries `--version`/`--help`, fresh `initdb`, `pg_controldata`,
  `pg_checksums` 0 bad/version 1, server `SELECT version()` =
  `PostgreSQL 18.6 (pgrust 0.4-beta, build 32d7a0a) on aarch64-apple-darwin, 64-bit`,
  SQL + columnar assertions, bounded `pg_waldump`, and clean SIGINT shutdown.
  Running the extracted `scripts/ops/single_node_preflight.sh --json
  --pgrust-dir <extracted> --pg-bin /Users/nx3/hb/bin` (official PG 18.7 tools
  on host) without `--deploy-dir` exited 0 with `tool:
  single_node_preflight.sh`, 22 PASS / 2 WARN / 0 FAIL (WARN = omitted optional
  `backup_env`/`data_dir`) and `metadata.deploy_dir` = `<root>/deploy`.
- **Evidence:** outside repo at
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w261-macos-w260-tarball/`
  (`logs/{environment,dist-build,binary-checks,package,package-summary,tarball-inspect,smoke,final-status}.log`,
  `logs/preflight-packed.json`, `out/`, `out-rerun/`, `smoke/extracted/`,
  `validate.sh`). Details also in
  [`../release/release-artifact-validation.md`](../release/release-artifact-validation.md)
  §13 and [`../release/process.md`](../release/process.md).
- **Not proven / still open:** local macOS arm64 only (not Linux x86_64 or
  aarch64 real W260-layout rebuild/smoke, not hosted CI); linker ad-hoc signed
  only — no Developer ID signing/notarization/stapling; no upload/tag/release;
  prebuilt W157/W160/W166 and W168 container artifacts remain pre-W260.
  Official PostgreSQL 18 backup/restore/client tools (host PG 18.7 was passed
  via `--pg-bin`), `docs/production/`, and repo-only trees are still not
  packaged; some `scripts/ops` helpers still need repo-only paths. Preflight
  and tarball smoke do not prove online encoding via preflight alone,
  backup/restore/PITR RTO/RPO, power-loss/fsync/EIO/ENOSPC, active/72h soak,
  external audit, or HA; pgrust remains `v0.4-beta`, `production_supported=false`,
  not recommended for production, with G0/G1/G2/G4 gates open.


## W262 update: real Linux aarch64 + x86_64 rebuild + live smoke of the W260 tarball layout (2026-12-31)

- **Delivered / run:** from clean `cacf4547c72a2b7fe1dbb030bc2f513878c7d838`
  (`main` after W261; W262 commits only docs) in digest-pinned Debian 12
  builder images (`rustc/cargo 1.96.0`) with `--network none`, read-only clean
  `/repo` checkout, and isolated per-arch `CARGO_HOME`/`CARGO_TARGET_DIR` dirs
  under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w262-linux-w260-tarball/`
  (host `~/.cargo` never mounted writable), built all six binaries with
  `cargo build --profile dist --locked --offline --target <triple> ... --features
  main_main/full` (`PGRUST_BUILD_ID=cacf454`). Target dirs were CoW clones of
  W157/W160 target caches, so **not** cold builds; x86_64 ran under `linux/amd64`
  emulation on the arm64 host. Build `time -p` real: aarch64 **552.84 s**,
  x86_64 **803.84 s** (parallel total wall 862 s); both rc 0; all 12 binaries
  ELF64 of the correct machine with max `GLIBC_2.34`.
- **Packaging / SBOM / assembly:** `scripts/release/build_release.sh` without
  `--allow-dirty` (`dirty: false`, `source_date_epoch` 1798694776) produced
  byte-identical reruns (`cmp` OK): `pgrust-0.4-beta-linux-aarch64.tar.gz`
  **36,739,563 B** SHA-256
  `24cb35ca7f46d4b63ef4684fa054bba3547f255689d256000da1ce0e0b19c131` and
  `pgrust-0.4-beta-linux-x86_64.tar.gz` **39,590,690 B** SHA-256
  `4ceead49ded71b13d98e1a1081b95a981ab0e4fb36b4f0aa5cc74bb2f480048b`.
  Fresh `cargo-cyclonedx 0.5.10` source SBOM (1,942,179 B, SHA-256
  `0359c053d0b6ab6e740fa052431fb81de7b3f78e6b960d96606158f0e0249b1f`,
  1,046 components all in 1,162-package `Cargo.lock`) and
  `assemble_release_assets.sh --platform linux-aarch64 --platform linux-x86_64`
  + `--verify-only` + `SHA256SUMS` check all PASS. Both tarballs: 1,056 members,
  1,013 files, 1,012 `SHA256SUMS` entries OK, 124 payload files, 79 executables,
  0 symlinks, all modes 0755/0644, 0 official PG18 tools.
- **Live smoke + preflight against official PG18.7:** packaged
  `smoke_release_tarball.sh` passed (`SMOKE_OK`) for both platforms both in
  digest-pinned `postgres` containers with `--network none --user
  postgres` and in root→`runuser` mode inside builders (live SQL/columnar,
  fresh `initdb`, `pg_controldata`, `pg_checksums` 0 bad/version 1, bounded
  `pg_waldump`, clean SIGINT). Extracted `scripts/ops/single_node_preflight.sh
  --json --pgrust-dir <root> --pg-bin /usr/lib/postgresql/18/bin` inside the
  `postgres` image (official PG **18.7** Debian tools, default `deploy`
  resolution, no `--deploy-dir`) exited 0 on both platforms: **22 PASS / 2 WARN /
  0 FAIL** (`WARN` only omitted `backup_env`/`data_dir`); all nine `tools.pg.*`
  checks and all eight unit/env baseline checks PASS.
- **Evidence / details:** `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w262-linux-w260-tarball/`
  (`README.md`, `logs/`, `out-aarch64`/`out-x86_64` and rerun dirs, `sbom/`,
  `dist/`, `inspect/`), and
  [`../release/release-artifact-validation.md`](../release/release-artifact-validation.md)
  §14 and [`../release/process.md`](../release/process.md). Disposable
  `w262-*` containers all used `--rm` and left 0 containers behind.
- **Not proven / still open:** local Docker evidence on an arm64 host only
  (x86_64 emulated, not native x86_64 host); target caches seeded; no upload,
  tag, draft release, registry push, provenance attestation, or hosted GitHub
  Actions run (`HTTP 422`/disabled); local `dist/` bundle contains only the two
  Linux platforms (W261 macOS tarball not merged into it); Linux binaries are
  unsigned (macOS W261 binaries linker ad-hoc, not Developer ID signed or
  notarized); macOS notarization/signing and provenance remain open. Official
  PostgreSQL 18 tools, `docs/production/`, and repo-only trees are still not
  packaged, and some `scripts/ops` helpers still need repo paths. Preflight and
  tarball smoke do not prove online encoding via preflight alone, backup/PITR
  RTO/RPO, power-loss/fsync/EIO/ENOSPC, active/72h soak, external audit, or HA;
  pgrust remains `v0.4-beta`, `production_supported=false`, not recommended for
  production, with G0/G1/G2/G4 gates open.

## W263 update: packaged operator-payload standalone audit + minimal fixes (2026-12-31)

- **Delivered / run:** extracted the W262 `pgrust-0.4-beta-linux-aarch64.tar.gz`
  tarball under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w263-audit/` and
  ran packaged `scripts/ops/test_*.sh` suites plus Python contract checks in
  the digest-pinned arm64 Debian 12 builder (`--network none
  --platform linux/arm64`, read-only mount, non-root `tester`, Debian `mawk
  1.3.4`). Baseline (28/30 shell suites PASS): `test_preflight_upgrade.sh`
  failed because no-hint share resolution checked only repo
  `crates/bin/initdb/share` and missed packaged `bin/share`;
  `test_wal_archive_crypt.sh` failed on `mawk`'s unsupported ERE interval
  `{64}`; source-tree-dependent Python checks failed in the unpacked tree; HA
  unit `Documentation=` cited unpackaged `docs/production/`; the live
  observability drill had a host-specific default artifact directory.
- **Fixes (payload counts unchanged: 124 files = 74 `scripts/ops` + 43
  `deploy` + 7 `docs/runbooks`):** `scripts/ops/preflight_upgrade.sh` default
  fallback now checks `<root>/bin/share/postgres.bki` before repo share;
  `scripts/ops/test_preflight_upgrade.sh` selects packaged share and adds a
  `share-fallback` case; `scripts/ops/test_wal_archive_crypt.sh` uses
  `length($12) != 64 || $12 !~ /^[0-9a-f]+$/` for POSIX awk;
  `deploy/ha/pgrust-ha.service`/`deploy/ha/README.md`/
  `docs/runbooks/ha-production-deployment.md` remove the unpackaged
  `Documentation=` entry and mark repo-only docs, with
  `scripts/ha/check_ha_units.sh`/`test_ha_systemd_units.sh` updated to require
  exactly the packaged runbook; `scripts/ops/test_memory_views.py`,
  `scripts/ops/test_monitoring_dashboards.py`, and
  `deploy/monitoring/tests/test_dashboards.py` emit explicit repo-only SKIP
  (exit 77; JSON `status: SKIP`; `unittest skipTest`) only when run from a
  packaged layout (`BUILD_INFO.json` present, `Cargo.toml` absent) missing
  source inputs while retaining full checks in repository checkouts;
  `deploy/monitoring/live_observability_drill.sh` requires
  `--artifact-dir`/`PGRUST_ARTIFACT_DIR` for `--check`/`run` and no longer
  defaults to a `/Users/...` path (`deploy/monitoring/README.md` example
  neutralized). `scripts/release/test_build_release.sh` adds packaged
  assertions and grows **87→93 passed / 0 failed**.
- **Re-verification on overlaid unpacked tree, same builder:** **29/29**
  packaged `scripts/ops/test_*.sh` suites PASS (30th file
  `test_offsite_worm_fixture_provider.sh` is a fixture provider helper);
  `test_wal_archive_crypt.sh` **182 passed / 0 failed**;
  `test_preflight_upgrade.sh` passes including `share-fallback`;
  `test_single_node_preflight.sh` **238 passed / 0 failed**; packaged
  `test_memory_views.py` SKIP exit 77; `test_monitoring_dashboards.py --json`
  SKIP exit 77 and `--self-test` **10 passed / 0 failed**; packaged
  `deploy/monitoring/tests` unittest **17 tests OK (skipped=1)**. Local repo
  checks keep full results (`memory-views contract: OK` 103 checks; monitoring
  contract PASS; `test_observability_live_drill.sh` 13/0;
  `test_build_release.sh` 93/0; script-lint/doc-paths/security-ratchet PASS).
  Log `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w263-verify/container-standalone.log`.
- **Not proven / still open:** audit/fixture work only — no tarball rebuild, so
  W261/W262 artifacts retain pre-W263 payload files; no upload/tag/release/
  hosted CI/signing; official PostgreSQL 18 tools, `docs/production/`,
  `scripts/replication/`, `scripts/ci/`, `crates/` remain unpackaged and some
  helpers/tests still require a repository checkout; no new production, HA,
  power-loss, soak, or data-safety evidence; pgrust stays `v0.4-beta`,
  `production_supported=false`, G0/G1/G2/G4 gates open.


## W264 update: rebuilt W260/W263/W264 payload tarballs + standalone audit helper (2027-01-01)

- **Delivered / run:** from clean `755441d3c78d09b5de9d281e3933e45911cb5582`
  (W264 adds repo-only `scripts/release/check_packaged_payload.sh` and
  `scripts/release/test_check_packaged_payload.sh`, grows
  `scripts/release/test_build_release.sh` **93→94 passed / 0 failed**, wires
  the negative tests into `verify-all.sh --lane script-dry-runs`, and
  neutralizes repo-only markdown links in
  `docs/runbooks/backup-restore-pitr.md` / `ha-production-deployment.md`; no
  Rust/`Cargo.lock` change), rebuilt all three W260-layout tarballs locally
  with `PGRUST_BUILD_ID=755441d`, `source_date_epoch=1798777314`
  (`2027-01-01T04:21:54Z`), `dirty: false`, byte-identical reruns, and
  CoW-seeded W262/W261 target caches (not cold builds): macOS arm64 native
  `real 710.22 s`; Linux Debian 12 builders (`w168-arm64-builder:rust1.96`
  native arm64 `real 758.20 s`; `w160-x86-builder:rust1.96` `linux/amd64`
  emulation `real 1171.72 s`; parallel wall 1238 s) with `--network none`
  and isolated caches; all 12 Linux binaries max `GLIBC_2.34`; macOS six
  Mach-O arm64 linking system dylibs only (linker ad-hoc, not Developer ID/
  notarized).
- **Artifacts / SBOM / assembly:** `pgrust-0.4-beta-macos-arm64.tar.gz`
  **35,361,001 B** SHA-256
  `9630049794d1bfc094eab7e15ee452b9bf9f04f8ccfecbdd762d79611b48668d`;
  `pgrust-0.4-beta-linux-aarch64.tar.gz` **36,740,222 B** SHA-256
  `46c968b9873dfc7a6fb9e48febe4d5498c7d91b52bb01482d142bac5e8dc2ac0`;
  `pgrust-0.4-beta-linux-x86_64.tar.gz` **39,596,524 B** SHA-256
  `272aae36809d89626528de43dcdb24b95c01f229ac1086dd0532084cee344788`.
  Each: 1,056 members, 1,013 files + 43 dirs, 1,012 `SHA256SUMS` entries OK,
  124 payload files (74 `scripts/ops`, 43 `deploy`, 7 `docs/runbooks`), 876
  `bin/share` files, 79 executables, 0 symlinks, 0 wrong modes, 0 official
  PG18 tools. Fresh `cargo-cyclonedx 0.5.10` source SBOM 1,942,179 B SHA-256
  `fc9c00e80da8a1a9de689de2742014305e8ab9dd4b78fc05bda8a7d1d469d95e`
  (CycloneDX 1.5, 1,046 components, all in 1,162-package `Cargo.lock`);
  Linux `assemble_release_assets.sh`, `--verify-only`, and `SHA256SUMS`
  check PASS (`SHA256SUMS` SHA-256
  `506953e55cbb99e8686f46946cc020accc914f5f3bbace4a7a4abc80a3bf141c`).
- **Smoke / preflight / standalone audit:** packaged
  `smoke_release_tarball.sh` PASS `SMOKE_OK` (macOS host; Linux in
  digest-pinned `postgres` `--network none --user postgres` containers and
  root→`runuser` builders; `build 755441d` on each triple). Extracted
  preflight 22 PASS / 2 WARN / 0 FAIL on all three (only omitted optional
  `backup_env`/`data_dir`; Linux `--pg-bin /usr/lib/postgresql/18/bin` all
  nine official PG18.7 `tools.pg.*` checks PASS, default
  `/opt/pgrust-extract/deploy`; macOS host PG18.7, default
  `<extracted>/deploy`). New repo-only audit helper on fresh extracted trees:
  Linux aarch64 full **41 passed / 0 failed** and x86_64 full
  **41 passed / 0 failed** in matching builders as non-root `tester` (each includes
  all 29 packaged shell suites + Python repo-only SKIP semantics);
  macOS static `--skip-shell-suites` **12 passed / 0 failed**.
- **Evidence / details:**
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w264-rebuild-payload/`
  (`logs/`, `out-*` + reruns, `inspect/`, `sbom/`, `dist-linux/`, `smoke/`),
  `docs/release/release-artifact-validation.md` §16,
  `docs/release/process.md`; all `w264-*` containers used `--rm`.
- **Not proven / still open:** local host/Docker evidence only (x86_64
  emulated, target caches seeded from W262/W261, macOS linker ad-hoc not
  Developer ID/notarized); no upload, tag, release, registry push, signing/
  notarization, provenance attestation, or hosted Actions run; official
  PostgreSQL 18 tools, `docs/production/`, `scripts/replication/`,
  `scripts/ci/`, `crates/` remain unpackaged (packaged root README still
  references repo-only docs; link audit scope is `docs/runbooks`/`deploy`);
  some helpers remain repo-only; no new production/HA/backup/power-loss/
  soak/data-safety proof; pgrust stays `v0.4-beta`,
  `production_supported=false`, G0/G1/G2/G4 gates open.

## W265 update: online single-node preflight + real systemd PID1 single-node live drill (2027-01-01)

- **Delivered (preflight `--online` + PG_VERSION correction):**
  `scripts/ops/single_node_preflight.sh` gains opt-in `--online` (default
  behavior unchanged and still offline/read-only): one read-only `SELECT`
  batch via official PG18 `psql -X -w -A -t -F '|' -v ON_ERROR_STOP=1`
  (default host `/run/pgrust`, port 5432, user `postgres`, db `postgres`;
  `$PGHOST`/`$PGPORT`/`$PGUSER`/`$PGDATABASE` or `--online-host/-port/-user/-db`
  overrides; no password on argv, no credential printing) recording nine
  `online.*` checks — `connection`, `version` (`version()` contains
  `PostgreSQL 18.6` and `pgrust 0.4-beta`), `server_version` (18.6/180006),
  `encoding` (`server_encoding=UTF8` + zero non-UTF8 databases), `checksums`
  (`data_checksums=on`), `recovery` (`pg_is_in_recovery()=false`), `io_method`
  (`sync`), `max_stack_depth` (`60000`/`60000kB`), `ha_lease`
  (`pgrust.ha_lease_file` unset); JSON metadata adds
  `online`/`online_host`/`online_port`/`online_user`/`online_db`. **W265
  correctness fix:** pgrust `initdb` writes the major-version marker `18` to
  `PG_VERSION` (18.6 compatibility lives in `PGRUST_FORMAT`
  `pg_compat_version=18.6`, and `preflight_upgrade.sh` already used major
  18); W259's `data_dir.pg_version` check/fixture/docs wrongly expected
  `18.6` and now expect `18` with the failure message naming both markers.
  Offline `scripts/ops/test_single_node_preflight.sh` grows to **317 passed /
  0 failed** (new online PASS/FAIL/JSON/metadata/argument cases and corrected
  PG_VERSION fixture/expectations) and stays wired into
  `scripts/ci/verify-all.sh --lane script-dry-runs`.
- **Delivered (repo-only systemd live drill + offline tests):**
  `scripts/ci/single_node_systemd_drill.sh` (not packaged in tarballs) runs
  the single-node deployment shape root-only in a disposable Linux
  systemd-PID1 container/VM: preconditions (root/Linux/systemd `status/--version`/`systemctl is-system-running`/Docker marker unless
  `--allow-non-container`), tarball extract to `/opt/pgrust` (refuses existing
  install unless `--replace-install`), `postgres` account + 0700 PGDATA /
  0750 logs / 0755 socket dirs, pgrust `initdb`, `pgrust.service` + env
  example install + ephemeral 0600 secret metadata files (contents never
  logged), offline `--strict --json` preflight, systemd enable/start +
  `systemctl show` unit properties, online preflight JSON (non-strict
  because `data_dir.running` is the one expected WARN), heap + pgrcolumnar
  tables, official PG18 `backup_logical.sh --encrypt none` +
  `restore_drill.sh --mode local`, SIGHUP reload, `kill -9` MainPID crash
  restart RTO, stop/start RTO, final stop + `pg_checksums --check`; writes
  `report.json` and logs, optional `--preflight-script` overlay for
  validating an updated preflight against an older tarball payload (recorded
  in `metadata.preflight_script_overlay`/`installed_preflight`). Offline
  `scripts/ci/test_single_node_systemd_drill.sh` **74 passed / 0 failed**
  (usage/`--plan`/input validation/fake non-root/non-Linux refusals, no host
  mutation) wired into `--lane script-dry-runs`; `bash -n`/`shellcheck -S
  warning` clean. The offline suite count for single-node preflight in the
  verify-all help text is updated to 317 plus 74 drill cases.
- **Live validation (local disposable privileged arm64 container):** ran
  `scripts/ci/single_node_systemd_drill.sh` with `--replace-install` inside
  a `--network none --privileged --cgroupns=host` container (image
  `db1798deaaef...` based on Debian 13 trixie + official PG 18.7,
  systemd 257.13 PID1, `/.dockerenv` present, postgres uid/gid 999) using
  the W264 Linux aarch64 tarball (36,740,222 B, SHA-256
  `46c968b9873dfc7a6fb9e48febe4d5498c7d91b52bb01482d142bac5e8dc2ac0`,
  `build 755441d`, pre-W265 payload) plus the W265 preflight overlay
  (SHA-256 `7d5738e7...b71412`) via `--preflight-script`: **18 PASS / 0
  FAIL** (`SINGLE_NODE_SYSTEMD_DRILL_RESULT=PASS`, report `generated_at_utc`
  `2027-01-01T06:41:16Z` (run window `06:41:02Z`–`06:41:16Z`, drill script SHA-256 `562bfa4b...5fad13c8`)). Measured fixture details:
  install/extract + `postgres` uid 999 + dirs 0700/0750/0755; pgrust `initdb`
  UTF8/no-locale/default checksums with `PG_VERSION=18` and `PGRUST_FORMAT`
  `pg_compat_version=18.6` (PGDATA `700 postgres:postgres`); offline
  preflight strict **37 PASS / 0 WARN / 0 FAIL**; systemd start to SQL-ready
  **222 ms** (`MainPID=1009`; `ActiveState=active`, `User=postgres`,
  `Restart=on-failure`, `OOMScoreAdjust=-500`/proc `-500`,
  `LimitSTACK=67092480`, `LimitNOFILE=131072`, `TasksMax=65536`,
  `MemoryDenyWriteExecute=no`, `ProtectSystem=strict`); online preflight
  **45 PASS / 1 expected WARN (`data_dir.running` postmaster.pid) / 0 FAIL**
  with 9/9 `online.*` PASS; live `version()` = `PostgreSQL 18.6 (pgrust
  0.4-beta, build 755441d) on aarch64-unknown-linux-gnu, 64-bit`,
  server_version 18.6/180006, UTF8, checksums on, `io_method=sync`,
  `max_stack_depth=60000kB`, not in recovery, HA lease unset; database
  `appdb` heap `public.items` `42|903` (count|sum) and `pgrcolumnar`
  `public.col_items` `1000|1001000`; official PG18 `backup_logical.sh
  --encrypt none` OK in 139 ms (`appdb_20270101T064105Z.dump` 6,179 B,
  SHA-256 `e4cee7bb...eefbcc`, mode 0600, sidecars verified); native PG18
  `restore_drill.sh --mode local` `RESTORE_DRILL_OK` in 3,871 ms (tables=2,
  verify_sql=2); SIGHUP reload kept MainPID 1009; `kill -9` MainPID
  1009 -> 2467 in **5,709 ms** (`NRestarts=1`, backup age 4,950 ms at crash,
  post-backup row persisted `items=43|946`, backup restore point unchanged
  `items=42`); `systemctl stop` to inactive **39 ms** (postmaster.pid
  removed) + start to SQL-ready **224 ms** (`MainPID=2573`, rows persisted);
  final stop; `pg_checksums --check` `Files scanned: 1257 Blocks scanned:
  3838 Columnar files scanned: 5 Bad checksums: 0 Bad columnar files: 0 Data
  checksum version: 1`. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w265-single-node-live/`
  (`artifacts/pgrust-single-node-drill/{report.json,BUILD_INFO.json,
  environment.txt,logs/,preflight-offline*,preflight-online*,backup/}`,
  `logs/drill-run.log`, `run-env.txt`, `container-env.txt`,
  `container-post-state.txt`, `pgdata-markers.txt`, `inputs.txt`); the
  disposable `w265-single-node-drill` container was removed (`docker ps -a`
  shows none).
- **Not proven / still open:** live drill is a single local privileged arm64
  container run (not a real host/VM, non-privileged systemd, or x86_64), and
  it used the W264 tarball (pre-W265 payload) with the W265 preflight
  supplied as an overlay — W264 tarballs/reports are **not** claimed to
  contain W265 changes; the drill is repo-only and not shipped in tarballs.
  Restore proves only native PG18 logical restore into a disposable PG18
  cluster (not restore into pgrust, no PITR/WAL archiving/encryption/offsite,
  no production RPO/RTO claim); crash/stop-start timings are a small fixture
  on a container overlay filesystem, not power-loss/fsync/ENOSPC proof, workload/OLTP/soak
  evidence, HA/fencing, signing/notarization, external audit, hosted CI, or
  production readiness. Existing G0/G1/G2/G4 gates stay open; pgrust
  remains `v0.4-beta`, `production_supported=false`, not recommended for
  production; native PostgreSQL 18 remains the source of truth.

## W266 update: rebuilt W265-payload tarballs and overlay-free systemd single-node live drill (2027-01-01)

- **Delivered (tarballs contain W265 payload natively):** built all three
  release tarballs from clean detached commit
  `ebf0b68864c88331d75811328118b5e87caf5fa4` (`dirty: false`,
  `PGRUST_BUILD_ID=ebf0b68`, `source_date_epoch=1798786486` =
  `2027-01-01T06:54:46Z`, `CARGO_INCREMENTAL=0`, CoW-cloned target caches from
  W264, `--network none` Linux builders, isolated `CARGO_HOME` so host
  `~/.cargo` was not used). No script changes were needed before the build;
  the W266 repository commit only touches repo-only docs, so the 124-file
  operator payload in the repository stays byte-identical to the tarballs.
  - macOS arm64: 35,367,295 B, SHA-256
    `b01583251b1422fb9b79e0707d2d300e68cc7af431d3995c450afc7274499df1`,
    sidecar `0feefa69eb0680e0919fd64bcb894ae0499a68483b7116a846b407e869b5ee74`,
    `BUILD_INFO.json` 748 B SHA-256
    `0f44f546376dddb66a1f073a63ec4f02f86b6b876fcf57852569e3edea092982`
    (native host `dist` cargo `real 894.31 s`).
  - Linux aarch64: 36,748,607 B, SHA-256
    `bbe24693be5219b2736ff8f585992b21cd1bddaa0f26c21399abac2e16cea2d6`,
    sidecar `b6f84863f64e86c435160a44a461b7b1bf1b9908acd59e4ff27a3798117ec54d`,
    `BUILD_INFO.json` 755 B SHA-256
    `cd97e0e8216667a0d9d3e5faf6c74ce976541780d047d3645b575c3327e2f4e5`
    (Debian 12 builder `--network none`, cargo elapsed 1072 s).
  - Linux x86_64: 39,598,129 B, SHA-256
    `1cec903c4db7219e7d548fad24d6cdf189e5493479074d12f89b2a621de8cd65`,
    sidecar `994484ad4a223edbf6076d03a7c4cec63a9d5502c4d00605de9912bee6e4459`,
    `BUILD_INFO.json` 753 B SHA-256
    `0d33f209c376db829f28481c2523a0970d02aed346a4dd16f9c45e1c9943af1b`
    (`linux/amd64` emulation, cargo elapsed 1358 s). Linux parallel wall
    1426 s; full build+validation wall 3418 s; all 12 ELF64 binaries max
    `GLIBC_2.34`; macOS binaries linker ad-hoc signed only.
  - All three: byte-identical rerun `cmp` OK; 1,056 members, 1,013 files +
    43 dirs, 1,012 in-tarball `SHA256SUMS` verified, 124 payload files
    (74 `scripts/ops`, 43 `deploy`, 7 `docs/runbooks`), 876 `bin/share`
    files, 79 executables, 0 symlinks, 0 wrong-mode entries, 0 official PG18
    tools; `smoke_release_tarball.sh` PASS `SMOKE_OK` (`build ebf0b68`,
    banners per target triple); extracted preflight 22 PASS / 2 WARN / 0 FAIL
    on all three against official PostgreSQL 18.7 (`18.7 (Homebrew)` macOS,
    `18.7 (Debian 18.7-1.pgdg13+5)` Linux).
  - W265 payload provenance inside all three trees: blob SHA-256 equals
    `git show ebf0b68:<path>` for `scripts/ops/single_node_preflight.sh`
    `7d5738e7f321e14a0485e03c30e5f2b36bd30a306424e494b1da498839b71412`
    (the same SHA W265 overlaid), `scripts/ops/test_single_node_preflight.sh`
    `5733c1a807a46523859641b431047721d07f67049a9c97081b0e56844ccc4cde`,
    `docs/runbooks/operations.md`
    `57dbf2d545a08f8b64881e08ade7a164ce3d46ad399d7454aa69182523f68514`,
    `docs/runbooks/backup-restore-pitr.md`
    `db2cec24320ccf9db2b0efa9349d5ecce16836b9e4a7c89dd0cf4641cd618c5f`;
    `BUILD_INFO.json` commit `ebf0b68...`, `dirty: false`.
  - Fresh source SBOM: `pgrust-0.4-beta-source.cdx.json` 1,942,179 B SHA-256
    `f2f1e9af33b58939f71a96665db2fa861bd00b4cd25c033eab6fbdd3a81a9979`,
    CycloneDX 1.5, 1,046 components; `Cargo.lock` unchanged SHA-256
    `34427d437fd92f2ffa01d54748118b32085bae21eef6ecc5233156db03fa109c`
    (1,162 packages). `assemble_release_assets.sh` + `--verify-only` +
    `shasum -a 256 -c SHA256SUMS` PASS (`dist-linux/SHA256SUMS` SHA-256
    `86ceb0b973b2efbb7125d5e2a773fc9242be0cc5258813fbebd72603914a4cf5`,
    `MANIFEST.txt` 1,148 B SHA-256
    `af6f9620d0cee82ebbb07074c2ef14c38b0eee686b7dd485cafe7a2830ca695d`).
  - `scripts/release/check_packaged_payload.sh` on fresh extractions: Linux
    aarch64 **41 passed / 0 failed** and Linux x86_64 **41 passed / 0
    failed** (all 29 packaged shell suites, including the updated 317-case
    `test_single_node_preflight.sh`, run as non-root `tester`), macOS
    `--skip-shell-suites` **12 passed / 0 failed**.
- **Delivered (overlay-free systemd live drill):** repo-only
  `scripts/ci/single_node_systemd_drill.sh` (SHA-256 unchanged
  `562bfa4b...5fad13c8`) ran in a disposable privileged arm64 Debian 13
  container (systemd 257.13 PID1, `--network none`, official PG18.7,
  image `w238-systemd-prune:local` `db1798deaaef...`, `--replace-install`)
  against the W266 Linux aarch64 tarball with **no `--preflight-script`**
  (`report.json` `preflight_script_overlay: ""`,
  `installed_preflight: /opt/pgrust/scripts/ops/single_node_preflight.sh`,
  `install.extract` `preflight=bundled`): **18 PASS / 0 FAIL**
  (`SINGLE_NODE_SYSTEMD_DRILL_RESULT=PASS`, run window
  `2027-01-01T08:32:44Z`–`08:32:58Z`, `generated_at_utc`
  `2027-01-01T08:32:58Z`). Measured: offline preflight strict 37 PASS / 0
  WARN / 0 FAIL; systemd start to SQL-ready **221 ms** (`MainPID=1008`,
  `LimitSTACK=67092480`, `LimitNOFILE=131072`, `TasksMax=65536`,
  `OOMScoreAdjust=-500`, `Restart=on-failure`, `ProtectSystem=strict`);
  online preflight **45 PASS / 1 expected WARN (`data_dir.running`) / 0
  FAIL** with 9/9 `online.*` PASS; live `version()` = `PostgreSQL 18.6
  (pgrust 0.4-beta, build ebf0b68) on aarch64-unknown-linux-gnu, 64-bit`,
  server_version 18.6/180006, UTF8, checksums on, `io_method=sync`,
  `max_stack_depth=60000kB`, not in recovery, HA lease unset; heap
  `public.items` `42|903` + `pgrcolumnar public.col_items` `1000|1001000`;
  official PG18 `backup_logical.sh --encrypt none` 6,179 B / 180 ms / mode
  0600 (`appdb_20270101T083247Z.dump`, SHA-256
  `3de5e9e020d62049749c9784e0f6ae5b38b9970727c10288c30ca02ec4f91644`,
  sidecars verified); native PG18 `restore_drill.sh --mode local`
  `RESTORE_DRILL_OK` 3,289 ms (tables=2, verify_sql=2); SIGHUP reload kept
  `MainPID=1008`; `kill -9` crash restart 1008→2465 in **5,671 ms**
  (`NRestarts=1`, backup age 4,364 ms at crash, post-backup row persisted
  `items=43|946`, restore point remains backup rows=42); `systemctl stop`
  117 ms + start to SQL-ready 228 ms (`MainPID=2569`, rows persisted);
  final `pg_checksums --check` 1,257 files / 3,838 blocks / 5 columnar /
  0 bad / data checksum version 1. Bundled
  `/opt/pgrust/scripts/ops/single_node_preflight.sh` SHA-256 equals the repo
  commit blob (`7d5738e7...`), and the bundled
  `/opt/pgrust/scripts/ops/test_single_node_preflight.sh` run as
  `postgres` printed **317 passed / 0 failed**
  (`bundled-preflight-selftest.log`). Note: the bundled preflight test must
  run as a non-root user — preflight intentionally rejects root-owned
  secret/PGDATA fixtures; invoking it as root fails 38 fixture assertions by
  design. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w266-rebuild-payload/` and
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w266-single-node-live/`;
  disposable container removed.
- **Not proven / still open:** same as W264/W265 — local macOS arm64 host +
  Docker evidence only (x86_64 emulated, seeded target caches, macOS linker
  ad-hoc only); no upload/tag/GitHub Release/registry/signing/notarization/
  provenance/hosted Actions run; official PostgreSQL 18 tools,
  `docs/production/`, `scripts/replication/`, `scripts/ci/`, `crates/`, and
  the repo-only drill remain unpackaged; live drill is one local privileged
  arm64 container small fixture (not a real host/VM, non-privileged systemd,
  x86_64/native host, workload/scale/soak, power-loss/fsync, HA/fencing);
  restore is native PG18 logical restore only (not pgrust, no PITR/WAL
  archiving/encryption/offsite, no production RPO/RTO claim); G0/G1/G2/G4
  plus 72h G3 soak gates stay open; pgrust remains `v0.4-beta`,
  `production_supported=false`, not recommended for production; native
  PostgreSQL 18 remains the source of truth.
