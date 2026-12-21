# Fault-Injection Crash/Data-Safety Matrix (G1)

Status: native PostgreSQL 18 reference drill harness wired into the nightly
`native-pg18-drills` job. The pgrust fault-injection path is explicitly gated
and experimental; one live dev-build run is recorded in
`docs/production/fault-injection-pgrust-results.md` (4 PASS, 0 FAIL, 4 SKIP on
macOS). Those pgrust results are **not production evidence**; pending-checkpoint
interruption, ENOSPC/EIO/fsync/power-loss, release/Linux builds, and crash
artifacts remain **NEEDS-VERIFICATION**.

Related: `docs/production/GOALS.md` (G1), `scripts/ops/fault_injection_drill.sh`,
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
| `checkpoint_interrupt` | Seed/checkpoint, commit 499 more rows, open an uncommitted row `9999`, `SIGSTOP` the checkpointer child, issue `CHECKPOINT` asynchronously, verify the request is pending and no new checkpoint starts/completes while frozen, then `SIGKILL` the postmaster and all children (including the stopped checkpointer). Restart. | Checkpointer observed in stopped state `T`; pending `CHECKPOINT` does not complete before the crash; all children die; restart recovers exactly 500 committed rows and zero uncommitted rows (`9999` absent); crash-recovery log present. Invariant: committed not lost, uncommitted not visible across an interrupted pending checkpoint. | Deterministic pending-checkpoint interruption (freeze checkpointer before the checkpoint runs), not a mid-write crash or fsync failure. |
| `enospc` | Explicit SKIP. | No PASS recorded. | Requires a dedicated small tmpfs/loop-backed filesystem or fault-injection filesystem (e.g. dm-flonum) and a fill workload; an unprivileged `postgres:18` container with `--network none` cannot reliably fill only the disposable PGDATA/WAL without host privileges. |
| `eio` | Explicit SKIP. | No PASS recorded. | Requires a fault-injection block device (dm-flakey/dm-error, scsi_debug, FUSE/overlay hook) or privileged mount not available in the unprivileged container. |
| `fsync` | Explicit SKIP. | No PASS recorded. | Requires block-layer fault injection, fsync syscall interception (`LD_PRELOAD`), or a VM/power-cut harness; not simulated or validated in this container. |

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
| `checkpoint_interrupt` | **SKIP** | pgrust checkpointer is an in-process thread with no checkpointer child to `SIGSTOP`; deterministic pending-checkpoint freeze not injectable without product hooks; not counted as PASS. |
| `enospc` / `eio` / `fsync` | **SKIP** | Explicit SKIPs unchanged (no privileged block/filesystem fault injection or power-cut harness); not counted as PASS. |

Overall pgrust run: `PASS_WITH_SKIPS` (4 PASS, 0 FAIL, 4 SKIP), exit 0 in 12 s.
Harness adaptations needed for pgrust: apply `ulimit -s 65520`,
`RUST_MIN_STACK=33554432`, `io_method=sync`, `max_stack_depth=60000`, and
staged share env; omit native psql `-w` and name the uncommitted session via
`SET application_name` (pgrust psql rejects `-w`/ignores `PGAPPNAME`); treat
`kill -9` as whole-process-tree kill with no required child count; make
`checkpoint_interrupt` an explicit pgrust SKIP. The gate still exits 3 without
`--experimental-pgrust`, and native PG18 behavior was re-verified unchanged
(5 PASS, 3 SKIP, exit 0). Pgrust-specific differences are catalogued in the
results document; these remains experimental characterization only.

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
and whole-process-tree kill semantics, and explicitly SKIPs
`checkpoint_interrupt` for pgrust's in-process checkpointer thread. Results are
still **experimental, NOT validated production evidence**; see
`docs/production/fault-injection-pgrust-results.md`. Keep native PostgreSQL 18
as the source of truth for any data that cannot be lost.

## 6. pgrust-side NEEDS-VERIFICATION boundary

The following remain **NEEDS-VERIFICATION** and are not claimed by the native
PostgreSQL 18 reference drills or the single experimental pgrust run:

- pgrust internal crash restart (`restart_after_crash`), supervisor crash
  artifacts, core dumps, and long-running crash-recovery behavior (the live
  `kill9` run SIGKILLed the whole process tree and restarted manually);
- pgrust pending/mid-checkpoint interruption (the deterministic checkpointer
  `SIGSTOP` mode is SKIPped for pgrust's in-process checkpointer thread);
- pgrust release/full-feature builds (including columnar data), Linux hosts,
  and release tarball layouts (live results are one macOS arm64 dev build);
- pgrust `restore_drill.sh`/`pitr_drill.sh`/supervisor/healthcheck runtime paths
  (see `docs/production/verification-gaps.md` and `docs/production/live-verification.md`);
- ENOSPC/EIO/fsync failure handling and true power loss for both native
  PostgreSQL 18 and pgrust.

Live `kill9`, `page_corruption`, `wal_truncate`, and `wal_corruption` passed
experimentally on one pgrust build; the startup Rust panic/abort after `PANIC`
on truncated checkpoint WAL is noted for pgrust owners. pgrust production
readiness for G1 remains open.

## 7. Open gaps and recommendations

- **ENOSPC, EIO, fsync failure, and power loss are not simulated.** They require
  privileged block/filesystem fault injection (dm-flonum, dm-flakey/dm-error,
  scsi_debug, FUSE, or VM power-cut) outside the unprivileged `postgres:18`
  container. Add a dedicated privileged/fault-injection nightly or lab job
  with a disposable block device, then extend this script with those modes and
  record real PASS/FAIL evidence.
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
  ENOSPC/EIO/fsync/power-loss harness.
- **pgrust path is gated and experimental**: one macOS dev-build live run is
  recorded in `docs/production/fault-injection-pgrust-results.md` (4 PASS, 4
  SKIP), but it is not production evidence; the native PG18 reference remains
  the only verified production path in this checkout.
