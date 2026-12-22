# Fault-Injection Crash/Data-Safety Matrix (G1)

Status: native PostgreSQL 18 reference drill harness wired into the nightly
`native-pg18-drills` job. The pgrust fault-injection path is explicitly gated
and experimental; the original macOS dev-build run is recorded in
`docs/production/fault-injection-pgrust-results.md` (4 PASS, 0 FAIL, 4 SKIP).
W44 added real Linux privileged-container `enospc` and `eio` drills (native
PG18 7 PASS / 0 FAIL / 1 SKIP with privileged lab tools; pgrust Linux
fast-profile 6 PASS / 0 FAIL / 2 SKIP — still experimental); see
`docs/production/fault-injection-lab.md`. W109 fixed the EIO harness
restore/settle path and live-reran `eio` on a current pgrust fast-profile
artifact and native PG18.7 (both PASS; pgrust crash supervisor now observed
exiting rc=1 with typed `postmaster.pid` EROFS FATAL, recovering rows 1,3).
W114 added a deterministic one-shot LD_PRELOAD `fsync`/`fdatasync` EIO
error-return lane (`fsync` mode) and live-exercised it on native PG18.7 and the
`w109-current` pgrust artifact. The injection fired (client rc=2/PANIC, crash
recovery, committed row 1 survived) but the failed row 2's already-written WAL
record was replayed/visible after restart, so the mode returns explicit
**SKIP** (not PASS) and does not close fsync/power-loss. pgrust results are
**not production evidence**; true power-loss/silent-loss, torn writes, pgrust
pending-checkpoint interruption, release/x86_64 builds, and crash artifacts
remain **NEEDS-VERIFICATION**.

Related: `docs/production/GOALS.md` (G1), `scripts/ops/fault_injection_drill.sh`,
`docs/production/fault-injection-lab.md`,
`docs/production/fault-injection-pgrust-results.md`,
`scripts/ci/native-pg18-drills.sh`, `.github/workflows/nightly.yml`,
`docs/runbooks/backup-restore-pitr.md`, `docs/runbooks/operations.md`, and
`docs/production/verification-gaps.md`.

## 1. What runs

`scripts/ops/fault_injection_drill.sh` starts disposable PostgreSQL 18 clusters
under a short `mktemp` run directory, with `initdb --data-checksums`, trust auth
on private Unix sockets only, `listen_addresses=''`, non-default ports
(`55450`-`55457` by default), `fsync=on`, and `synchronous_commit=on`. It never
touches an existing data directory and cleans up its own processes and run
directory unless `--keep` is given.

Every mode prints a structured line (`[PASS]`/`[SKIP]`/`[FAIL] <mode> ...`) and
the run writes markdown (`--report`) and JSON (`--json-report`) summaries. The
script supports `--modes` filtering (aliases: `torn_page` for
`page_corruption`; `all`), `--timeout`, `--work-dir`, `--port-base`,
`--dry-run`/`--check`, `--keep`, and `--pg-bin`. Exit codes: `0` success
(including `PASS_WITH_SKIPS`; explicit SKIPs are never counted as PASS), `1`
runtime/validation failure, `2` usage error, `3` pgrust path gated.

When run as root (the default `postgres:18` container user), it re-execs as the
`postgres` user via `runuser`/`gosu`, matching `scripts/ci/native-pg18-drills.sh`.

## 2. Failure-mode matrix

| Mode | Injected failure (disposable PG18 cluster) | Assertions and invariants | Open caveats / gating |
|---|---|---|---|
| `kill9` | Seed table, explicit `CHECKPOINT`, commit a post-checkpoint row, hold an uncommitted row in an open transaction, then `SIGKILL` (`kill -9`) the postmaster and every child process. Restart on the same data dir. | Every child (backends, checkpointer, io workers) is dead after the crash; restart recovery runs; committed rows `1,2` are present; uncommitted row `3` is absent; server log shows crash-recovery (`database system was interrupted` / `redo starts at`). Invariant: committed not lost, uncommitted not visible. | Native PG18 postmaster process model; pgrust single-process/thread architecture is different. |
| `page_corruption` (alias `torn_page`) | Create a 5,000-row table (~1.2 MB heap), cleanly shut down, zero 64 bytes inside heap block 1 of the resolved relation file with data page checksums enabled, restart. | Server starts; `SELECT count(*)` fails nonzero with `invalid page in block 1 of relation ...`; server log contains `page verification failed, calculated checksum ... but expected ...`. A silently returned row count is a FAIL. | Simulates a corrupt/torn page on disk after shutdown, not a mid-write torn page or power loss; checksum detection is verified, not page repair. |
| `wal_truncate` | Seed/checkpoint, commit a post-checkpoint transaction, crash with `kill -9` + children, locate the WAL segment containing the checkpoint record and truncate that segment just past the checkpoint record start (destroying the checkpoint record), restart. | Startup must exit nonzero (observed `PANIC: could not locate a valid checkpoint record at ...` / `could not read from WAL segment`); a server that starts is a FAIL. Invariant: missing/corrupt checkpoint WAL is reported, not silently accepted. | Tail-only truncation can instead stop recovery at the last valid record and start with later commits missing (see §7); this mode intentionally cuts through the checkpoint record to assert reported startup refusal. |
| `wal_corruption` | Same checkpoint/seeded cluster, crash, overwrite 64 bytes inside the post-checkpoint WAL stream (`checkpoint offset + 2000`), restart. | Either startup exits nonzero with a WAL checksum/magic/record error (accepted), or startup succeeds only if the log reports `incorrect resource manager data checksum in record ...` (or equivalent WAL corruption error) and the table contains only the pre-checkpoint seed (`count=1`, post-checkpoint transaction invisible; `id=2` absent). Starting with the full post-checkpoint transaction or without a corruption report is a FAIL. | On PG18.7, non-checkpoint WAL record corruption is detected, logged, and redo stops; the server can then start from the pre-corruption state (data after the corrupted record is lost). This is detection + safe non-visibility of the incomplete transaction, not full recovery of the damaged WAL. |
| `checkpoint_interrupt` | Seed/checkpoint, commit 499 more rows, open an uncommitted row `9999`, freeze the checkpointer (native: `SIGSTOP` the checkpointer child; pgrust: test-only `PGRUST_TEST_CHECKPOINT_HOLD` env hook parks the in-process checkpointer thread before it consumes the request/start flags and writes a marker file), issue `CHECKPOINT` asynchronously, verify the request is pending and no new checkpoint starts/completes while frozen, then `SIGKILL` the postmaster and all children (including the stopped checkpointer). Restart without the hold env. | Native: checkpointer observed in stopped state `T`. pgrust: baseline hold released via release file (marker seq=1 cleaned), pending hold marker seq=2 present and `CHECKPOINT` still blocked; pending `CHECKPOINT` does not complete before the crash; all children die; restart recovers exactly 500 committed rows and zero uncommitted rows (`9999` absent); crash-recovery log present. Invariant: committed not lost, uncommitted not visible across an interrupted pending checkpoint. | Deterministic pending-checkpoint interruption (freeze checkpointer before the checkpoint runs), not a mid-write crash or fsync failure. pgrust hook is test-only (inert when env unset, bounded timeout, fail-open, no state mutation); old pgrust binaries without the hook are explicit SKIP. |
| `enospc` | Fill a dedicated 64 MB (48–1024 MB) tmpfs to real ENOSPC: seed committed row + CHECKPOINT, fill with `dd` until ENOSPC, large write tx, temp/sort query, partially-fitting atomic tx with 256 KB headroom, free filler, restart and verify+commit. Auto-mounts tmpfs when run as root in a privileged container (or `--enospc-dir` pre-mounted); explicit SKIP when no small mount is available. | Fill hits ENOSPC; failed tx reports space error and is not committed/visible; temp sort fails cleanly; small row in an atomic tx rolls back when the following insert hits ENOSPC; server stays up or is recovered on restart; committed rows survive with no corruption/WAL errors; post-free commit survives. See `fault-injection-lab.md` for real native PG18 and pgrust PASS evidence. | Privileged/root or pre-mounted small tmpfs needed; unprivileged `postgres:18 --network none` stays explicit SKIP. |
| `eio` | Privileged loop-backed ext4 over dm-linear; switch dm target to `error` while running, fail `BEGIN; INSERT; COMMIT` with EIO/PANIC, stop/restore linear+remount, restart and verify. Auto-provisioned as root with `dmsetup`/`losetup`/`mkfs.ext4`; explicit SKIP otherwise. W109 restore retries/lazily unmounts after holder drain, uses `dmsetup suspend --nolockfs --noflush`, and keeps `helper.log`; mode waits a bounded settle window for crash-restart before declaring a server alive. | Injected EIO fails the transaction nonzero with EIO/read-only/PANIC evidence; failed row not committed; server abort/crash-restart must settle (PG18 postmaster rc=134; pgrust W109 current artifact: backend signal 6, supervisor crash-restart, typed `FATAL: could not remove old lock file "postmaster.pid": Read-only file system`, supervisor rc=1; harness asserts nonzero exit + typed postmaster.pid EROFS/EIO FATAL for pgrust). W102 also adds strict readiness/write FATAL + Recheck EROFS/EIO invalid (unit-tested; live EIO hits the pre-existing stale-lock removal FATAL first, so strict write path is not separately live-distinguished). After restore/remount restart recovers only committed row 1, failed row 2 absent, post-recovery row 3 committed (final rows 1,3). Live PASS for native PG18.7 and pgrust `7b966c5883` in `fault-injection-lab.md` / `fault-injection-pgrust-results.md`. | Static whole-device dm-error, not timed/flaky/torn writes; ext4 remounts read-only; dm-flakey/dm-flonum unavailable in Docker Desktop container. Never run concurrently against one Docker VM. |
| `fsync` | One-shot LD_PRELOAD `fsync_fault_shim.c` interposes `fdatasync`/`fsync` on descriptors under `pg_wal/`; after seeding row 1 + `CHECKPOINT`, arms one trigger and runs `BEGIN; INSERT row 2; COMMIT;`. Returns `-1/EIO` on the WAL flush without calling the real sync; later syncs recover normally. Explicit SKIP when not Linux, `/proc/self/fd` missing, no C compiler, or server not dynamically linked. | COMMIT must fail nonzero with no `COMMIT` success line and sync-error/PANIC evidence (`PANIC: could not fdatasync ... Input/output error`); server must PANIC and crash-restart/recover (or controlled nonzero exit then manual restart) with crash-recovery log; committed row 1 must survive; failed row 2 must be **absent** for PASS; post-recovery row 3 + `CHECKPOINT` commits and final rows exact. Live runs on native PG18.7 and experimental pgrust `w109-current` (`7b966c5883`) injected EIO/fired/panicked/recovered but **row 2 was replayed/visible** (WAL record written before failed sync; ambiguous commit outcome, not silent success), so mode returned explicit **SKIP** with full evidence in `fault-injection-lab.md` §4.1, not PASS; unprivileged `postgres:18` no-compiler also explicit SKIP. | Error-return injection only: does NOT model lost unsynced pages, torn/partial writes, reordered writes, or a true power cut; those need dm-flakey/dm-flonum or a dedicated VM/hardware power-cut runner. Does not prove failed transaction absent after restart on a live kernel (WAL replay observed). |

## 3. Validated local results (native PostgreSQL 18)

Validated on 2026-12-22 using Docker `postgres:18` (PostgreSQL 18.7 Debian
`18.7-1.pgdg13+5`, image digest
`sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529ef48637fae579`)
with `--network none`, `--user postgres`, `--tmpfs /tmp:rw,exec,nosuid,nodev,size=512m`,
read-only repo mount, and a writable `/out` mount.

Standalone fault drill (all default modes) completed in **4-5 s**:

| Mode | Result | Evidence recorded by the run |
|---|---|---|
| `kill9` | **PASS** | 9 children (including active uncommitted backend) killed; restart recovered committed rows `1,2`; uncommitted row `3` absent; crash-recovery log present. |
| `page_corruption` | **PASS** | Heap relation `base/5/16384` block 1 zeroed; restart ready; `SELECT` failed rc=1 with `ERROR: invalid page in block 1 of relation "base/5/16384"`; log reported `page verification failed, calculated checksum ... but expected ...`. |
| `wal_truncate` | **PASS** | Segment `000000010000000000000001` truncated at checkpoint offset; restart exited rc=1 with `PANIC: could not locate a valid checkpoint record at ...` (handled as expected failure). |
| `wal_corruption` | **PASS** | 64 bytes corrupted at checkpoint+2000; log reported `incorrect resource manager data checksum in record at ...`; server started with pre-checkpoint seed only (`count=1`, post-checkpoint transaction invisible) rather than serving the corrupt transaction. |
| `checkpoint_interrupt` | **PASS** | Checkpointer SIGSTOPped; `CHECKPOINT` queued uncompleted (starts=1, completes=1); postmaster + 10 children incl. stopped checkpointer killed; restart recovered 500 committed rows and 0 uncommitted (`9999` absent). |
| `enospc` | **SKIP** | Explicit gating reason included in report; not counted as PASS. |
| `eio` | **SKIP** | Explicit gating reason included in report; not counted as PASS. |
| `fsync` | **SKIP** | Explicit gating reason included in report; not counted as PASS. |

Overall fault summary: `PASS_WITH_SKIPS` (5 PASS, 0 FAIL, 3 SKIP), exit 0.

W44 privileged-container update (2026-12-22): the same default run in
`postgres:18 --privileged --network none` (no extra packages) now reports
`PASS_WITH_SKIPS` (6 PASS, 0 FAIL, 2 SKIP: `enospc` PASS via auto-mounted
64 MB tmpfs, `eio` SKIP missing privileged tools, `fsync` SKIP). With
`dmsetup e2fsprogs util-linux` installed inside the privileged container,
`--modes all` reports `PASS_WITH_SKIPS` (7 PASS, 0 FAIL, 1 SKIP: `enospc` and
`eio` PASS, `fsync` SKIP). Full commands, results, logs, and lab plan are in
`docs/production/fault-injection-lab.md`.

`scripts/ops/fault_injection_drill.sh --dry-run --modes kill9,enospc` reported
`DRY_RUN` with both modes SKIPPED (no servers started) and exited 0. The
`--target-flavor pgrust --dry-run` gate exited `3` as documented.

Full `scripts/ci/native-pg18-drills.sh` in the same `postgres:18` container
(512m/1g tmpfs, `--user postgres`, `--network none`) completed in **12 s** with
overall `PASS` (5 PASS, 0 FAIL, 0 SKIP):

| Step | Result | Seconds | Detail |
|---|---|---|---|
| P0 logical backup + restore | PASS | 2-3 | `backup_logical.sh` + sha256/meta verification + `restore_drill.sh` `RESTORE_DRILL_OK`. |
| P0/P1 PITR reference | PASS | 2 | `pitr_drill.sh` native basebackup/verify/recovery `PITR_DRILL_OK`. |
| P0 fault-injection matrix (native reference) | PASS | 5 | `fault_injection_drill.sh` `PASS_WITH_SKIPS` (5 PASS, 0 FAIL, 3 SKIP; enospc/eio/fsync skipped). |
| P1 logical replication (native self-check) | PASS | 1-2 | Native PG18 source/target self-check; NOT pgrust evidence. |
| P1 physical failover (native self-check) | PASS | 1 | Native PG18 primary/replica streaming + promotion; NOT pgrust evidence. |

`scripts/ci/native-pg18-drills.sh --dry-run` reported `DRY_RUN` with 5 SKIPPED
steps, including validation of `fault_injection_drill.sh --help` and the
pgrust gate (exit 3).

The `native-pg18-drills` job in `.github/workflows/nightly.yml` runs the same
script and reports/artifacts; its 45-minute timeout remains ample (observed
12 s). No workflow job change was required.

## 4. pgrust live results (experimental; not production evidence)

First live run of the gated pgrust path (`--target-flavor pgrust
--experimental-pgrust`) on 2026-12-22 against the macOS arm64 dev-profile
pgrust build `bd3510b` (`pgrust 0.4-beta`, PostgreSQL 18.6 compatible), using
the harness at `scripts/ops/fault_injection_drill.sh` and temp clusters on
ports `55800`–`55807`. Full commands, build/host details, log excerpts, and
validation are in `docs/production/fault-injection-pgrust-results.md`.

| Mode | pgrust result | Summary |
|---|---|---|
| `kill9` | **PASS** | Whole process tree (crash-supervisor parent + 1 server-generation child) SIGKILLed; committed rows 1-2 recovered, uncommitted row 3 absent; crash-recovery log present. |
| `page_corruption` | **PASS** | Heap block 1 zeroed with checksums on; restart ready, `SELECT` failed `invalid page in block 1...`; log `page verification failed, calculated checksum ... but expected ...`. |
| `wal_truncate` | **PASS** | Truncated checkpoint WAL segment; startup exited rc=1 with `PANIC: could not locate a valid checkpoint record...` (pgrust additionally panicked/aborted the startup thread with signal 6). |
| `wal_corruption` | **PASS** | Corrupt WAL bytes detected (`incorrect resource manager data checksum...`; a repeat hit `invalid magic number...`), redo stopped, only pre-checkpoint seed served (count=1). |
| `checkpoint_interrupt` | **PASS** (W129; W28 was **SKIP**) | pgrust checkpointer is an in-process thread with no checkpointer child to `SIGSTOP`. W129 added the test-only `PGRUST_TEST_CHECKPOINT_HOLD` marker/release hook and a Linux fast-profile build (`w129-ckpt`): baseline hold released (seq=1), pending `CHECKPOINT` parked at marker seq=2 (starts=1, completes=1 unchanged), process tree killed while held, restart recovered 500 committed rows and 0 uncommitted (`9999` absent) with crash recovery. Experimental, not production evidence; old binaries without the hook remain explicit SKIP. |
| `enospc` / `eio` / `fsync` | **SKIP** (W28 macOS) | Original macOS unprivileged run had no privileged block/filesystem fault injection; W44 later recorded Linux privileged `enospc` PASS and `eio` PASS experimentally (and `checkpoint_interrupt`/`fsync` SKIP) in `docs/production/fault-injection-lab.md`, running as `PASS_WITH_SKIPS` (6 PASS, 0 FAIL, 2 SKIP). W129 later made `checkpoint_interrupt` experimental PASS via the test-only checkpointer hold hook (old binaries without the hook explicit SKIP). W114 later added a Linux `fsync` syscall error-return lane and live-exercised it on native PG18.7 and the `w109-current` pgrust artifact; injection fired but failed row 2 replayed after restart, so result remains **SKIP** (not PASS, not a power-loss result). Not counted as production evidence. |

Overall pgrust run (W28 macOS): `PASS_WITH_SKIPS` (4 PASS, 0 FAIL, 4 SKIP), exit 0 in 12 s.

W96 follow-up (2026-12-23, **static/unit only; no new live drill**): hardened
the fatal/PANIC path observed in the W28/W44 pgrust logs. The panic hook now
suppresses default Rust `panicked at ... Box<dyn Any>` output for designed
exit payloads and never panics on failing stderr writes (previously EIO could
trigger `thread panicked while processing panic. aborting`); the postmaster
main boundary converts `PanicExitThread` to controlled SIGABRT/abort instead of
uncaught-panic exit 101; runtime pool executors (including the default
non-pooldb posture) catch and announce PANIC `SIGABRT` then respawn; and
postmaster-lifetime threads (`memruntime`, `instaux`, `bgjobs`) rethrow
`PanicExitThread` through containment and abort the server generation at the
thread top so the supervisor restarts. Checkpointer/bgwriter/walwriter critical
section escapes now use the elog PANIC path. Unit tests cover exit-payload
rethrow/classification, clean child-boundary unwinding, and startup/
checkpointer/executor `SIGABRT` announcements. Live `wal_truncate`/`eio`
re-validation on a current Linux artifact remains pending; details in
`docs/production/fault-injection-pgrust-results.md` ("W96 follow-up").

W102 follow-up (2026-12-23, **static/unit only; no new live drill**): closed
the read-only/EIO `postmaster.pid` gap seen in the W44 `eio` pgrust log.
Startup, crash-restart socket/listen updates, and readiness (`standby`/`ready`)
status updates now use `miscinit::AddToDataDirLockFileStrict`, which raises
FATAL (same message/errno/SQLSTATE as C) instead of C's LOG+continue when the
pid file cannot be opened/read/written; the readiness write precedes
`notify_ready`, so the supervised child exits 1 and the supervisor exits 1
cleanly rather than staying alive with a stale pid file. Shutdown `stopping`
status updates intentionally keep the C LOG+continue form so an unwritable
pid file cannot wedge shutdown. `RecheckDataDirLockFile` treats open/read
EROFS/EIO (plus C's ENOENT/ENOTDIR) as invalid -> ServerLoop immediate
shutdown, while other transient/ambiguous errnos keep "continuing anyway".
Unit tests cover strict vs best-effort updates, errno classification, normal
add/recheck, and readiness fail-fast; offline postmaster lifecycle/crash-
restart/startup-failure tests pass. Live privileged `eio` re-run on a fresh
Linux fast-profile artifact is still required to confirm the FATAL/supervisor
exit behavior; details in `docs/production/fault-injection-pgrust-results.md`
("W102 follow-up") and `docs/production/fault-injection-lab.md` §3.3.
Harness adaptations needed for pgrust: apply `ulimit -s 65520`,
`RUST_MIN_STACK=33554432`, `io_method=sync`, `max_stack_depth=60000`, and
staged share env; omit native psql `-w` and name the uncommitted session via
`SET application_name` (pgrust psql rejects `-w`/ignores `PGAPPNAME`); treat
`kill -9` as whole-process-tree kill with no required child count; make
`checkpoint_interrupt` an explicit pgrust SKIP (superseded by W129's
`PGRUST_TEST_CHECKPOINT_HOLD` hook path; old binaries without the hook still
SKIP). The gate still exits 3 without `--experimental-pgrust`, and native PG18
behavior was re-verified unchanged (5 PASS, 3 SKIP, exit 0). Pgrust-specific
differences are catalogued in the results document; these remains experimental
characterization only.

W109 follow-up (2026-12-23, **live harness fix + live rerun**): fixed the
privileged `eio` restore/remount and post-EIO timing. `restore_linear` now
retries `umount`, falls back to `umount -l` only after `/proc` holders drain,
uses `dmsetup suspend --nolockfs --noflush` (avoids EROFS from default
`freeze_bdev` on emergency-ro ext4), retries mount with offline `e2fsck -fy`
as last resort, and preserves `helper.log`. `mode_eio` now waits a bounded
settle window (`FAULT_DRILL_EIO_SETTLE_SECS`, default 10 s) for crash-restart
instead of immediately SIGINT-stopping the pgrust crash supervisor, and for
pgrust asserts nonzero supervisor exit plus typed FATAL on `postmaster.pid`
EROFS/EIO. Live results on a fresh fast-profile artifact of `7b966c5883`
(artifact outside repo at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/`): native PG18.7
`eio` PASS (rc=134, rows 1,3), pgrust `eio` PASS (backend signal 6; supervisor
reinitialized -> `FATAL: could not remove old lock file "postmaster.pid":
Read-only file system`, rc=1; restored and recovered rows 1,3), pgrust
`wal_truncate` PASS (PANIC + controlled signal 6, no Rust panic text, rc=1).
Honest caveat: the live EIO FATAL is the pre-existing
`CreateDataDirLockFile` stale-lock removal path (it fires before W102's strict
readiness/status writes); replaying the old W101 artifact with the settle-window
harness gives the same FATAL/rc=1, so W101's "supervisor alive" was a harness
SIGINT race. W102 `AddToDataDirLockFileStrict` remains unit-tested rather than
separately live-hit. Details in
`docs/production/fault-injection-pgrust-results.md` ("W109 follow-up") and
`docs/production/fault-injection-lab.md` §3.3.

W114 follow-up (2026-12-23, **live harness addition + live rerun**): added
`scripts/ops/fsync_fault_shim.c` and `scripts/ops/test_fsync_fault_shim.sh`
plus `mode_fsync` in `scripts/ops/fault_injection_drill.sh`: a deterministic
one-shot LD_PRELOAD `fdatasync`/`fsync` EIO error return on a WAL descriptor
under `pg_wal/`, armed after row 1 + `CHECKPOINT` and injected into the next
COMMIT's WAL flush; explicit SKIP when Linux `/proc/self/fd`, C compiler, or
dynamic-link prerequisites are missing. Live injection on native PG18.7 and the
experimental pgrust `w109-current` fast-profile artifact (`7b966c5883`,
`postgres` SHA-256 `5cf8d182...`) fired and produced client COMMIT rc=2 with
`PANIC: could not fdatasync file "000000010000000000000001": Input/output
error`, backend signal 6, crash restart/recovery (pgrust supervisor
reinitialized; no Rust panic text), and committed row 1 survived; however the
failed row 2's already-written WAL record was replayed/visible, and row 3
committed after recovery (final rows 1,2,3). Because the required
failed-row-not-committed/unsynced-loss invariant was not met, both live modes
returned explicit **SKIP** (0 PASS, 0 FAIL, 1 SKIP; not a fake PASS).
Unprivileged `postgres:18 --modes fsync` also explicit SKIP (no C compiler).
Caveat: this is an error-return drill only; WAL write preceded the failed sync,
so failed transaction replay shows commit outcome is ambiguous after an fsync
error, and lost unsynced pages/torn writes/true power cut remain
NEEDS-VERIFICATION hardware/VM lab work. Evidence outside repo under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w114-fsync/`; details in
`docs/production/fault-injection-lab.md` §4.1 and
`docs/production/fault-injection-pgrust-results.md` ("W114 follow-up").

## 5. How to run

### CI / nightly and local Docker

The nightly `native-pg18-drills` job runs `scripts/ci/native-pg18-drills.sh`
inside `postgres:18`; the fault-injection step is included in that run and in
its markdown/JSON summary.

Run the fault drill directly inside the official image (pre-pulled, no network):

```bash
mkdir -p /tmp/pgrust-fault-out
docker run --rm \
  --user postgres --network none \
  --tmpfs /tmp:rw,exec,nosuid,nodev,size=512m \
  -e HOME=/tmp -e TMPDIR=/tmp \
  -v "$PWD:/repo:ro" -v /tmp/pgrust-fault-out:/out:rw \
  -w /repo postgres:18 \
  bash scripts/ops/fault_injection_drill.sh \
    --report /out/fault.md --json-report /out/fault.json \
    --timeout 120
```

Pass `--modes kill9,page_corruption` (or `--modes torn_page`) to run a subset,
or `--keep --work-dir /out` to preserve cluster logs. On a host with official
PostgreSQL 18 server/client binaries, point `--pg-bin /usr/lib/postgresql/18/bin`
(or `PG_BIN`) and run the script as a non-root user with a writable `--work-dir`.
Keep `--work-dir` and the run path short (the script enforces a run-dir length
guard so the private Unix socket path stays within the Linux 107-byte limit).

Full reference suite in Docker (mirrors nightly):

```bash
scripts/ci/native-pg18-drills.sh --help
docker run --rm --user postgres --network none \
  --tmpfs /tmp:rw,exec,nosuid,nodev,size=1g -e HOME=/tmp -e TMPDIR=/tmp \
  -v "$PWD:/repo:ro" -w /repo postgres:18 \
  bash scripts/ci/native-pg18-drills.sh --timeout 120 \
    --report /tmp/pgrust-native-pg18-drills.md \
    --json-report /tmp/pgrust-native-pg18-drills.json
```

### pgrust binary (gated / experimental)

The script deliberately refuses `--target-flavor pgrust` without
`--experimental-pgrust` (exit 3). A built pgrust tree can be exercised with:

```bash
scripts/ops/fault_injection_drill.sh \
  --target-flavor pgrust --experimental-pgrust \
  --pg-bin /path/to/built/pgrust/bin \
  --work-dir /tmp \
  --report /tmp/pgrust-fault.md \
  --json-report /tmp/pgrust-fault.json
```

The built bin directory must contain executable `postgres`, `initdb`, and
`psql` (pgrust's own psql), with the staged `share/` tree beside them (or
`PGRUST_PGSHAREDIR` set). The harness applies pgrust's required runtime baseline
(`ulimit -s 65520`, `RUST_MIN_STACK=33554432`, `-c io_method=sync -c
max_stack_depth=60000`) and share env automatically, adapts psql/session naming
and whole-process-tree kill semantics, and drives `checkpoint_interrupt` on
pgrust through the test-only `PGRUST_TEST_CHECKPOINT_HOLD` marker/release hook
(explicit SKIP if the binary lacks it). Results are still **experimental, NOT
validated production evidence**; see
`docs/production/fault-injection-pgrust-results.md`. Keep native PostgreSQL 18
as the source of truth for any data that cannot be lost.

## 6. pgrust-side NEEDS-VERIFICATION boundary

The following remain **NEEDS-VERIFICATION** and are not claimed by the native
PostgreSQL 18 reference drills or the single experimental pgrust run:

- pgrust internal crash restart (`restart_after_crash`), supervisor crash
  artifacts, core dumps, and long-running crash-recovery behavior (the live
  `kill9` run SIGKILLed the whole process tree and restarted manually);
- pgrust mid-checkpoint interruption (W129 now covers the deterministic
  pending-checkpoint freeze experimentally via the test-only
  `PGRUST_TEST_CHECKPOINT_HOLD` hook; interruption during actual buffer/fsync
  writes remains uncovered);
- pgrust release/full-feature builds (including columnar data), x86_64, and
  release tarball layouts (W44 adds one Linux arm64 fast-profile run);
- pgrust `restore_drill.sh`/`pitr_drill.sh`/supervisor/healthcheck runtime paths
  (see `docs/production/verification-gaps.md` and `docs/production/live-verification.md`);
- `fsync` silent-loss/torn-write behavior and true power loss for both native
  PostgreSQL 18 and pgrust (W44 covers tmpfs ENOSPC and static dm-error EIO in
  a privileged container; W114 adds only a syscall `fsync`/`fdatasync` EIO
  error-return lane with WAL replay caveat; see `docs/production/fault-injection-lab.md`).

Live `kill9`, `page_corruption`, `wal_truncate`, `wal_corruption`, and (W129)
`checkpoint_interrupt` passed experimentally on pgrust fast-profile builds; W44
also passed `enospc` and `eio` experimentally on the Linux fast-profile build
(`docs/production/fault-injection-lab.md`).
The startup Rust panic/abort after `PANIC` on truncated checkpoint WAL, an
`initdb` abort on a too-small 32 MB tmpfs, and a backend Rust panic under EIO
are noted for pgrust owners. W96 addressed the PANIC/EIO panic-hook, child
announcement, executor boundary, postmaster main-thread, and lifetime-thread
paths in code with offline unit tests (see §4 W96 and
`docs/production/fault-injection-pgrust-results.md`); W102 addressed the
read-only/EIO `postmaster.pid` fail-fast and recheck paths with offline unit
tests (see §4 W102 and `docs/production/fault-injection-lab.md` §3.3). W109
live-replayed `eio` on current `7b966c5883`: the crash-restart fail-fast path
produced typed `FATAL: could not remove old lock file "postmaster.pid":
Read-only file system` with supervisor rc=1 and recovered rows 1,3 after
restore; the stricter `AddToDataDirLockFileStrict` readiness-write path itself
still lacks a separately distinguished live hit. pgrust production readiness
for G1 remains open.

## 7. Open gaps and recommendations

- **ENOSPC and static EIO are covered in a container; W114 implemented and
  live-exercised the fsync syscall error-return lane but it returned SKIP, and
  true fsync silent failure/torn writes/power loss are not covered.** W44
  implements real tmpfs ENOSPC and loop+dm-error EIO modes with native PG18 and
  experimental pgrust PASS evidence; W114 adds the one-shot LD_PRELOAD
  `fsync`/`fdatasync` EIO error-return lane (`fault-injection-lab.md` §4.1),
  live-exercised on native PG18.7 and pgrust `w109-current`; the failed row's
  already-written WAL record was replayed after restart, so the mode returns
  explicit SKIP (not PASS). Timed write drops/torn writes (dm-flakey/dm-flonum),
  real-ext4 ENOSPC, and VM/hardware power-cut tests still need a dedicated
  Linux runner; the lab plan is in that document. The unprivileged nightly
  container keeps explicit SKIPs for these modes when prerequisites are
  unavailable.
- **Page corruption is post-shutdown block corruption**, not a mid-write torn
  page; it proves checksum detection on read/restart, not repair or crash-time
  write ordering.
- **WAL damage behavior depends on location.** During harness development on
  PG18.7, truncating only the final ~100 bytes of the latest WAL segment (which
  cut the final commit record) allowed recovery to finish at the last valid
  record and start with the post-checkpoint transaction invisible rather than
  refusing startup; `wal_truncate` therefore cuts through the checkpoint
  record to assert a reported recovery failure. WAL tail loss can look like
  data loss bounded by the last valid WAL record, which is why intact WAL
  archives and verified base backups/PITR remain required.
- **Checkpoint interruption is a frozen pending checkpoint**, not a crash
  during actual buffer/fsync writes. Mid-write interruption belongs with the
  ENOSPC/EIO/fsync/power-loss harness. W129 adds the test-only pgrust hold
  hook for this pending-checkpoint freeze; it is not a mid-write or production
  fault-injection mechanism.
- **pgrust path is gated and experimental**: the W28 macOS dev-build live run
  recorded in `docs/production/fault-injection-pgrust-results.md` (4 PASS, 4
  SKIP) was followed by W44/W109/W114/W129 Linux fast-profile evidence
  (`enospc`/`eio`/`checkpoint_interrupt` experimental PASS, `fsync` SKIP), but
  it is not production evidence; the native PG18 reference remains the only
  verified production path in this checkout.
