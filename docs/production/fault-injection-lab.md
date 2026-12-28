# Fault-injection lab: real ENOSPC and EIO in privileged Linux containers (W44)

Status: W44 deliverable, 2026-12-22. This extends the G1/G7 fault-injection
matrix with **real Linux privileged-container evidence** for `enospc` and
`eio`, for both native PostgreSQL 18 (reference) and the gated experimental
pgrust Linux build. The harness changes live in
`scripts/ops/fault_injection_drill.sh`; no Rust/product code was changed.

- **Native PostgreSQL 18:** `enospc` PASS, `eio` PASS (real tmpfs ENOSPC and
  real device-mapper EIO/fdatasync failure with restart verification).
- **pgrust (experimental, Linux fast-profile):** `enospc` PASS, `eio` PASS.
  These remain **experimental characterization, NOT production evidence**.
- **`fsync` syscall error return (W114, 2026-12-23):** a deterministic
  one-shot LD_PRELOAD `fsync`/`fdatasync` EIO lane is implemented and
  live-exercised for native PG18.7 and experimental pgrust (see §4.1). During
  COMMIT's WAL flush the client got `PANIC: could not fdatasync file
  "...": Input/output error` (rc=2), the server crash-restarted with recovery,
  and committed row 1 survived; however the failed row 2's already-written WAL
  record was replayed/visible after restart, so the required
  failed-transaction-not-committed/unsynced-loss invariant is NOT met. The
  `fsync` mode therefore returns explicit **SKIP** (never a fake PASS) and
  records the full evidence; true silent loss, torn writes, and a real power cut
  remain explicit SKIP/hardware-lab gaps (§6, §8).
- **pgrust `checkpoint_interrupt` (W129, 2026-12-23):** a test-only
  `PGRUST_TEST_CHECKPOINT_HOLD` checkpointer hook plus marker/release harness
  path now makes the pending-checkpoint freeze deterministic for pgrust's
  in-process checkpointer thread. Fresh Linux arm64 fast-profile artifact live
  run: **PASS** (1 PASS/0 FAIL/0 SKIP) plus 5-mode pgrust regression **PASS**
  (`kill9`, `page_corruption`, `wal_truncate`, `wal_corruption`,
  `checkpoint_interrupt`) and native PG18.7 `checkpoint_interrupt` **PASS**.
  Old pgrust binaries without the hook remain explicit SKIP. Experimental, not
  production evidence; see §4.2.
- Unprivileged runs (`postgres:18` with `--user postgres --network none`) keep
  the previous explicit-SKIP behavior (`5 PASS, 3 SKIP` for native PG18); W114
  verified `--modes fsync` returns explicit SKIP there (no C compiler to build
  the shim, never a fake PASS).

Related: `docs/production/fault-injection-matrix.md`,
`docs/production/fault-injection-pgrust-results.md`,
`scripts/ops/fault_injection_drill.sh`, `docs/production/linux-build-live-results.md`,
and `docs/production/GOALS.md` (G1/G7).

## 1. Environment

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-22 |
| Host | macOS arm64 (`Darwin 27.2.0`, Apple arm64), Docker 29.8.2 (Docker Desktop / OrbStack) |
| Container kernel | `Linux ... 7.2.12-orbstack-00394-gbecdd6130068 aarch64 GNU/Linux` |
| Native image | `postgres:18` (`sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529ef48637fae579`), server `PostgreSQL 18.7 (Debian 18.7-1.pgdg13+5)` |
| pgrust build image | `rust:1.96-bookworm` (`sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`), Debian 12 glibc 2.36 |
| pgrust artifact (read-only) | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/fast-profile/` — `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`, ELF aarch64 |
| pgrust SHA-256 | `postgres 0c0cf6d1ad43a23a15e038a2434c5d3726946e10529b239ccc52a611da18e038`, `initdb fc48998e81bbe0022af28a03f15171d1abc6a4ee9f02f83c7e85feb97bc17906`, `psql cba36f4526f8e166b171779aa959e66f048bd6eb39c1ee6ef40b66acea4d6a26` |
| Privileged container | `docker run --privileged --network none` for ENOSPC; `--privileged --network bridge` only to `apt-get install -y dmsetup e2fsprogs util-linux` for the EIO lab (images lack those packages) |
| Non-root execution | Container root re-execs/drops to user `postgres` (created via `useradd` in `rust:1.96-bookworm`; built-in in `postgres:18`) |
| Cluster baseline | disposable checksummed cluster (`initdb --data-checksums`), trust auth, unix socket only, `listen_addresses=''`, `fsync=on`, `synchronous_commit=on`, `log_checkpoints=on`; pgrust adds `ulimit -s 65520`, `RUST_MIN_STACK=33554432`, `io_method=sync`, `max_stack_depth=60000`, staged `share/` env |

Capability probes in the privileged container:

- Small tmpfs mounts are available inside the container:
  `mkdir -p /mnt/t && mount -t tmpfs -o size=2m tmpfs /mnt/t && df -h /mnt/t`
  reports a 2.0M tmpfs.
- Loop devices and device-mapper are available: `losetup -f --show img`, `mkfs.ext4`,
  `mount -t ext4`, and `dmsetup create ... error` all work.
- `dmsetup targets` lists only `striped`, `linear`, `error`. `dm-flakey` and
  `dm-flonum` are **not** available (no `/lib/modules` in the container image,
  `modprobe` absent in the base image, `dmsetup create ... flakey` fails with
  `Device or resource busy`/`Invalid argument`). See §5.
- Device-mapper and loop state is **kernel-global across containers** in this
  Docker VM. The harness removes its loop device, dm device, mount and device
  node on exit; verified with `dmsetup ls` ("No devices found") and
  `losetup -a` (empty) after runs. Do not run multiple EIO drills concurrently
  against the same Docker VM (a deliberate concurrent probe collided on
  device-mapper state; the harness now uses unique dm/node names and cleans up).
- Device nodes must be created under `/dev` (container `/tmp` is mounted
  `nodev`, so a block-special node under `/tmp` gives `mkfs.ext4: Permission
  denied while trying to determine filesystem size`).

## 2. ENOSPC: real tmpfs exhaustion

### 2.1 Sizing probe

pgrust `initdb --data-checksums` creates a ~39 MB cluster (same order as PG18).
On a dedicated tmpfs:

| tmpfs size | pgrust initdb | Free after initdb | Notes |
|---|---|---|---|
| 32 MB | FAIL | n/a | initdb child aborted (`buffer is not pinned` stack backtrace; `child process was terminated by a signal`, data dir removed) |
| 48 MB | PASS | ~9.3 MB | minimum tested that allows initdb + fill |
| 64 MB | PASS | ~25 MB | harness default (`--enospc-size 64`) |

Native PG18 initdb on a 64 MB tmpfs also produced a ~39 MB PGDATA and ~25 MB
free. The harness defaults to 64 MB and accepts 48–1024 MB.

### 2.2 Mechanism and invariants

`mode_enospc` needs a dedicated small filesystem (<= 1 GiB total; refuses to
fill a larger filesystem):

- When the script is launched as root in a privileged container, it auto-mounts
  a tmpfs (`TMPDIR/fd-enospc.XXXXXX`, size from `--enospc-size`, default 64 MB),
  chowns it to `postgres`, runs the drill as `postgres`, then unmounts and
  removes it.
- Otherwise pass `--enospc-dir DIR` (or `FAULT_DRILL_ENOSPC_DIR=DIR`) pointing
  at a pre-mounted writable tmpfs. If no small mount is available, the mode
  returns an explicit **SKIP** with the mount/setup error (never a fake PASS).

The drill keeps PGDATA (`$dir/fd-enospc.$$/data`) and the filler file on the
small filesystem; sockets and server/client logs stay in the normal run
directory outside the small filesystem.

1. Seed `public.fault_enospc(id bigint primary key, note text, val int)` with
   `ALTER COLUMN note SET STORAGE EXTERNAL` (prevents TOAST compression from
   hiding disk usage), commit row 1, `CHECKPOINT`.
2. Fill the filesystem with `dd if=/dev/zero of=... bs=64k` until the kernel
   returns ENOSPC; assert the fill actually failed with `No space left on
   device` and free space is <= 64 KB.
3. **Large write transaction at zero free space:** `BEGIN; INSERT ... SELECT
   generate_series(2, 8) with 1 MB rows; COMMIT;` must fail nonzero with ENOSPC.
   If the server stays up, assert the table still contains only committed row 1
   (failed transaction not visible/committed).
4. **Temp/sort ENOSPC:** `SET work_mem='64kB'; SELECT ... ORDER BY ...` over
   200k rows must fail nonzero with ENOSPC.
5. **Atomicity with headroom:** free 256 KB from the filler, run a transaction
   that inserts a small row 4 and then a large 1 MB-row insert (ids 5–10) that
   hits ENOSPC. The whole transaction must fail; row 4 must **not** be visible
   (only row 1 remains).
6. Remove the filler, stop the server, restart on the same data directory and
   assert recovery serves only `1:committed-before-full:10`. Commit row 3
   (`committed-after-free`), `CHECKPOINT`, assert final rows are exactly
   `1:committed-before-full:10` and `3:committed-after-free:30`. Scan the
   server log for page/WAL corruption or panic evidence.

### 2.3 Exact commands

Native PG18, privileged container (root auto-mounts the 64 MB tmpfs and drops
to `postgres`):

```bash
OUT=/tmp/w44-native-out; mkdir -p "$OUT"
docker run --rm --privileged --network none \
  --tmpfs /tmp:rw,exec,nosuid,nodev,size=512m \
  -v "$PWD:/repo:ro" -v "$OUT:/out:rw" -w /repo postgres:18 \
  bash scripts/ops/fault_injection_drill.sh --modes enospc \
    --timeout 120 --report /out/enospc.md --json-report /out/enospc.json
```

pgrust (experimental), privileged container:

```bash
docker run --rm --privileged --network none \
  --tmpfs /tmp:rw,exec,nosuid,nodev,size=512m \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/fast-profile:/pgrust-bin:ro \
  -v "$PWD:/repo:ro" -v "$OUT:/out:rw" -w /repo rust:1.96-bookworm \
  bash -c '
    id postgres >/dev/null 2>&1 || useradd -m -s /bin/bash postgres
    bash scripts/ops/fault_injection_drill.sh \
      --target-flavor pgrust --experimental-pgrust --pg-bin /pgrust-bin \
      --modes enospc --timeout 120 \
      --report /out/pgrust-enospc.md --json-report /out/pgrust-enospc.json
  '
```

Alternative pre-mounted tmpfs as a non-root user (validated on native PG18,
PASS):

```bash
docker run --rm --privileged --network none \
  -v "$PWD:/repo:ro" -v "$OUT:/out:rw" -w /repo postgres:18 bash -c '
    mkdir -p /mnt/enospc
    mount -t tmpfs -o size=64m tmpfs /mnt/enospc
    chown postgres:postgres /mnt/enospc
    runuser -u postgres -- env HOME=/tmp TMPDIR=/tmp \
      bash scripts/ops/fault_injection_drill.sh --modes enospc \
        --enospc-dir /mnt/enospc --timeout 60 \
        --report /out/enospc-dir.md --json-report /out/enospc-dir.json
  '
```

Unprivileged `postgres:18` (`--user postgres --network none`, no tmpfs mount
capability) returns `[SKIP] enospc` with the exact mount error:
`mount: /tmp/fd.../enospc-mnt: must be superuser to use mount`.

### 2.4 Results

| Target | Mode | Result | Server behavior | Key verified behavior |
|---|---|---|---|---|
| Native PG18.7 | `enospc` | **PASS** | Stayed up; clean shutdown/restart (no crash recovery) | Fill hit ENOSPC at 26,116,096 bytes (free 0 KB); large write tx failed rc=1; temp/sort failed rc=1; partial tx rolled back small row 4; after freeing filler (25,248 KB free), restart served only committed row 1, then committed row 3 (final rows 1,3). |
| pgrust 0.4-beta Linux fast-profile | `enospc` | **PASS** | Stayed up; clean shutdown/restart (no crash recovery) | Fill hit ENOSPC at 26,509,312 bytes (free 0 KB); large write tx failed rc=1; temp/sort failed rc=1; partial tx rolled back small row 4; after freeing filler (25,632 KB free), restart served only committed row 1, then committed row 3 (final rows 1,3). |

Both runs completed in 1 s for the mode and left no temp dirs/processes.

Exact client errors captured by the harness (native and pgrust differ only in
the temp file name):

```text
ERROR:  could not extend file "base/5/16390": No space left on device
HINT:  Check free disk space.
```

```text
ERROR:  could not write to file "base/pgsql_tmp/pgsql_tmp549.0": No space left on device
```

```text
ERROR:  could not write to file "base/pgsql_tmp/pgsql_tmp1046.0.fileset/m35-run-g72057594037927936-w0.0": No space left on device
```

The atomicity transaction printed `INSERT 0 1` for the small insert before the
large insert failed, then the whole transaction rolled back; after the failure
`SELECT id` showed only `1`.

Server-log excerpts (`postgres.log`; note `log_min_messages=log` in the harness
recorded lifecycle/checkpoint lines while the statement errors above were
captured from psql stderr in the run directory):

```text
# native PG18 enospc run
LOG:  database system is ready to accept connections
LOG:  checkpoint complete: wrote 41 buffers (0.3%) ...
LOG:  received fast shutdown request
LOG:  checkpoint complete: wrote 38 buffers (0.2%) ...
LOG:  database system is shut down
LOG:  database system is ready to accept connections
LOG:  checkpoint complete: wrote 2 buffers (0.0%) ...
LOG:  database system is shut down
```

```text
# pgrust enospc run (same clean restart pattern)
LOG:  starting pgrust 0.4-beta (PostgreSQL 18.6 compatible)
LOG:  database system is ready to accept connections
LOG:  checkpoint complete: wrote 41 buffers (0.3%) ...
LOG:  checkpoint complete: wrote 39 buffers (0.2%) ...
LOG:  database system is ready to accept connections
LOG:  checkpoint complete: wrote 2 buffers (0.0%) ...
```

Both implementations therefore satisfied: committed-not-lost,
uncommitted/failed-not-visible, no silent truncation/corruption, failed
transaction atomicity, temp-file ENOSPC reported cleanly, and clean restart
after freeing space. Native PG18 and pgrust behavior matched in this drill.

## 3. EIO: real device-mapper error target

### 3.1 Feasibility probes

| Probe | Result |
|---|---|
| `losetup -f --show img`, `blockdev --getsz`, `mkfs.ext4`, `mount -t ext4 /dev/loopN` | **Works** in privileged container |
| `/dev/mapper/control`, `dmsetup create w44err --table "0 $SZ error"` | **Works** (`dmsetup ls --tree` shows linear over loop, error target created; reads return EIO) |
| `dmsetup targets` | `striped`, `linear`, `error` only |
| `modprobe dm-flakey` / `modprobe dm-flonum` | Not available: no `/lib/modules` in image and image lacks `kmod` (`modprobe: command not found`); installing `dmsetup`/`kmod` does not provide host kernel modules |
| `dmsetup create flk --table "0 $SZ flakey /dev/loop2 0 10 0"` | `device-mapper: reload ioctl on flk (252:1) failed: Invalid argument` / `Command failed.` |
| `dmsetup create fln --table "0 $SZ flonum /dev/loop2"` | `device-mapper: reload ioctl on fln (252:1) failed: Invalid argument` / `Command failed.` |
| Switch mounted ext4 to `dm-error` | Writes/opens fail with `Input/output error`; ext4 remounts **read-only** (`touch: Read-only file system`); `dmsetup suspend` while still mounted/RO failed with `Read-only file system`, so recovery requires stopping the server, `umount`, reloading `linear`, and remounting |
| QEMU/VM power-cut or block-layer timing control | Not available from inside this container; needs a dedicated VM/hardware runner (§6) |

### 3.2 Harness implementation (`eio` mode)

When run as root in a privileged container with `dmsetup`, `losetup`,
`mkfs.ext4`, `mount`, `umount`, `blockdev`, `mknod` and `/dev/mapper/control`,
the root branch of the script:

1. Creates a 128 MB backing file under `TMPDIR`, attaches a free loop device,
   creates a unique `dm-linear` target over it, creates a block node under
   `/dev`, `mkfs.ext4`, mounts it, and chowns the mount to `postgres`.
2. Starts a root-side helper loop servicing two requests from the dropped
   `postgres`-user drill over a request/response directory:
   `inject_eio` (`dmsetup suspend`/`reload ... error`/`resume`) and
   `restore_linear`. W109 hardened `restore_linear`: it retries `umount`, falls
   back to `umount -l` only after waiting for all `/proc` holders of the mount
   to drain, suspends the error target with `--nolockfs --noflush` (default
   lockfs/`freeze_bdev` on an emergency-ro ext4 returns EROFS), reloads/resumes
   `linear`, retries `mount -t ext4` (with an offline `e2fsck -fy` last resort),
   restores ownership, and copies the helper command log to
   `$RUN_DIR/eio/helper.log` (even on failure). It never skips the unmount or
   reloads linear while a stale superblock/page cache or holder is pinned,
   which would leak failed-row pages after recovery.
3. Runs the drill as `postgres` on that filesystem: seed row 1 (committed) +
   `CHECKPOINT`; request `inject_eio`; run `BEGIN; INSERT row 2; COMMIT;`
   (bounded by `timeout`); assert nonzero failure with EIO/read-only/PANIC
   evidence and that a still-running server cannot see row 2; stop a surviving
   server; request `restore_linear`; restart on the same PGDATA and assert only
   row 1 exists; commit row 3 + `CHECKPOINT`; assert final rows are exactly
   rows 1 and 3; check server log has EIO/fdatasync evidence and report crash
   recovery.
4. On exit, the root wrapper stops the helper, unmounts, removes the dm target
   (with forced-remove retries), detaches the loop device, removes the device
   node and deletes the temp dir.

If the privileged tooling/loop/dm path is unavailable (including ordinary
unprivileged `postgres:18 --network none`, whose base image lacks `dmsetup`
and `mkfs.ext4`), the mode returns an explicit **SKIP** with the setup reason
(`missing privileged tool(s): ...`, missing `/dev/mapper/control`, etc.).

Exact privileged command used for the recorded native run (`apt-get` only to
install the lab tooling inside the disposable container; `--network none` is
possible after building an image with those tools preinstalled):

```bash
OUT=/tmp/w44-eio-native-out; mkdir -p "$OUT"
docker run --rm --privileged --network bridge \
  --tmpfs /tmp:rw,exec,nosuid,nodev,size=512m \
  -v "$PWD:/repo:ro" -v "$OUT:/out:rw" -w /repo postgres:18 bash -c '
    set -e
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq dmsetup e2fsprogs util-linux
    bash scripts/ops/fault_injection_drill.sh --modes eio \
      --timeout 60 --report /out/eio.md --json-report /out/eio.json
  '
```

For pgrust, use `rust:1.96-bookworm`, install the same packages, create
`postgres`, mount the read-only artifact at `/pgrust-bin`, add
`--target-flavor pgrust --experimental-pgrust --pg-bin /pgrust-bin`, and
`--modes eio` (same env/root handling as §2.3).

### 3.3 Results

| Target | Mode | Result | Evidence |
|---|---|---|---|
| Native PG18.7 | `eio` | **PASS** | Transaction rc=2: `PANIC:  could not fdatasync file "000000010000000000000001": Input/output error`; backend aborted (signal 6), postmaster reinitialized then `PANIC: could not open file "global/pg_control": Read-only file system` and exited rc=134; after restoring linear + remount, restart recovered only committed row 1, failed row 2 absent, post-recovery row 3 committed (rows 1,3). |
| pgrust 0.4-beta Linux fast-profile | `eio` | **PASS** | Transaction rc=2 with the same `PANIC:  could not fdatasync file "000000010000000000000001": Input/output error`; pgrust backend thread also Rust-panicked (`thread 'pg:backend:1043' ... panicked at crates/backend/utils/error/elog/src/stack.rs:607:9: Box<dyn Any>`, `panicking backend query`), client backend terminated by signal 6; top-level supervisor process remained alive but post-error query failed rc=2 (`could not write to file "postmaster.pid": Read-only file system`); stopped, restored linear + remount, restart recovered only row 1, row 2 absent, row 3 committed (rows 1,3). |

Native `postgres.log` excerpt:

```text
LOG:  database system is ready to accept connections
LOG:  checkpoint complete: wrote 41 buffers (0.3%) ...
PANIC:  could not fdatasync file "000000010000000000000001": Input/output error
LOG:  client backend (PID 258) was terminated by signal 6: Aborted
LOG:  all server processes terminated; reinitializing
PANIC:  could not open file "global/pg_control": Read-only file system
LOG:  database system was interrupted; last known up at 2026-12-22 06:15:11 UTC
LOG:  database system was not properly shut down; automatic recovery in progress
LOG:  redo starts at 0/17A9E68
LOG:  redo done at 0/17A9F88 ...
LOG:  database system is ready to accept connections
```

pgrust `postgres.log` excerpt:

```text
LOG:  database system is ready to accept connections
LOG:  checkpoint complete: wrote 41 buffers (0.3%) ...
PANIC:  could not fdatasync file "000000010000000000000001": Input/output error
thread 'pg:backend:1043' (463) panicked at crates/backend/utils/error/elog/src/stack.rs:607:9:
Box<dyn Any>
panicking backend query: BEGIN; INSERT INTO public.eio_t VALUES (2, 'must-not-commit-after-eio'); COMMIT;
LOG:  client backend (PID 1043) was terminated by signal 6: Aborted
LOG:  FATAL:  the database system is in recovery mode
LOG:  could not write to file "postmaster.pid": Read-only file system
LOG:  database system was interrupted; last known up at 2026-12-22 06:15:15 UTC
LOG:  database system was not properly shut down; automatic recovery in progress
LOG:  redo starts at 0/17961F0
LOG:  redo done at 0/1796310 ...
LOG:  database system is ready to accept connections
```

Difference observed: native PG18 postmaster terminated itself with abort
(rc=134) after the EIO/read-only cascade; pgrust's top-level crash-supervisor
process stayed alive while the backend thread Rust-panicked and the server
could no longer serve queries. Both refused to commit row 2 and both recovered
cleanly after the device was restored and the filesystem remounted. This is a
useful product observation for pgrust owners (supervisor/health behavior under
EIO); it did not violate the commit/recovery invariants in this single run.

W102 follow-up (2026-12-23, **static/unit only; no new live EIO drill**): the
pgrust-specific `postmaster.pid` behavior above was a real code gap, not only
expected EIO fallout. `AddToDataDirLockFile` logged every open/read/write
failure at LOG and returned `Ok` (C behavior), and `RecheckDataDirLockFile`
treated EROFS/EIO as "continuing anyway". On the read-only ext4 after the
`dm-error` switch, a crash-restarted generation could therefore fail to persist
its socket/listen/status lines yet still announce recovery-ready, leaving the
supervisor alive with a stale pid file. W102 adds
`miscinit::AddToDataDirLockFileStrict`: postmaster startup, crash-restart
socket/listen lines, and readiness transitions (`standby`/`ready`) now raise
FATAL with the same message/errno/SQLSTATE as C when the pid file cannot be
persisted. The readiness write happens before announcing ready, so the
supervisor sees exit 1 before `notify_ready` and exits cleanly instead of
staying live-but-unqueryable. Shutdown `stopping` updates deliberately keep
the C LOG+continue best-effort form so an unwritable pid file never wedges
shutdown. `RecheckDataDirLockFile` now treats open/read EROFS/EIO (plus C's
ENOENT/ENOTDIR) as invalid, triggering ServerLoop's immediate shutdown; other
ambiguous/transient errnos keep C's "continuing anyway" behavior. Unit tests in
`miscinit` and `postmaster` cover strict FATAL vs shutdown LOG+continue, normal
add/recheck, errno classification, and readiness fail-fast without publishing
hot-standby state; existing postmaster lifecycle/crash-restart/startup-failure
tests pass offline. **Live re-validation is still required**: rerun the
privileged `eio` drill on a fresh Linux fast-profile artifact and confirm the
pgrust log shows `FATAL: could not write to file "postmaster.pid": Read-only
file system` (or the open/read equivalent) with the top-level supervisor
process exiting nonzero rather than remaining alive, and that a writable
restart still recovers rows 1,3. Do not treat this static fix as live EIO
evidence.

W109 follow-up (2026-12-23, **live eio rerun on current artifact**): fixed two
harness timing/recovery issues that had hidden the crash-restart outcome, then
re-ran `eio` for native PG18 (reference) and a fresh Linux arm64 fast-profile
pgrust artifact of `7b966c5883` (includes W102). Artifact/digests and full
commands are recorded in `docs/production/fault-injection-pgrust-results.md`
("W109 follow-up"); external artifacts live under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/`.

- **Restore/remount harness fix:** after dm-error makes ext4 `emergency_ro`,
  the old helper stopped at the first failed step (e.g. busy `umount` left the
  read-only superblock mounted, so `dmsetup suspend` lockfs failed with EROFS).
  The helper now retries `umount`, falls back to lazy unmount only after
  verifying no `/proc` holders remain, uses `dmsetup suspend --nolockfs
  --noflush`, reloads/resumes linear, retries mount (offline `e2fsck -fy` last
  resort), and preserves `helper.log` in the kept run directory.
- **Settle window before declaring "stayed alive":** the old mode queried and
  SIGINT-stopped the server immediately after the EIO transaction failure. On
  pgrust that raced the crash supervisor: the SIGINT produced a graceful
  `LOG: received fast shutdown request` / best-effort `LOG: could not write to
  file "postmaster.pid": Read-only file system`, masking the crash-restart
  path. The mode now waits a bounded settle window (`FAULT_DRILL_EIO_SETTLE_SECS`,
  default 10 s) for a crash-restarting server to exit before treating it as
  alive, and on pgrust asserts nonzero supervisor exit plus a typed FATAL on
  `postmaster.pid` EROFS/EIO.
- **Live results:** native PG18.7 `eio` **PASS** (transaction rc=2 `PANIC:
  could not fdatasync ... Input/output error`, postmaster exit rc=134, restore
  ok, restart recovered only row 1, post-recovery row 3 committed, final rows
  1,3). Current pgrust `eio` **PASS** (transaction rc=2 same PANIC plus signal
  6 backend abort, crash supervisor logged `all server processes terminated;
  reinitializing`, new generation failed fast with `FATAL: could not remove old
  lock file "postmaster.pid": Read-only file system`, supervisor exited rc=1;
  restore ok, restart log shows crash recovery, recovered only row 1, failed
  row 2 absent, post-recovery row 3 committed, final rows 1,3). Current pgrust
  `wal_truncate` also **PASS** (PANIC + controlled startup signal 6, no Rust
  panic text, restart rc=1).
- **W102 live-confirmation nuance:** the live EIO FATAL arrives in the
  pre-existing `CreateDataDirLockFile` stale-lock-removal path
  (`could not remove old lock file "postmaster.pid": Read-only file system`),
  because on a read-only crash restart the old pid file cannot be unlinked
  before the new strict `AddToDataDirLockFileStrict` startup/readiness writes
  run. Replaying the old W101 artifact with the settle-window harness produces
  the same typed FATAL and supervisor rc=1, so W101's
  "supervisor stayed alive/live-but-unqueryable" observation was a harness
  SIGINT race, not a W102-only delta. The strict readiness/status write path
  remains unit-tested rather than separately live-exercised; the live contract
  confirmed here is typed FATAL on `postmaster.pid` EROFS with supervisor exit
  nonzero and committed-only recovery after device restore.
- **Harness fallback self-test:** a focused privileged-container test kept a
  process cwd at the mount root while requesting `restore_linear`; the helper
  retried `umount`, logged the lazy-unmount fallback, waited for the holder to
  exit, remounted linear, preserved data, and cleaned up dm/loop state
  (`restore_response=ok`, `FALLBACK_TEST_PASS`, `CLEANUP_OK`). Shell validation:
  `bash -n`, `shellcheck` (exit 0), `--dry-run --modes eio` + JSON validation
  all passed.

Caveats: this is a static whole-device `dm-error` outage (all reads/writes
fail, ext4 goes read-only), not a timed/flaky outage, not a partial/torn write,
and not a power cut. It exercises the `fdatasync` error-return path (hence
related to, but not a substitute for, the `fsync` mode).

## 4. Combined run matrix

| Environment / target | Command modes | Result |
|---|---|---|
| `postgres:18 --user postgres --network none` (unprivileged, template in matrix doc) | default all | **PASS_WITH_SKIPS** — 5 PASS, 0 FAIL, 3 SKIP (`enospc` SKIP: mount must be superuser; `eio` SKIP: privileged loop/dm unavailable; `fsync` SKIP) |
| `postgres:18 --privileged --network none` (no extra packages) | default all | **PASS_WITH_SKIPS** — 6 PASS, 0 FAIL, 2 SKIP (`enospc` PASS via auto 64 MB tmpfs; `eio` SKIP: missing `dmsetup`/`mkfs.ext4`; `fsync` SKIP) |
| `postgres:18 --privileged` + `dmsetup e2fsprogs util-linux` | `--modes all` | **PASS_WITH_SKIPS** — 7 PASS, 0 FAIL, 1 SKIP (`enospc` PASS, `eio` PASS; `fsync` SKIP) |
| `rust:1.96-bookworm --privileged` + tools + fast-profile artifacts, `--target-flavor pgrust --experimental-pgrust` | `--modes all` | **PASS_WITH_SKIPS** — 6 PASS, 0 FAIL, 2 SKIP (`enospc` PASS, `eio` PASS; `checkpoint_interrupt` SKIP on that pre-W129 artifact; `fsync` SKIP). Experimental, not production evidence. |
| `rust:1.96-bookworm --network none` + W129 fast-profile artifact, `--target-flavor pgrust --experimental-pgrust` | `--modes kill9,page_corruption,wal_truncate,wal_corruption,checkpoint_interrupt` | **PASS** — 5 PASS, 0 FAIL, 0 SKIP (W129 `checkpoint_interrupt` via test-only hold hook; experimental, not production evidence) |
| `postgres:18 --privileged`, pre-mounted 64 MB tmpfs, non-root + `--enospc-dir` | `--modes enospc` | **PASS** — 1 PASS, 0 FAIL, 0 SKIP |

W129 replaces the pgrust `checkpoint_interrupt` SKIP with a test-only
`PGRUST_TEST_CHECKPOINT_HOLD` marker/release hook path (§4.2); old pgrust
binaries without the hook still return an explicit SKIP. W114 adds a `--modes
fsync` error-return lane (below); `fsync` still has an explicit SKIP whenever
its Linux/compiler/procfs/dynamic-link prerequisites are unavailable.

## 4.1 W114 one-shot LD_PRELOAD WAL fsync/fdatasync EIO error-return lane

Status: W114 deliverable, 2026-12-23. This adds a deterministic **syscall
error-return** test for the durability fsync path; it is **not** a silent-loss,
torn-write, or power-cut test. No Rust/product code was changed. Live
execution on both targets produced explicit **SKIP** (not PASS) because the
failed transaction's already-written WAL record was replayed after restart;
the exact evidence is recorded below.

- Helper `scripts/ops/fsync_fault_shim.c` (built in the run directory with
  `cc`/`gcc`) intercepts `fsync`/`fdatasync` and, when a one-shot trigger file
  exists and the descriptor resolves under `/proc/self/fd` to a path containing
  `pg_wal/`, atomically consumes the trigger with `unlink(2)`, appends an
  injection record (`injected fdatasync EIO fd=... path=... pid=... tid=...`)
  and returns `-1` with `errno=EIO` **without calling the real sync**. All
  later syncs (crash recovery/restart) run normally. `scripts/ops/test_fsync_fault_shim.sh`
  is the offline shim self-test (arm/consume, path filter, fdatasync+fsync).
- `mode_fsync` builds the shim, starts a disposable checksummed cluster with
  `fsync=on`, `synchronous_commit=on`, seeds row 1 and `CHECKPOINT`s, arms one
  trigger, runs `BEGIN; INSERT row 2; COMMIT;` (expects nonzero error/PANIC,
  never `COMMIT` success), waits for crash restart/recovery (or controlled
  nonzero exit + manual restart), asserts `PANIC:` + `could not
  fdatasync|fsync` + crash-recovery log evidence, checks committed row 1 and
  exact row 2 outcome, then commits+checkpoints row 3 and verifies final rows.
  A PASS requires row 2 to be absent after recovery; observed row-2 replay
  returns explicit **SKIP** with the live evidence (not counted as PASS).
- Explicit **SKIP** (not PASS) when not Linux, `/proc/self/fd` missing, no C
  compiler, or server binary not dynamically linked against libc. Native `postgres:18 --user postgres
  --network none` (no compiler) is an explicit SKIP.

Environment: macOS arm64 Docker 29.8.2 (`Linux 7.2.12-orbstack-00394-gbecdd6130068`
aarch64); native `postgres:18` (`sha256:5bf055c7...`, PostgreSQL 18.7-1.pgdg13+5)
with in-container `apt-get install gcc libc6-dev` (network bridge); pgrust
`rust:1.96-bookworm` (`sha256:a339861a...`, existing gcc) with network none and
the read-only `w109-current` fast-profile artifact built from `7b966c5883`
(`postgres 5cf8d182a00befe1704ffe7abda41149ece188e28d50953873f2b104ad365370`,
`initdb 3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`,
`psql 24fb963ceb13d43aa4ea80cbcef4afb7f383531b71e1487d5f8a19a95f5dc876`).

Canonical live commands:

```bash
# Native PG18.7 (workspace mounted read-only; compiler installed in disposable container)
docker run --rm --init --network bridge \
  --tmpfs /tmp:rw,exec,nosuid,nodev,size=512m \
  -v "$PWD:/repo:ro" \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w114-fsync/native-keep:/work:rw \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w114-fsync:/out:rw \
  -w /repo postgres:18 bash -c '
    set -e
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/out/logs/native-apt.log 2>&1
    apt-get install -y -qq gcc libc6-dev >>/out/logs/native-apt.log 2>&1
    bash scripts/ops/fault_injection_drill.sh --modes fsync --timeout 60 --keep \
      --work-dir /work --report /out/evidence/native-fsync.md \
      --json-report /out/evidence/native-fsync.json
  '

# pgrust experimental artifact (network none, existing gcc)
docker run --rm --init --network none \
  --tmpfs /tmp:rw,exec,nosuid,nodev,size=512m \
  -v "$PWD:/repo:ro" \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/bin:/pgrust-bin:ro \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w114-fsync/pgrust-keep:/work:rw \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w114-fsync:/out:rw \
  -w /repo rust:1.96-bookworm bash -c '
    set -e
    id postgres >/dev/null 2>&1 || useradd -m -s /bin/bash postgres
    chown postgres /work
    bash scripts/ops/fault_injection_drill.sh \
      --target-flavor pgrust --experimental-pgrust --pg-bin /pgrust-bin \
      --modes fsync --work-dir /work --timeout 60 --keep \
      --report /out/evidence/pgrust-fsync.md \
      --json-report /out/evidence/pgrust-fsync.json
  '
```

| Target | Mode | Result | Injected syscall / errno and live behavior |
|---|---|---|---|
| Native PG18.7 | `fsync` | **SKIP** (2 s, rc=0; injection executed, not counted PASS) | `injected fdatasync EIO fd=10 path=.../pg_wal/000000010000000000000001 pid=576`; COMMIT rc=2 with `PANIC: could not fdatasync file "000000010000000000000001": Input/output error`; backend signal 6, `all server processes terminated; reinitializing`, crash recovery (`database system was interrupted`/`redo starts at 0/17A9E80`) and ready; row 1 present, **row 2 replayed/visible**, post-recovery row 3 committed (final rows 1,2,3); failed-row-not-committed invariant not met. |
| pgrust `7b966c5883` fast-profile | `fsync` | **SKIP** (2 s, rc=0; injection executed, not counted PASS) | `injected fdatasync EIO fd=87 path=.../pg_wal/000000010000000000000001 pid=89 tid=147`; COMMIT rc=2 with the same `PANIC: could not fdatasync ... Input/output error`; backend signal 6, crash supervisor reinitialized, crash recovery (`database system was interrupted`/`redo starts at 0/17961C8`) and ready; row 1 present, **row 2 replayed/visible**, post-recovery row 3 committed (final rows 1,2,3); no Rust `panicked at`/`Box<dyn Any>` lines; failed-row-not-committed invariant not met. Experimental, not production evidence. |
| Unprivileged `postgres:18 --user postgres --network none` | `fsync` | **SKIP** (0 s) | Explicit SKIP: no C compiler (cc/gcc/clang) available to build the LD_PRELOAD fsync shim; not counted as PASS. |

Exact harness injections (`inject.log`):

```text
# native
injected fdatasync EIO fd=10 path=/work/fd.VtRb6r/fsync/data/pg_wal/000000010000000000000001 pid=576 tid=576
# pgrust
injected fdatasync EIO fd=87 path=/work/fd.0f5ucL/fsync/data/pg_wal/000000010000000000000001 pid=89 tid=147
```

Client stderr (`tx_fsync.err`, both targets):

```text
PANIC:  could not fdatasync file "000000010000000000000001": Input/output error
server closed the connection unexpectedly
	This probably means the server terminated abnormally
	before or while processing the request.
```

Server logs (`postgres.log`; native first, pgrust second):

```text
# native PG18.7
PANIC:  could not fdatasync file "000000010000000000000001": Input/output error
LOG:  client backend (PID 576) was terminated by signal 6: Aborted
LOG:  all server processes terminated; reinitializing
LOG:  database system was interrupted; last known up at 2026-12-22 18:31:49 UTC
LOG:  database system was not properly shut down; automatic recovery in progress
LOG:  redo starts at 0/17A9E80
LOG:  redo done at 0/17AFAB0 ...
LOG:  database system is ready to accept connections
```

```text
# pgrust 0.4-beta, fast-profile artifact 7b966c5883
PANIC:  could not fdatasync file "000000010000000000000001": Input/output error
LOG:  client backend (PID 1043) was terminated by signal 6: Aborted
LOG:  all server processes terminated; reinitializing
LOG:  database system was interrupted; last known up at 2026-12-22 18:31:41 UTC
LOG:  database system was not properly shut down; automatic recovery in progress
LOG:  redo starts at 0/17961C8
LOG:  redo done at 0/179DA10 ...
LOG:  database system is ready to accept connections
```

**Semantics caveat (important):** the failed transaction did not return
success (COMMIT rc=2 + PANIC), but its WAL commit record had already been
written with `write(2)` before the intercepted `fdatasync` failed. Recovery
replayed that record, so row 2 became visible after restart. That is the real
PostgreSQL/pgrust behavior for an fsync **error return** with the kernel still
holding the written page cache; the outcome of a transaction after an fsync
error is ambiguous. Because the required failed-row-not-committed invariant is
not met, `mode_fsync` returns explicit **SKIP** (not PASS) with this complete
evidence and still verifies row 1 survival and post-recovery row 3 commit. It
does not simulate lost unsynced pages, torn writes, reordered writes, or a
power cut; those need dm-flakey/dm-flonum or a VM/hardware power-cut runner (§6).

Artifacts/evidence (outside repo):
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w114-fsync/` with
`logs/{native-fsync.txt,pgrust-fsync.txt,skip-unprivileged.txt,artifact-sha256.txt,static-and-dryrun.txt,shim-self-test.txt,native-default-unprivileged.txt,pgrust-regression.txt}`,
`evidence/{native-fsync,pgrust-fsync,skip-fsync,native-default-unprivileged,pgrust-regression}.{md,json}`,
`native-keep/fd.VtRb6r/fsync/`, `pgrust-keep/fd.0f5ucL/fsync/`.

Validation: `bash -n` + `shellcheck` (0.12.0) on both changed shell scripts;
`scripts/ops/test_fsync_fault_shim.sh` PASS in `rust:1.96-bookworm` (compile,
path filter, one-shot fdatasync/fsync EIO); `--dry-run --modes fsync` JSON
valid; native/pgrust live injection runs returned explicit **SKIP** (0 PASS,
0 FAIL, 1 SKIP) with exact replay evidence, and unprivileged skip run rc=0
with JSON status `PASS_WITH_SKIPS` (not counted as PASS). Regression checks:
unprivileged native default still 5 PASS/0 FAIL/3 SKIP and pgrust
`kill9`/`wal_truncate` still PASS.

## 4.2 W129 test-only checkpointer hold hook and pgrust `checkpoint_interrupt` PASS

Status: W129 deliverable, 2026-12-23. Live Linux aarch64 experimental PASS on
a fresh fast-profile pgrust artifact, plus offline unit/script validation.
pgrust's checkpointer is an in-process thread, so the native `SIGSTOP` path
does not apply. Instead, `crates/backend/postmaster/checkpointer/src/lib.rs`
adds a narrow **test-only, default-off** hook:

- Enabled only when the server process environment has
  `PGRUST_TEST_CHECKPOINT_HOLD=<existing-directory>` at startup; optional
  `PGRUST_TEST_CHECKPOINT_HOLD_TIMEOUT_MS` (default 60000 ms, clamped
  1..=600000). With the env var unset the hook is one `OnceLock` check and
  does nothing (no dependency/Cargo.lock change).
- Just before a normal checkpoint starts (no locks/critical section held,
  before request flags are consumed and before `ckpt_started`/`ckpt_done`
  change), the checkpointer writes `<dir>/checkpointer.held` (pid/seq/flags)
  atomically and polls for `<dir>/checkpointer.release`. The release file is
  consumed with the marker; timeout or shutdown request ends the wait and
  cleans up; restartpoints/recovery are never held; marker I/O failure
  disables the hook fail-open with a LOG line. The hook cannot mutate
  checkpoint state; it only delays a pending checkpoint.
- `scripts/ops/fault_injection_drill.sh` pgrust `checkpoint_interrupt` starts
  the server with the hold env, releases the baseline checkpoint hold
  (marker seq=1 cleaned), commits rows 2-500, opens uncommitted row 9999,
  issues pending `CHECKPOINT`, verifies marker seq=2 while the client stays
  blocked and `checkpoint starting/complete` counts do not change, kills the
  whole process tree while held, restarts without the env, and verifies crash
  recovery plus 500 committed / 0 uncommitted (`9999` absent). Missing hook
  string in the binary returns explicit SKIP, never PASS.

Artifact/live results (external:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w129-ckpt/`): fresh
`rust:1.96-bookworm` fast-profile build of the W129 working tree (84 s,
`BUILD_RC=0`), `postgres` SHA-256
`6aa1a6337d514cf18b2c75fe33b85aa02deef82ee66e9713b986bba46b47f17f`. Live
unprivileged container runs:

| Target / mode | Result | Evidence |
|---|---|---|
| pgrust `checkpoint_interrupt` | **PASS** (2 s) | marker baseline `pid=1000 seq=1 flags=0`, pending `pid=1000 seq=2 flags=0`; pending `CHECKPOINT` blocked, starts=1/completes=1 unchanged; crashed postmaster + 1 child; restart `database system was interrupted`/`redo starts at 0/1796BF8`, query `500\|0\|1\|500` (count\|uncommitted-9999\|min\|max) |
| pgrust 5-mode regression (`kill9,page_corruption,wal_truncate,wal_corruption,checkpoint_interrupt`) | **PASS** (5 PASS/0 FAIL/0 SKIP) | unchanged W101/W109 behavior for kill9/page/WAL modes plus checkpoint_interrupt PASS |
| old `w109-current` artifact `checkpoint_interrupt` | **SKIP** (explicit) | binary lacks `PGRUST_TEST_CHECKPOINT_HOLD`; not counted PASS |
| native PG18.7 `checkpoint_interrupt` | **PASS** (2 s) | checkpointer pid SIGSTOPped, pending `CHECKPOINT` blocked (starts=1/completes=1), 10 children killed, restart recovered 500/0 rows |

Offline: `cargo test -p checkpointer --locked --offline --lib` 19 passed (7 new
hook tests covering default-off, timeout/overflow bounds, release/cleanup/seq
advance, seq wrap, bounded timeout cleanup, shutdown abort, fail-open disable);
`cargo clippy -p checkpointer --all-targets --locked --offline --no-deps -- -D
warnings` OK; `bash -n` + `shellcheck` OK; security ratchet unchanged/OK. Full
commands/log excerpts are in `docs/production/fault-injection-pgrust-results.md`
("W129 follow-up"). Caveat: this freezes a pending checkpoint before any write
or progress begins, not mid-checkpoint buffer/fsync writes; one arm64
fast-profile build only, experimental/not production evidence.

## 5. fsync failure and power-loss feasibility

Probes in this Docker Desktop privileged container:

- `dm-flakey` / `dm-flonum` are unavailable (no kernel module tree in the
  container; `dmsetup targets` lacks both targets; table loads fail with
  `Invalid argument`). These targets are the usual way to drop writes,
  fail writes on a schedule, or inject torn/partial writes.
- Static `dm-error` is available and now covered by `eio`, but it surfaces as
  an immediate EIO/PANIC rather than silently losing previously "successful"
  unsynced writes. ext4 also remounts read-only, which is a conservative
  response that does not test write-order/cache-loss durability.
- W114 ships `scripts/ops/fsync_fault_shim.c` (LD_PRELOAD one-shot
  `fsync`/`fdatasync` EIO interposer) and its self-test, and wires `fsync`
  mode to inject into a WAL flush. This covers error-return handling only; it
  cannot model lost volatile cache/page-cache contents, reordered writes, torn
  sectors, or a power cut, and the live run confirmed that an already-written
  WAL record is replayed after the sync error (ambiguous commit outcome).
- A real power cut (host/VM hard power off) is not possible from inside a
  container; it needs a dedicated Linux runner/VM where the disk backing file
  and power state are controlled externally.

Accordingly `fsync` mode runs the error-return drill but only records PASS if
the injected EIO actually fires, the client fails with PANIC/no success, crash
recovery runs, committed row 1 survives, AND the failed row is absent; the
observed row-2 replay yields explicit **SKIP** (never counted as PASS).
Unsupported environments are also explicit **SKIP**. True silent loss, torn
writes, and power cuts remain explicit SKIP/hardware-lab gaps.

## 6. Concrete hardware/VM lab plan for fsync/power-loss (dedicated Linux runner)

Use a disposable Linux VM or physical runner with root, kernel modules, and a
scratch disk/loop image. Run one fault drill at a time (device-mapper/loop are
machine-global). Suggested sequence:

1. **VM / disk setup** (QEMU/libvirt on a dedicated runner; never on a shared
   host):
   - Create a disposable qcow2 or raw image, attach as virtio-blk (`cache=none`
     or `cache=writeback` to model different write caches), install the distro
     and build/install the target PG18/pgrust binaries and share tree.
   - Keep the repository and test reports outside the faulted volume; use a
     non-root `postgres` user; `listen_addresses=''` / private socket.
2. **dm-flakey timed write drop/error** (needs `dm-flakey` module loaded):
   ```bash
   modprobe dm-flakey
   fallocate -l 512M /var/tmp/fi.img
   LOOP=$(losetup -f --show /var/tmp/fi.img)
   SZ=$(blockdev --getsz "$LOOP")
   # 30s up, 10s down; down interval drops writes (use error_writes to fail them)
   dmsetup create fi-flaky --table "0 $SZ flakey $LOOP 0 30 10 1 drop_writes"
   mkfs.ext4 -F /dev/mapper/fi-flaky
   mount /dev/mapper/fi-flaky /mnt/fi
   ```
   Run the server/data dir on `/mnt/fi` with `fsync=on`,
   `synchronous_commit=on`, `full_page_writes=on`, `data_checksums=on`. Commit
   known rows, let the down interval drop writes (or `error_writes`), crash /
   power off the VM during the window, reboot, restore a clean linear table if
   needed, restart the server, and assert committed rows survive as required
   by the chosen durability contract and failed/uncommitted rows stay absent;
   check checksums/WAL recovery logs. Extend `fault_injection_drill.sh` with
   this timing-aware backend once the runner is available.
3. **dm-flonum / partial-torn writes** (requires a kernel with the dm-flonum
   patch or QEMU `blkdebug`/`blkverify` fault injection):
   ```bash
   modprobe dm-flonum
   # fail/drop writes over selected byte ranges/times (consult the flonum docs)
   dmsetup create fi-flonum --table "0 $SZ flonum $LOOP ..."
   ```
   Use it to exercise torn pages/partial records (not just whole-device
   errors), combined with checksums and `wal_truncate`/`wal_corruption` checks.
4. **scsi_debug / QEMU block-error injection** (alternative for device-level
   EIO/abort/media errors):
   ```bash
   modprobe scsi_debug dev_size_mb=256
   # /dev/sdX is the pseudo SCSI disk; create fs and use sg3-utils/sysfs
   # injection knobs or QEMU blkdebug inject-error events to fail specific I/O.
   ```
   QEMU `-blockdev driver=file,...` + `blkdebug` can inject errors on selected
   events (for example write/fsync) and is a good fit for CI on a Linux runner
   with nested virtualization.
5. **True power-cut test:** commit a transaction, then hard power off the VM
   (`virsh destroy` or `kill -9` on QEMU) or cut a physical machine's power via
   IPMI/switched PDU; bring it back up, run fs recovery/remount, start the
   server, verify committed vs uncommitted rows and checksum/WAL recovery.
   Repeat across `fsync=on/off`, `synchronous_commit=on/off`, and with/without
   explicit `CHECKPOINT`; on real hardware verify the disk write cache setting
   (`hdparm -W`/`sdparm`) because a lying write cache can lose committed data.
6. **fsync syscall error-return shim (now shipped; error-path only):**
   `scripts/ops/fsync_fault_shim.c` is exercised in W114 (§4.1) and can be
   extended on a dedicated runner. It makes selected fsync/fdatasync calls
   return EIO and checks PANIC/abort and restart recovery; the live run
   returned explicit SKIP because the failed row's WAL record was replayed,
   and it does not test lost unsynced pages; VM/hardware power cut (item 5) is
   still required.

## 7. Updated `fault_injection_drill.sh` usage

New/changed behavior (native PG18 unchanged when privileged features are
unavailable):

- `--enospc-dir DIR` (or `FAULT_DRILL_ENOSPC_DIR=DIR`): pre-mounted small
  writable filesystem (tmpfs recommended; total <= 1 GiB; free >= 45 MiB).
- `--enospc-size MB` (or `FAULT_DRILL_ENOSPC_SIZE`, default 64, range 48–1024):
  size of the tmpfs auto-mounted by the root branch in a privileged container.
- `enospc`: real fill/rollback/temp-error/restart drill as above; explicit
  SKIP (exit 99 path) when no small mount is available, with exact mount/tool
  reason.
- `eio`: privileged loop+device-mapper error drill as §3; explicit SKIP with
  setup reason when root/privileged dm/loop tooling is unavailable. Root in a
  privileged container auto-provisions 128 MB loop-backed ext4 over dm-linear,
  uses the W109 robust restore/lazy-unmount fallback, keeps `helper.log` in
  `$RUN_DIR/eio/`, and cleans up dm/loop/mount on exit. `FAULT_DRILL_EIO_SETTLE_SECS`
  (default 10) bounds the post-EIO crash-restart settle wait.
- `fsync`: one-shot LD_PRELOAD WAL `fdatasync`/`fsync` EIO error-return drill
  (W114, §4.1), with explicit SKIP when Linux/`/proc/self/fd`/C compiler/
  dynamic-link prerequisites are missing or when the failed WAL record is
  replayed after the sync error (observed live; not counted as PASS);
  `--help` and `--dry-run` list it without starting servers. Does not model
  power loss/lost unsynced pages.
- `checkpoint_interrupt` on pgrust (W129, §4.2): uses the test-only
  `PGRUST_TEST_CHECKPOINT_HOLD` marker/release hook (baseline release +
  pending hold + crash + restart); explicit SKIP when the binary lacks the
  hook; native PG18 still uses `SIGSTOP` unchanged.

Validated:

| Check | Result |
|---|---|
| `bash -n scripts/ops/fault_injection_drill.sh` | OK |
| `shellcheck scripts/ops/fault_injection_drill.sh` (0.12.0) | OK (exit 0) |
| `--help` | OK, documents `enospc`/`eio`/`fsync` and `--enospc-dir`/`--enospc-size` |
| `--dry-run --modes kill9,enospc` and default dry-run | OK, exit 0, every mode SKIP/DRY_RUN, valid JSON |
| `--target-flavor pgrust --dry-run` without `--experimental-pgrust` | expected gate exit 3 |
| UNPRIVILEGED DEFAULT RUNS | `postgres:18 --user postgres --network none` default = 5 PASS 0 FAIL 3 SKIP |
| PRIVILEGED RUNS | plain `postgres:18` default = 6 PASS 0 FAIL 2 SKIP; with lab tools `--modes all` = 7 PASS 0 FAIL 1 SKIP; pgrust + tools `--modes all` = 6 PASS 0 FAIL 2 SKIP |
| CLEANUP | after runs, `dmsetup ls` = `No devices found`, `losetup -a` empty, no `fd-eio`/`fd-enospc` mounts; temp run dirs removed |
| W114 fsync shim self-test | `scripts/ops/test_fsync_fault_shim.sh` PASS in `rust:1.96-bookworm` (compile, path filter, one-shot fdatasync/fsync EIO) |
| W114 fsync dry-run/live | `--dry-run --modes fsync` exit 0 JSON valid; live native PG18.7 and pgrust `w109-current` returned explicit **SKIP** (0 PASS/0 FAIL/1 SKIP) with WAL row-2 replay evidence; unprivileged no-compiler explicit SKIP |
| W129 pgrust checkpoint_interrupt | live Linux fast-profile artifact: **PASS** (1 PASS/0 FAIL/0 SKIP, marker seq 1->2, starts/completes unchanged, restart 500 committed/0 uncommitted); 5-mode pgrust regression 5 PASS; old artifact explicit SKIP; native PG18.7 `checkpoint_interrupt` PASS; checkpointer 19 unit tests + clippy OK |

## 8. Remaining hardware-lab needs / NEEDS-VERIFICATION

- **fsync silent failure / power loss:** W114's `fsync` mode only injects a
  syscall EIO error return (client PANIC + crash recovery, with already-written
  WAL replay observed; result explicit SKIP, not PASS). Silent loss of unsynced
  pages, torn/partial writes, and true power cuts are not simulated; they need
  dm-flakey `drop_writes`/`error_writes`, dm-flonum/torn-write fault injection,
  or VM/hard power-cut testing on a dedicated Linux runner (§6).
- **ENOSPC on real filesystems (ext4/xfs), not just tmpfs:** tmpfs ENOSPC
  exercises kernel ENOSPC on data/WAL/temp writes and rollback/restart, but
  real ext4 metadata/journal allocation failure and delayed-allocation ENOSPC
  should also be tested in the VM lab with a filled loop-mounted ext4.
- **EIO breadth:** `dm-error` is a static whole-device outage; timed flaky
  reads/writes, read-only EIO on specific files, partial/torn writes, and
  mid-checkpoint EIO still need dm-flakey/dm-flonum/VM injection.
- **pgrust behavior observations to review:** (a) `initdb` on a 32 MB tmpfs
  aborted with a Rust panic backtrace/signal rather than a clean ENOSPC error
  (48 MB+ worked); (b) under EIO the backend thread Rust-panicked while the
  top-level supervisor process stayed alive with the filesystem read-only;
  (c) pgrust ENOSPC/EIO/checkpoint_interrupt remain experimental fast-profile
  Linux arm64 evidence (W129 `checkpoint_interrupt` uses a test-only env hook,
  not production configuration).
- **Build/host coverage:** x86_64, release/dist and full-feature builds,
  concurrent writers/large dirty-page checkpoints, long soak, and core/crash
  artifact capture remain outside this W44 run.
- Do not run EIO privileged containers concurrently against one Docker VM;
  device-mapper and loop state is VM-global (the harness cleans up, but a
  crash/kill before cleanup can leave a dm/loop behind; check `dmsetup ls` and
  `losetup -a` after hard-killing a container).

## 9. W192 userspace-NBD volatile-cache power-cut drill (2026-12-24)

New files: `scripts/ops/powerloss_nbd_drill.sh` +
`scripts/ops/nbd_powerloss_server.py` (userspace NBD server advertising
FLUSH/FUA; writes are acked into an in-memory pending list and only reach
the backing file on FLUSH/FUA/clean stop) + offline
`scripts/ops/test_powerloss_nbd_drill.sh` (wired into
`verify-all.sh --lane script-dry-runs`). Evidence (outside repo):
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w192-powerloss/`
(`combined-report.json`, per-scenario `evidence-drop2|evidence-tear|
evidence-reorder2/`). Artifact: W168 arm64 release
`pgrust-0.4-beta-linux-aarch64` (commit `f1f6ea6c2e`, tarball SHA-256
`97b6218d...825ae`), extracted `bin/` layout.

**Host/guest probe (honest negatives first):**

| Probe | Host (macOS 27.2.1, Apple M5 Max, arm64) | Privileged OrbStack guest (Linux 7.2.12-orbstack aarch64) |
|---|---|---|
| `/dev/kvm`, qemu | absent; no `qemu-system-*`/`qemu-img` installed (not downloaded) | `/dev/kvm` absent |
| NBD | no `/dev/nbd*`, no `nbd-client` | `/dev/nbd0..3` present (`nbd.nbds_max=4`), `nbd-client` 3.24 (installed in disposable probe image), queue `write_cache=write back`, FLUSH/FUA via `NBD_OPT_GO` handshake |
| ublk | n/a | `/dev/ublk-control` present (not used; NBD path taken) |
| dm targets | n/a | `striped`, `linear`, `error` only — **no `dm-flakey`**, so no dm-flakey power-loss lane |
| ext4 | n/a | real ext4 on kernel NBD device; `e2fsck -fn` clean after every recovery |

**True vs modelled:** TRUE — real kernel NBD block device, real ext4
mount/journal recovery, real pgrust process group SIGKILL, real dropped /
reordered / torn *unflushed* block writes (server stats per scenario),
real committed-vs-uncommitted checks after restart on a new NBD device,
WALGEN/CURRENT agreement, retry publish, read-only offline
`pg_checksums --check --wal-dir`. MODELLED — the volatile write cache is a
userspace Python server; the "power cut" is SIGUSR2 to that server after
freezing it and pgrust with SIGSTOP. NOT tested: physical disk/host power
cut, VM reset/reboot, dm-flakey, host-filesystem durability (the backing
file is fsync'd when the crash image materializes). Production support:
`false` in every report.

**Live results (3 single-scenario runs, each in a fresh privileged
container; `--only`):**

- `powercut-drop-uncommitted`: **PASS** — pending 524288 B dropped (flush
  count 1474, FUA honored); committed columnar+heap rows survived,
  uncommitted row 9001 absent after ext4 recovery + restart.
- `powercut-torn-reorder-uncommitted`: **PASS** — pending 366592 B,
  3072 B torn from the last 4 KiB page, 363520 B persisted reversed;
  same committed-survive / uncommitted-absent outcome.
- `powercut-acked-commits-reorder`: **PASS** — all **214 acknowledged
  commits survived** (sum 23005, row content intact) across a reorder
  cut of 532480 B pending writes; uncommitted publish absent.
- Every run: e2fsck -fn clean, offline `pg_checksums` 0 bad
  checksums/files/WAL generations, WALGEN latest == CURRENT.

**Negatives / gaps recorded (not hidden):**

1. **Crashed NBD device is not freed by this kernel.** After an
   ext4-mounted device's server dies, `/sys/block/nbd0/pid` never clears
   (normal `umount`, lazy `umount`, and repeated `nbd-client -d` all
   leave it; verified manually). Reattaching the stuck device only
   fake-handshakes (new server sees 0 reads/writes). A multi-scenario
   single-container run therefore fails honestly at the first crash;
   `--only` single-scenario containers are the supported shape on this
   kernel, and the stuck pid is recorded in `probe.txt`. Container
   teardown frees the device. Clean (non-crashed) disconnects free
   normally.
2. **`pg_checksums` rejects all-zero future WAL segments.**
   `segment_size_of` derives segment size from every `--wal-dir` file and
   fails with `invalid WAL page magic 0x0000` on the preallocated zero
   segment 2 present after recovery (16 MiB, sha256 `080acf35...`,
   recorded per run). The drill records each segment (name/size/sha256)
   and removes only all-zero segments strictly after the last non-zero
   segment before the unchanged read-only check; fixing
   `pg_checksums` discovery to skip zero future segments is the proper
   follow-up (out of W192 scope).
3. Freeze-vs-FLUSH race: one early run drained pending writes between
   freeze and SIGUSR2 handling (pending_at_crash=0 in server stats);
   the drill asserts `pending_bytes_at_crash > 0` from server stats, so
   such a run fails rather than passing vacuously.
4. No KVM/qemu/dm-flakey on this host: VM-reset power-loss, hardware
   torn-sector, and x86_64 lanes remain open (§6/§8 unchanged).

**W199 rerun (2026-12-28) with W194-fixed `pg_checksums`:** rebuilt
`pg_checksums` from current main in `w168-arm64-builder:rust1.96`
(SHA-256 `bd1ca3fdc7ef3d7e3641203c51e33f6612810eb95ef2d630b36c2cdcdba6a5b2`),
recreated the disposable lab image (`w199-nbd-lab:local`, python3 +
nbd-client); all three single-scenario greedy runs passed on the same W168
arm64 artifact (tarball SHA-256 `97b6218d...825ae`):
drop (pending/dropped 524288 B, flush 1495), tear (pending 2086912 B,
3072 B torn, 2083840 B persisted reversed), reorder (pending 532480 B
reversed across 1 pending write; all 141 acknowledged commits survived,
sum 10011). The W192 delete-the-zero-segment workaround is **removed**:
`pg_wal` is left untouched (`sha256` of `...0002` all-zero segment still
`080acf35a507ac9849cfcba47dc2ad83e01b75663a516279c8b9d243b719643e`),
every run's read-only `pg_checksums --check --wal-dir` passed rc=0 with
`Columnar WAL zero segments skipped: 1` and one `skipped all-zero WAL
segment` diagnostic, plus a corrupt-WAL copy negative control rejected
`invalid WAL page magic 0xD1AA`. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w199-nbd-fixed/`.
Still experimental modelled-cache evidence (`true_power_loss=false`,
`production_supported=false`); VM-reset/dm-flakey/x86_64 remain open.
