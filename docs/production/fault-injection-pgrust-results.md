# Live pgrust fault-injection drill results (experimental)

Status: W28 deliverable (2026-12-22). First recorded live run of the gated
`--target-flavor pgrust --experimental-pgrust` fault-injection path in
`scripts/ops/fault_injection_drill.sh` against a real dev-profile pgrust build.
These results are **experimental characterization on one macOS arm64 host and
one debug build**; they are **not production evidence** and do not close the
G1 fault-injection boundary. Native PostgreSQL 18 remains the verified
reference path and the source of truth for data that cannot be lost.

W44 follow-up (2026-12-22): a Linux arm64 fast-profile run in a privileged
container added real `enospc` PASS and `eio` PASS (6 PASS, 0 FAIL, 2 SKIP:
`checkpoint_interrupt` and `fsync` SKIP); see
`docs/production/fault-injection-lab.md`. That Linux run is still experimental
and not production evidence; the W28 macOS results below remain the historical
record.

W129 follow-up (2026-12-23): added a test-only `PGRUST_TEST_CHECKPOINT_HOLD`
checkpointer hook and updated the pgrust `checkpoint_interrupt` path to use a
marker/release handshake. On a fresh Linux arm64 fast-profile artifact
(`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w129-ckpt/`) pgrust
`checkpoint_interrupt` is **PASS** experimentally (pending `CHECKPOINT` parked
at marker seq=2 with starts/completes unchanged; killed; restart recovered
exactly 500 committed rows, 0 uncommitted, crash recovery logged). Old
artifacts without the hook remain explicit SKIP. Details in the W129 section
below.

Related: `docs/production/fault-injection-matrix.md`,
`docs/production/fault-injection-lab.md`,
`scripts/ops/fault_injection_drill.sh`, `docs/production/live-verification.md`,
`docs/runbooks/operations.md`, and `docs/production/verification-gaps.md`.

## Build, host, and environment

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-21T20:44Z–20:45Z (local 2026-12-22 CST) |
| Host | macOS 27.2.1 (Darwin 27.2.0, `aarch64-apple-darwin`), Apple arm64 |
| Worktree | `/Users/nx3/ws_outrepo/pgrust-wt/w28-fault-pgrust`, branch `swarm/w28-fault-pgrust` |
| pgrust build (read-only) | `/Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug` (w24 worktree HEAD `b655e5de864c34419d8e09afef7f11927e783593`) |
| pgrust `postgres --version` | `pgrust 0.4-beta (PostgreSQL 18.6 compatible)` |
| pgrust `initdb --version` | `initdb (pgrust) 18.6` |
| pgrust `psql --version` | `psql (PostgreSQL) 18.6 (pgrust)` |
| pgrust runtime identity | `PostgreSQL 18.6 (pgrust 0.4-beta, build bd3510b) on aarch64-apple-darwin, 64-bit` |
| pgrust share tree | `<pgrust-bin>/share` (`postgres.bki`, timezone, etc. present) |
| Official PG18 reference tools | `/Users/nx3/hb/bin`: `postgres`/`initdb`/`psql` `18.7 (Homebrew)` |
| Shell/tools | GNU bash 3.2.57 (macOS system bash), ShellCheck 0.12.0, Python 3.9.6 |
| Runtime baseline | `ulimit -s 65520`, `RUST_MIN_STACK=33554432`, `-c io_method=sync -c max_stack_depth=60000`, UTF8 cluster, trust auth on private unix socket, non-default ports `55800`–`55807` |

The pgrust dev debug build emits non-fatal startup log noise (`cost profile:
reference (a debug build)...`, file-descriptor budget, CPU affinity, gravity
catalog/cache warming, memory watchdog). It did not affect the drill results.

## Harness changes (safe, pgrust-path only; no Rust product changes)

`scripts/ops/fault_injection_drill.sh` assumed native PostgreSQL 18 in several
places that do not match pgrust. Only the gated pgrust path was adapted;
native PG18 behavior was preserved and re-verified.

1. **pgrust runtime baseline and share tree.** `init_cluster` and
   `start_pg_server` now run pgrust `initdb`/`postgres` with
   `ulimit -s 65520`, `RUST_MIN_STACK=33554432`, and server GUCs
   `-c io_method=sync -c max_stack_depth=60000`. The staged share tree beside
   the binaries (or `PGRUST_PGSHAREDIR`) is exported as `PGRUST_PGSHAREDIR` and
   `PGRUST_TZDIR` when present. Native PG18 commands are unchanged.
2. **pgrust psql flags and session naming.** pgrust `psql` rejects `-w`
   (`psql: error: unrecognized option "-w"`) and ignores `PGAPPNAME` (sends
   `argv[0]` as `application_name`). The harness adds a `psql_run` wrapper that
   omits `-w` only for pgrust, and for pgrust prefixes the uncommitted-session
   SQL with `SET application_name = 'fault-drill-uncommitted';` so
   `pg_stat_activity` polling works.
3. **Whole-process-tree crash semantics.** pgrust is a threaded server
   generation behind a lightweight crash-supervisor parent (two OS processes,
   no per-backend/checkpointer children). `crash_postmaster` still SIGKILLs the
   top-level PID and its child(ren); `kill9` no longer requires observing a
   child process for pgrust (it still records the observed count) and reports
   the pgrust process-tree wording.
4. **WAL/layout mode fixes.** `wal_truncate` and `wal_corruption` restarts now
   go through `start_pg_server` so the pgrust env/GUC baseline applies on
   restart too. The `wal_truncate` log matcher uses `PANIC:` (not bare
   `PANIC`, which accidentally matched the Rust `panicked` line) and notes the
   pgrust startup panic/abort when observed. The `wal_corruption` result text
   names the target flavor instead of hard-coding PG18.
5. **`checkpoint_interrupt` is an explicit pgrust SKIP (W28; superseded by
   W129).** pgrust's checkpointer is an in-process thread, not a child process
   to `SIGSTOP`. The unadapted path failed with `could not identify checkpointer
   child of postmaster pid ...`; W28 made the harness return an explicit SKIP
   with the architectural reason for pgrust (never counted as PASS). Native
   PG18 still runs the SIGSTOP path; W129 adds the test-only
   `PGRUST_TEST_CHECKPOINT_HOLD` marker/release hook path for pgrust builds
   that contain the hook (old binaries still explicit SKIP).
6. **Gate unchanged.** `--target-flavor pgrust` without `--experimental-pgrust`
   still exits `3`; pgrust runs remain marked experimental/NOT validated
   evidence in Markdown/JSON reports. `--help` and doc examples were updated.

## Live pgrust run and per-mode results

Canonical command (fresh temp `OUT`; disposable run directory under `WORK` was
kept only to capture the log excerpts below, then removed):

```bash
WORK=/private/var/folders/8k/pjmkcq61475bb6m4hxkvqdhw0000gn/T/opencode
OUT=$(mktemp -d "$WORK/w28-pgrust-keep.XXXXXX")
scripts/ops/fault_injection_drill.sh \
  --target-flavor pgrust --experimental-pgrust \
  --pg-bin /Users/nx3/ws_outrepo/pgrust-wt/w24-macos-build/target/debug \
  --work-dir "$WORK" --port-base 55800 --timeout 60 \
  --report "$OUT/pgrust-fault.md" --json-report "$OUT/pgrust-fault.json" \
  --keep
```

Result: **exit 0**, overall `PASS_WITH_SKIPS` (4 PASS, 0 FAIL, 4 SKIP), 12 s.
A second no-`--keep` run with the same options also exited 0 with the same
4 PASS / 4 SKIP result and left no run directory or server processes behind.

| Mode | Result | Seconds | Exact recorded detail |
|---|---|---|---|
| `kill9` | **PASS** | 3 | `kill -9 whole pgrust process tree (top-level crash supervisor + 1 server-generation child) dead; active uncommitted session thread died with the server process; restart recovered committed rows 1-2 and excluded uncommitted row 3; crash-recovery log present` |
| `page_corruption` | **PASS** | 3 | `zeroed 64 bytes in heap block 1 (base/5/16384) with data checksums on; restart ready but SELECT failed rc=1 (ERROR:  invalid page in block 1 of relation "base/5/16384" ); log: page verification failed, calculated checksum 6816 but expected 5748` |
| `wal_truncate` | **PASS** | 3 | `checkpoint WAL segment 000000010000000000000001 truncated at offset 7665784 (through checkpoint record at 0/174F870); restart exited rc=1 as expected; log:  could not locate a valid checkpoint record at 0/174F870; pgrust startup thread also panicked/aborted (Rust panic, signal 6) after reporting PANIC` |
| `wal_corruption` | **PASS** | 3 | `corrupted 64 bytes at offset 7667776 of 000000010000000000000001; pgrust detected WAL corruption and stopped recovery (incorrect resource manager data checksum in record at 0/174FF20), server started with pre-checkpoint seed only (count=1, post-checkpoint transaction invisible)` |
| `checkpoint_interrupt` | **SKIP** (W28; W129 later **PASS** via test-only hold hook) | 0 | `SKIP: pgrust runs the checkpointer as an in-process thread, not a separate child process; there is no checkpointer child to SIGSTOP, so the deterministic pending-checkpoint freeze cannot be injected without product fault hooks (observed process tree: top-level crash-supervisor parent + one server-generation child). Whole-process crash recovery is covered by kill9; pgrust pending/mid-checkpoint interruption remains NEEDS-VERIFICATION; not counted as PASS` |
| `enospc` | **SKIP** | 0 | Explicit SKIP: ENOSPC needs a dedicated fault-injection/small filesystem or privileged mount; not simulated; not counted as PASS. |
| `eio` | **SKIP** | 0 | Explicit SKIP: EIO needs dm-flakey/dm-error, scsi_debug, or another fault-injection block device; not simulated; not counted as PASS. |
| `fsync` | **SKIP** | 0 | Explicit SKIP: fsync failure/power-loss needs block/syscall fault injection or a VM/power-cut harness; not simulated; not counted as PASS. |

### Log excerpts

`initdb` accepted `--data-checksums` (and enables checksums by default):

```text
Data page checksums are enabled.
Success. You can now start the database server using:
```

`kill9` restart log (whole process tree killed; active session was an
in-process thread):

```text
LOG:  starting pgrust 0.4-beta, build bd3510b (PostgreSQL 18.6 compatible)
LOG:  database system was interrupted; last known up at 2026-12-22 04:44:41 CST
LOG:  database system was not properly shut down; automatic recovery in progress
LOG:  redo starts at 0/174FCB0
LOG:  invalid record length at 0/17570C0: expected at least 24, got 0
LOG:  database system is ready to accept connections
```

`page_corruption` query error and server log:

```text
ERROR:  invalid page in block 1 of relation "base/5/16384"

LOG:  page verification failed, calculated checksum 6816 but expected 5748
LOG:  invalid page in block 1 of relation "base/5/16384"
```

`wal_truncate` restart exited `rc=1`; pgrust reported the expected `PANIC`
checkpoint failure but then aborted the startup thread with a Rust panic
(`signal 6`), and the supervisor exited:

```text
LOG:  database system was interrupted; last known up at 2026-12-22 04:44:47 CST
LOG:  could not read from WAL segment 000000010000000000000001, LSN 0/174E000, offset 7659520: read 6264 of 8192
LOG:  invalid checkpoint record
PANIC:  could not locate a valid checkpoint record at 0/174F870

thread 'pg:startup:1002' (8249355) panicked at crates/backend/utils/error/elog/src/stack.rs:607:9:
Box<dyn Any>
LOG:  startup process (PID 1002) was terminated by signal 6: Abort trap: 6
LOG:  shutting down due to startup process failure
LOG:  database system is shut down
```

`wal_corruption` restart stopped redo at the corrupt record and served only the
pre-checkpoint seed:

```text
LOG:  database system was interrupted; last known up at 2026-12-22 04:44:50 CST
LOG:  database system was not properly shut down; automatic recovery in progress
LOG:  redo starts at 0/174F818
LOG:  incorrect resource manager data checksum in record at 0/174FF20
LOG:  redo done at 0/174F8E8 ...
LOG:  database system is ready to accept connections
```

A repeat run with a slightly different checkpoint offset (`corrupt_off` landed
on an 8 KiB WAL page boundary) reported the other accepted corruption error
instead: `invalid magic number FFFF in WAL segment 000000010000000000000001,
LSN 0/1750000, offset 7667712`, stopped recovery the same way, and still served
only the pre-checkpoint seed (`count=1`). Both are covered by the harness's WAL
corruption matcher.

`checkpoint_interrupt` was also attempted before adding the explicit pgrust
SKIP; the unadapted harness failed exactly as expected for the thread model:

```text
fault_injection_drill.sh: [FAIL] checkpoint_interrupt (8s) - failed with exit status 1: could not identify checkpointer child of postmaster pid 67784 (re-run with --keep for logs)
```

## pgrust vs native PostgreSQL 18 differences observed

- **Process model:** pgrust runs one multi-threaded server generation as a child
  of a lightweight crash-supervisor parent process (observed 2 OS processes).
  Backends/checkpointer are threads, not children. `kill -9` must kill the whole
  process tree; the active uncommitted session dies with the server-generation
  process, and restart recovery works (`database system was interrupted`,
  `automatic recovery in progress`, `redo starts at`).
- **Checksums:** pgrust `initdb` accepts `--data-checksums` and says
  `Data page checksums are enabled.` by default; `SHOW data_checksums` is `on`.
  Corrupt page detection, `ERROR: invalid page in block 1 of relation ...`, and
  `page verification failed, calculated checksum ... but expected ...` match the
  native PostgreSQL 18 behavior.
- **WAL truncation/corruption:** detection messages and recovery-stop/serve-seed
  behavior match PG18 semantics. On truncated checkpoint WAL, pgrust logs the
  same `PANIC: could not locate a valid checkpoint record at ...` but then
  additionally panics the startup thread (`Rust panic`, `terminated by signal
  6: Abort trap: 6`) before the supervisor exits `rc=1`; native PG18 exits with
  the PANIC path without a Rust panic. This is a product observation (not a
  harness failure) and did not change the data-safety outcome.
- **Tooling quirks:** pgrust `psql` does not implement `-w` and does not honor
  `PGAPPNAME`; pgrust has no separate `pg_ctl`/checkpointer process. The harness
  now handles these on the pgrust path only.
- **Checkpointer interruption:** the deterministic `SIGSTOP` checkpointer-freeze
  mode cannot be applied to an in-process checkpointer thread; W28 explicitly
  SKIPped it for pgrust. W129 adds the test-only `PGRUST_TEST_CHECKPOINT_HOLD`
  marker/release hook and records an experimental pgrust PASS (pending
  checkpoint frozen before write/progress, killed, committed-only recovery);
  old binaries without the hook remain explicit SKIP, and mid-write
  interruption is still outside this mode.

## Harness validation

- `bash -n scripts/ops/fault_injection_drill.sh` — OK (GNU bash 3.2.57).
- `shellcheck scripts/ops/fault_injection_drill.sh` — OK (ShellCheck 0.12.0,
  exit 0).
- `scripts/ops/fault_injection_drill.sh --help` — OK (exit 0).
- `scripts/ops/fault_injection_drill.sh --target-flavor pgrust --dry-run` —
  **expected gate exit 3** (no `--experimental-pgrust`; no report/server made).
- `scripts/ops/fault_injection_drill.sh --dry-run --modes kill9,enospc ...` —
  exit 0, both modes reported SKIP/DRY_RUN, no server started, JSON valid.
- `scripts/ops/fault_injection_drill.sh --target-flavor pgrust
  --experimental-pgrust --pg-bin ... --modes kill9,checkpoint_interrupt
  --dry-run ...` — exit 0, both modes SKIP/DRY_RUN, pgrust warning printed,
  JSON valid.
- Native PostgreSQL 18 regression after the edits (full default mode set):
  `scripts/ops/fault_injection_drill.sh --pg-bin /Users/nx3/hb/bin --work-dir
  ... --port-base 55820 --timeout 60 --report ... --json-report ...` — exit 0,
  `PASS_WITH_SKIPS` (5 PASS, 0 FAIL, 3 SKIP, ~8 s): `kill9` (9 children),
  `page_corruption`, `wal_truncate`, `wal_corruption`, `checkpoint_interrupt`
  all PASS; `enospc`/`eio`/`fsync` explicit SKIP. Native behavior is unchanged.
- `python3 scripts/ci/check_doc_paths.py` — OK (43 files, 2212 citations
  checked, 0 missing).
- Cleanup: no pgrust or PG18 drill processes remained; disposable run
  directories and temp reports were removed; the w24 build tree was only read
  and never modified.

## W96 follow-up (2026-12-23): fatal/PANIC path hardening (static + unit)

Status: **static/unit validation only**; no new live pgrust drill was run in
this follow-up. The historical W28/W44 live observations above remain the
recorded live evidence and are unchanged.

Root causes addressed:

- **Panic hook produced spurious/default Rust diagnostics.** The process hook
  (`seams_init::install_panic_hook`) suppressed only structured `PgError`
  payloads, so every `PANIC` (`PanicExitThread`) fell through to Rust's default
  hook and logged `thread 'pg:...' panicked at ... stack.rs:607: Box<dyn Any>`.
  Its query diagnostic used `eprintln!`, which panics when stderr writes fail
  (EIO / closed pipe / read-only log), turning a controlled PANIC into Rust's
  `thread panicked while processing panic. aborting` (double-panic process
  abort under EIO). The hook now lives in `elog::install_panic_hook`, classifies
  structured errors and all designed exit payloads
  (`PanicExitThread`/`ProcExitThread`/`KilledBySignal`/`PoolRetireRaw`) via
  `types_error::is_exit_payload` as silent (elog already emitted the
  `PANIC:`/`FATAL:` report), reads the query through a panic-free
  `try_with`/`try_borrow` path, and writes the query line with ignored write
  errors instead of panicking. Plain panics and their query remain loud.
- **Postmaster/supervisor main-thread top boundary only handled
  `ProcExitThread`.** A `PanicExitThread` on the main thread fell into
  `resume_unwind`, producing an uncaught Rust panic (exit 101 / extra
  diagnostics) instead of C-like crash handling. The bin `main` now delegates
  to `postmaster::finish_process_panic`: `proc_exit` keeps its exit code,
  structured `PgError` is reported (exit 1), and `PanicExitThread`, other
  designed exits, and plain panics become `elog::abort_process_after_flush()`
  (process SIGABRT after stdio flush), which the supervisor/crash-signal path
  observes as a crash and restarts/fails per its normal state machine.
- **Runtime pool executor default posture had no crash boundary.** The
  non-pooldb rtpool worker closure ran `body()` without `catch_unwind`, so a
  PANIC (e.g. an exit payload unwinding through a runtime task) killed one
  executor thread without a postmaster announcement and silently shrank the
  pool. `spawn_worker_in` now wraps both pooldb and plain worker arms;
  `rtpool::handle_worker_boundary_panic` announces `PanicExitThread` /
  `KilledBySignal` / plain panics with their C wait status (`SIGABRT` for
  PANIC) so the reaper runs the crash cascade, then respawns the slot. The
  status map now names `PanicExitThread -> SIGABRT` explicitly.
- **Postmaster-lifetime threads swallowed exit payloads or had no boundary.**
  Memory-service threads (`pg:memwatchdog`, `pg:memresident`, `pg:mempurge`,
  `pg:memrelease`, `pg:memlog`), the instance-aux listener/connections, and the
  bgjobs dispatcher/cycle rims used containment `catch_unwind(... let _ = ...)`
  that could swallow `PanicExitThread` (against the fsync/durability law), or
  could let a service thread die silently and leave a half-dead server. New
  `elog::resume_if_exit_panic` re-raises designed exit payloads through inner
  containment layers (plain panics stay contained where intended), and
  `elog::abort_on_exit_panic` renders C abort for a designed exit that reaches
  a postmaster-lifetime thread top (SIGABRT -> supervisor crash/restart).
  bgjobs `contain` / `CycleWork` now rethrow exit payloads before their
  job-crash fallback. `cpool` session-state containment and launch diagnostics
  use the same rethrow guard.
- **Checkpointer/background-writer recovery laundered leaked critical
  sections.** `checkpointer` escalated a leaked critical section with a plain
  string panic; `bgwriter`/`walwriter` reset `CritSectionCount` and recovered.
  All three now route the error through `elog::panic_on_crit_section_escape`
  (PANIC report + flush + `PanicExitThread`) before resetting state, preserving
  the critical-section durability contract. This removed one `panic!` call in
  `checkpointer`; the security ratchet baseline was refreshed for that real
  reduction (panic 1156 -> 1155 workspace; checkpointer 3 -> 2).
- **Startup/checkpointer child boundary made explicit/testable.**
  `launch_backend::run_child_task`'s post-main boundary is extracted as
  `finish_child_task`; unit tests drive startup and checkpointer PANIC
  payloads through it and assert the real `announce_child_exit` seam receives
  `WTERMSIG(SIGABRT)` with Drop glue completed and no process abort.

Regression tests added/updated (all offline, local macOS arm64):

- `elog --lib`: 67 passed (exit-payload containment rethrow + silent-payload
  classification + panic-free query reader).
- `launch_backend --lib`: 27 passed (startup/checkpointer/executor PANIC
  announcement = `SIGABRT`, explicit `PanicExitThread` status mapping).
- `postmaster --lib`: 51 passed (top-boundary classification; child-process
  test proves `PanicExitThread` at the process top yields controlled `SIGABRT`
  with the hook installed and no `panicked at` / `Box<dyn Any>` /
  `panicked while processing panic` output).
- `postmaster --test startup_failure`: 2 passed; `checkpointer --lib`: 12
  passed; `bgwriter --lib`: 1 passed; `walwriter --lib`: 8 passed; `bgjobs
  --lib`: 7 passed; `memruntime --lib`: 56 passed; `instaux --lib`: 15 passed.
- `cargo clippy --locked --offline -p <changed crates> --lib --no-deps -- -D
  warnings` and `main_main --bin postgres` passed; `cargo metadata --locked
  --no-deps`; `security_ratchet.py --check` OK; `git diff --check` OK.

Expected live-run deltas (to confirm on a current artifact, not yet claimed):
`wal_truncate` should keep `PANIC: could not locate a valid checkpoint record`,
announce the startup process terminated by signal 6, log `shutting down due to
startup process failure`, and exit 1 without a Rust `panicked at ... Box<dyn
Any>` line or double-panic abort; EIO backend PANIC should likewise announce
signal 6 and let the supervisor run crash-restart without the hook-induced
process abort. The `postmaster.pid` read-only APPEND failure during EIO crash
restart was logged at LOG level by design in the W44 run; W102 changes
startup/readiness updates to FATAL (see the W102 follow-up below), while
shutdown `stopping` updates stay LOG+continue. Whether the supervisor exits
cleanly once the device is restored still requires live re-validation.

What remains hardware/lab work: rerun `wal_truncate`, `wal_corruption`, and
`eio` against a fresh Linux fast-profile artifact; exercise `postmaster.pid`
EROFS/append failure paths live; `fsync` silent-failure/power-cut,
`checkpoint_interrupt` product hook (W129 later added the test-only hold hook
and experimental PASS; see below), release/x86_64 builds, and crash artifacts
remain open as listed below.

## W102 follow-up (2026-12-23): postmaster.pid EROFS/EIO fail-fast (static + unit)

No live fault drill was run for W102. Root cause of the W44 `eio` pgrust
difference: `miscinit::AddToDataDirLockFile` followed C's LOG+continue on every
open/read/write failure, and `RecheckDataDirLockFile` treated EROFS/EIO open or
read failures as "continuing anyway". On a read-only/EIO data directory a
crash-restarted postmaster generation could fail to persist its
`postmaster.pid` socket/listen/status lines yet still announce recovery-ready,
leaving the top-level supervisor alive with a stale pid file and an
unqueryable server.

Fix (in `crates/backend/utils/init/miscinit/src/lockfile.rs` and postmaster
callers):

- Added `AddToDataDirLockFileStrict`, raising FATAL with the same C message,
  errno, and SQLSTATE when the pid file cannot be opened/read/written.
  Postmaster startup, crash-restart socket/listen lines, and readiness
  transitions (`standby`/`ready`) use it; the readiness write happens before
  announcing ready / `notify_ready`, so a supervised child exits 1 and the
  supervisor exits 1 cleanly instead of staying live-but-unqueryable.
- Shutdown `stopping` status updates in `statemachine.rs` intentionally keep
  `AddToDataDirLockFile` (C LOG+continue) so an unwritable pid file never
  wedges shutdown.
- `RecheckDataDirLockFile` now treats open/read EROFS/EIO (plus C's
  ENOENT/ENOTDIR) as invalid, causing ServerLoop's immediate shutdown; other
  ambiguous/transient errnos keep C's non-fatal "continuing anyway" behavior.

Offline tests added/run: `miscinit --lib` 35 passed (strict FATAL vs shutdown
LOG+continue, errno classification, normal add/recheck); `postmaster --lib` 52
passed (hot-standby readiness fail-fast with no state published, existing
lifecycle/shutdown witnesses); `postmaster --tests` passed (crash_restart 2,
crash_signals 6, lifecycle 2, startup_failure 2); clippy `--all-targets
--no-deps -- -D warnings`, `cargo fmt`, `cargo metadata --locked --no-deps`,
`security_ratchet.py --check`, `git diff --check`, and doc-path check passed.
No live Linux `eio` rerun was performed for W102 itself; W109 below later
replayed `eio` live on a current artifact (typed `postmaster.pid` EROFS FATAL
came from the pre-existing stale-lock removal path; see the W109 caveat).

## W109 follow-up (2026-12-23): live privileged EIO and harness restore fix

Status: **live Linux aarch64 validation of `eio` (and `wal_truncate`) on a
fresh fast-profile artifact of checkout `7b966c58834018b9e05960e437bdecd7b2ed7183`**
(includes W96/W102), plus a native PostgreSQL 18.7 reference `eio` rerun. This
remains experimental pgrust evidence, not production evidence. W109 also fixed
the harness restore/timing issues behind the W101 EIO failure and confirmed
the crash-restart fail-fast behavior leading to typed FATAL on `postmaster.pid`
EROFS with nonzero supervisor exit.

### Artifact and environment

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-22T18:00Z–18:02Z (local 2026-12-23) |
| Worktree / commit | `/Users/nx3/ws_outrepo/pgrust-wt/w109-eio-harness` at `7b966c58834018b9e05960e437bdecd7b2ed7183` (branch `swarm/w109-eio-harness`) |
| Build image | `rust:1.96-bookworm` (`sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`), Linux `7.2.12-orbstack-00394-gbecdd6130068` aarch64 |
| Build command | `cargo build --locked --offline --profile fast-profile -p main_main -p initdb -p psql -j 12` (build deps `build-essential pkg-config libre2-dev libssl-dev python3 procps ca-certificates curl openssl`; host `~/.cargo` bind-mounted read-only as `CARGO_HOME`, target outside repo) |
| Build result | **PASS**, `BUILD_RC=0`, 118 s, no `Cargo.lock` change |
| Artifact (external) | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/bin/` (`postgres`, `initdb`, `psql`, `share/`, `SHA256SUMS`) |
| Binary SHA-256 | `postgres 5cf8d182a00befe1704ffe7abda41149ece188e28d50953873f2b104ad365370`, `initdb 3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`, `psql 24fb963ceb13d43aa4ea80cbcef4afb7f383531b71e1487d5f8a19a95f5dc876` |
| pgrust identity | `pgrust 0.4-beta (PostgreSQL 18.6 compatible)` on `aarch64-unknown-linux-gnu` |
| Native reference | `postgres:18` (`sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529ef48637fae579`), PostgreSQL 18.7 Debian |
| Fault containers | disposable `docker run --rm --init --privileged --network bridge --tmpfs /tmp:rw,exec,nosuid,nodev,size=512m`, repo/artifact read-only, `dmsetup e2fsprogs util-linux` installed in-container, `--work-dir /work-fault --keep` |

Build/record files are outside the repo under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/`: `logs/{build.log,
build-container.log,apt.log,native-eio-current.txt,pgrust-eio-current.txt,
pgrust-wal-truncate-current.txt,w109-helper-fallback-test.txt}`, `evidence/`,
`native-final-keep/fd.apTCCq/`, `pgrust-final-keep/{fd.PRypwE,fd.5xGkYo}/`,
`probe-*`, and `old-artifact-eio-keep/fd.lGEIx4/`.

### Harness changes (`scripts/ops/fault_injection_drill.sh`)

1. **Robust EIO restore/remount:** `restore_linear` now retries `umount`, falls
   back to `umount -l` only after waiting for all `/proc` holders of the mount
   to drain, suspends the error target with `dmsetup suspend --nolockfs
   --noflush` (default lockfs/`freeze_bdev` on an emergency-ro ext4 returns
   EROFS), reloads/resumes `linear`, retries `mount -t ext4` with offline
   `e2fsck -fy` only as a last resort, and copies the helper transaction log
   to `$RUN_DIR/eio/helper.log` on success and failure. It never skips the
   unmount or reloads linear while stale mount/page-cache state is pinned.
2. **Bounded settle window:** after the failed EIO transaction, `mode_eio` waits
   up to `FAULT_DRILL_EIO_SETTLE_SECS` (default 10 s) for a crash-restarting
   server to exit before deciding it stayed alive. Previously it immediately
   queried and SIGINT-stopped the still-running pgrust crash supervisor, which
   raced the crash-restart and produced the misleading W44/W101
   `LOG: received fast shutdown request` + best-effort `LOG: could not write to
   file "postmaster.pid": Read-only file system` instead of the real
   crash-restart failure.
3. **pgrust fail-fast assertion:** for `--target-flavor pgrust`, `mode_eio` now
   requires the crash supervisor to exit nonzero after EIO and the log to
   contain a typed FATAL on `postmaster.pid` with `Read-only file system` or
   `Input/output error`; a live-but-unqueryable supervisor is a FAIL, not a
   PASS. Native PG18 assertions are unchanged.

### Exact live commands

Native PG18 reference:

```bash
docker run --rm --init --privileged --network bridge \
  --tmpfs /tmp:rw,exec,nosuid,nodev,size=512m \
  -v "$PWD:/repo:ro" \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/native-final-keep:/work-fault:rw \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current:/out:rw \
  -w /repo postgres:18 bash -c '
    set -e
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq dmsetup e2fsprogs util-linux >/out/logs/native-final-apt.log 2>&1
    bash scripts/ops/fault_injection_drill.sh --modes eio \
      --work-dir /work-fault --timeout 60 --keep \
      --report /out/evidence/native-eio-current.md \
      --json-report /out/evidence/native-eio-current.json
  '
```

pgrust (experimental):

```bash
docker run --rm --init --privileged --network bridge \
  --tmpfs /tmp:rw,exec,nosuid,nodev,size=512m \
  -v "$PWD:/repo:ro" \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/bin:/pgrust-bin:ro \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/pgrust-final-keep:/work-fault:rw \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current:/out:rw \
  -w /repo rust:1.96-bookworm bash -c '
    set -e
    id postgres >/dev/null 2>&1 || useradd -m -s /bin/bash postgres
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq dmsetup e2fsprogs util-linux >/out/logs/pgrust-final-apt.log 2>&1
    bash scripts/ops/fault_injection_drill.sh \
      --target-flavor pgrust --experimental-pgrust --pg-bin /pgrust-bin \
      --modes eio --work-dir /work-fault --timeout 60 --keep \
      --report /out/evidence/pgrust-eio-current.md \
      --json-report /out/evidence/pgrust-eio-current.json
    bash scripts/ops/fault_injection_drill.sh \
      --target-flavor pgrust --experimental-pgrust --pg-bin /pgrust-bin \
      --modes wal_truncate --work-dir /work-fault --port-base 55900 \
      --timeout 60 --keep \
      --report /out/evidence/pgrust-wal-truncate-current.md \
      --json-report /out/evidence/pgrust-wal-truncate-current.json
  '
```

### Results

| Target | Mode | Result | Evidence |
|---|---|---|---|
| Native PG18.7 | `eio` | **PASS** | Transaction rc=2 `PANIC: could not fdatasync file "000000010000000000000001": Input/output error`; postmaster crash-restart `PANIC: could not open file "global/pg_control": Read-only file system`, exited rc=134; helper restored linear/remounted; restart log shows crash recovery (`redo starts at 0/17A9E68`), recovered only row 1, failed row 2 absent, post-recovery row 3 committed (final rows 1,3). |
| pgrust `7b966c5883` fast-profile | `eio` | **PASS** | Transaction rc=2 same PANIC; backend `terminated by signal 6: Aborted`; crash supervisor logged `all server processes terminated; reinitializing`; next generation logged `FATAL: could not remove old lock file "postmaster.pid": Read-only file system` and supervisor exited rc=1 (no live-but-unqueryable process); helper restored linear/remounted; restart log shows crash recovery (`redo starts at 0/17961B0`), recovered only committed row 1, failed row 2 absent, post-recovery row 3 committed (final rows 1,3). |
| pgrust `7b966c5883` fast-profile | `wal_truncate` | **PASS** | Truncated checkpoint WAL segment; restart exited rc=1; log `PANIC: could not locate a valid checkpoint record at 0/1796790`, `startup process (PID 1002) was terminated by signal 6: Aborted`, `shutting down due to startup process failure`, no Rust `panicked at ... Box<dyn Any>` or double-panic text. |

Current pgrust `eio` log excerpt (`pgrust-final-keep/fd.PRypwE/eio/postgres.log`):

```text
PANIC:  could not fdatasync file "000000010000000000000001": Input/output error
LOG:  client backend (PID 1043) was terminated by signal 6: Aborted
LOG:  terminating any other active server processes
LOG:  all server processes terminated; reinitializing
FATAL:  could not remove old lock file "postmaster.pid": Read-only file system
HINT:  The file seems accidentally left over, but it could not be removed. Please remove the file by hand and try again.
...
LOG:  database system was interrupted; last known up at 2026-12-22 18:02:04 UTC
LOG:  database system was not properly shut down; automatic recovery in progress
LOG:  redo starts at 0/17961B0
LOG:  redo done at 0/17962D0 ...
LOG:  database system is ready to accept connections
```

Helper log (`$RUN_DIR/eio/helper.log`) for the same run:

```text
inject_eio start
+ dmsetup suspend fd-eio-...
+ dmsetup reload fd-eio-... --table 0 262144 error
+ dmsetup resume fd-eio-...
inject_eio ok
restore_linear start
+ umount /tmp/fd-eio.../mnt
+ dmsetup suspend --nolockfs --noflush fd-eio-...
+ dmsetup reload fd-eio-... --table 0 262144 linear /dev/loop0 0
+ dmsetup resume fd-eio-...
+ mount -t ext4 /dev/fd-eio-... /tmp/fd-eio.../mnt
restore_linear ok
```

W102 nuance: the live typed FATAL is the pre-existing stale-lock removal
failure in `CreateDataDirLockFile`, which fires before newly strict
startup/readiness `AddToDataDirLockFileStrict` writes can run. Replaying the old
W101 artifact (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w101-current/bin`)
with the settle-window harness produced the same FATAL-on-remove and rc=1
(`old-artifact-eio-keep/fd.lGEIx4/eio/postgres.log`), so the earlier
"supervisor stayed alive" finding was a harness SIGINT race rather than a
W102-only delta. The `AddToDataDirLockFileStrict` readiness path remains covered
by W102 unit tests, not separately distinguished live by this drill.

Harness validation: `bash -n`, `shellcheck` 0.12.0 (exit 0),
`--dry-run --modes eio` + JSON parse, live native/pgrust runs above, and a
focused fallback self-test (`w109-helper-fallback-test.txt`) that held a
process cwd at the mount root during `restore_linear` (logged
`umount busy; falling back to lazy unmount`, waited for the holder to exit,
remounted, preserved data, and verified dm/loop cleanup: `FALLBACK_TEST_PASS`,
`CLEANUP_OK`).

Remaining blockers: W102 `AddToDataDirLockFileStrict` readiness write path not
separately live-hit; true power loss/torn writes (`fsync` syscall error-return
lane added in W114 below, not a power-cut test); pgrust `checkpoint_interrupt`
product hook (W129 later added the test-only hold hook and experimental PASS);
release/x86_64 builds and crash artifacts remain open.

## Still NEEDS-VERIFICATION

- **`checkpoint_interrupt` on pgrust:** W129 added the test-only
  `PGRUST_TEST_CHECKPOINT_HOLD` marker/release hook and live-validated
  experimental PASS on a fresh fast-profile artifact (pending checkpoint
  frozen before write/progress, killed, committed-only recovery). Mid-write
  checkpoint interruption is still not covered by this mode.
- **fsync failure and true power loss** for both native PG18 and pgrust:
  require timed block fault injection (dm-flakey/dm-flonum) or a VM power-cut
  harness; explicitly SKIPped here. (W44 later passed real tmpfs `enospc` and
  static dm-error `eio` experimentally on Linux fast-profile; see
  `docs/production/fault-injection-lab.md`.)
- **Crash artifacts and supervisor behavior:** this run killed the whole process
  tree and restarted manually; it did not exercise pgrust's internal
  `restart_after_crash` generation restart, external supervisor crash JSON,
  core dumps, or systemd restart policy.
- **Build/host coverage:** one macOS arm64 dev/debug profile build. Release/full
  builds (including columnar/`pgrcolumnar` data), Linux hosts, and staged
  release tarballs are unverified.
- **WAL tail truncation and partial-record edge cases:** existing open gap;
  `wal_truncate` intentionally cuts through the checkpoint record. The W96
  follow-up hardens the startup/checkpointer/postmaster PANIC path and adds
  unit coverage for controlled `SIGABRT` announcements/exit (see the W96
  section above); a fresh live rerun on a current Linux artifact is still
  needed to confirm the old Rust panic/abort line is gone.
- **Concurrency/workload scope:** small single-table workloads only; no large
  dirty-page checkpoint load, concurrent writers, or `fsync=on` power-loss
  durability measurement.

## W101 live replay on a current Linux fast-profile artifact (2026-12-23)

Status: **live Linux aarch64 validation of the W96 PANIC-path hardening** on a
fresh `fast-profile` build of checkout `4fc1e7f8a9` (branch
`swarm/w101-live-validation`). This closes the W96 "fresh live rerun" gap for
`wal_truncate` and `wal_corruption` (and re-confirms `kill9`,
`page_corruption`, and `enospc`); it remains experimental pgrust evidence, not
production evidence. The optional privileged `eio` restore/remount drill did
not pass on this Docker host and remains open (see below).

### Artifact and container environment

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-22T17:36Z (local 2026-12-23) |
| Worktree / commit | `/Users/nx3/ws_outrepo/pgrust-wt/w101-live-validation` at `4fc1e7f8a9288100c29d8e8bda7f66c1e38a8ab8` |
| Build container | `rust:1.96-bookworm` (`rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`), Linux `7.2.12-orbstack-00394-gbecdd6130068` aarch64, Debian 12 bookworm, `rustc`/`cargo 1.96.0` |
| Build deps | `build-essential pkg-config libre2-dev libssl-dev python3 procps ca-certificates curl openssl` installed inside the disposable container; host `~/.cargo` mounted read-only as `CARGO_HOME`, `CARGO_TARGET_DIR` outside the repo |
| Build command | `cargo build --locked --offline --profile fast-profile -p main_main -p initdb -p psql -j 12` |
| Build result | **PASS**, `BUILD_RC=0`, 98 s, 11 pre-existing warnings, no `Cargo.lock` change |
| Artifacts (external) | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w101-current/bin/` (`postgres` 96 MB, `initdb` 4.4 MB, `psql` 5.6 MB, `share/` 5.0 MB) |
| Binaries SHA-256 | `postgres 6e307ae1eb382f15959433c2ea5e70856ebff8b9048d0b4c13a4a11e97074fdb`, `initdb 3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`, `psql 24fb963ceb13d43aa4ea80cbcef4afb7f383531b71e1487d5f8a19a95f5dc876` |
| pgrust identity | `pgrust 0.4-beta (PostgreSQL 18.6 compatible)` on `aarch64-unknown-linux-gnu` |
| Fault container | disposable `docker run --rm --init --privileged --tmpfs /tmp:rw,exec,nosuid,nodev,size=512m` with the artifact and worktree mounted read-only; `dmsetup`, `e2fsprogs`, `util-linux` installed in a temporary image layer for the EIO lab |

Unprivileged modes used the same invocation as W28/W44:

```bash
scripts/ops/fault_injection_drill.sh \
  --target-flavor pgrust --experimental-pgrust --pg-bin /pgrust-bin \
  --modes kill9,page_corruption,wal_truncate,wal_corruption,enospc \
  --work-dir /work-fault --port-base 55900 --timeout 120 \
  --report /out/evidence/w96-fault-pgrust-main.md \
  --json-report /out/evidence/w96-fault-pgrust-main.json --keep
```

Result: **exit 0**, overall **PASS** (5 PASS, 0 FAIL, 0 SKIP), 7 s, with logs
kept under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w101-current/fault-final-w96/fd.ntSUSw/`.

| Mode | Result | Live result detail |
|---|---|---|
| `kill9` | **PASS** | whole pgrust process tree (`top-level crash supervisor + 1 server-generation child`) killed; active uncommitted session thread died with server; restart recovered committed rows 1-2 and excluded uncommitted row 3; crash-recovery log present |
| `page_corruption` | **PASS** | zeroed 64 bytes in heap block 1 (`base/5/16384`); restart ready but `SELECT` failed rc=1 (`ERROR: invalid page in block 1 of relation "base/5/16384"`); log reported `page verification failed, calculated checksum 6239 but expected 7309` |
| `wal_truncate` | **PASS** | checkpoint WAL segment `000000010000000000000001` truncated at offset 7956376 (checkpoint record at `0/1796790`); restart exited rc=1 as expected; log reported `PANIC: could not locate a valid checkpoint record at 0/1796790` |
| `wal_corruption` | **PASS** | corrupted 64 bytes at offset 7958432 of `000000010000000000000001`; log reported `incorrect resource manager data checksum in record at 0/1796E80`; server started with pre-checkpoint seed only (`count=1`, post-checkpoint transaction invisible) |
| `enospc` | **PASS** | real 64 MB tmpfs ENOSPC: fill hit ENOSPC at 26505216 bytes; large write tx failed rc=1; temp/sort failed rc=1; partial atomic tx rolled back; server stayed up; after freeing filler/restart recovered rows 1 and 3 only |

### W96 live-delta confirmation (no Rust panic/abort lines)

`wal_truncate` startup log on the current artifact (`wal_truncate/postgres.log`):

```text
LOG:  could not read from WAL segment 000000010000000000000001, LSN 0/1796000, offset 7954432: read 1944 of 8192
LOG:  invalid checkpoint record
PANIC:  could not locate a valid checkpoint record at 0/1796790
LOG:  startup process (PID 1002) was terminated by signal 6: Aborted
LOG:  terminating any other active server processes
LOG:  shutting down due to startup process failure
LOG:  database system is shut down
```

Recursive scan of ALL kept logs from the run
(`grep -RniE 'panicked at|Box<dyn Any>|panicked while processing panic|thread .* panicked'`)
found **no matches**. The old W28 `thread 'pg:...' panicked at ... Box<dyn Any>`
and double-panic abort diagnostics are gone; the PANIC path now ends in the
controlled startup-process `SIGABRT`/`signal 6` announcement and clean shutdown,
with exit status 1. `wal_truncate` was also re-run in an earlier full pass in
this worktree with the same outcome.

Harness note: the W96 live fix also exposed a stale wording in
`scripts/ops/fault_injection_drill.sh` that labeled any `startup process ...
terminated by signal 6` as "Rust panic". W101 updated only the `wal_truncate`
pgrust note logic to fail if `panicked at` / `Box<dyn Any>` /
`panicked while processing panic` appear and otherwise report the controlled
signal 6 abort (`bash -n` and `shellcheck` pass); no Rust source was changed.

### Optional privileged `eio` drill: harness/kernel blocker

A separate run of `--modes eio` against the same artifact **FAILED at the
harness restore/remount stage** (pgrust itself reported the expected EIO
PANIC):

```text
scripts/ops/fault_injection_drill.sh: [FAIL] eio (1s) - failed with exit status 1: failed to restore linear target/remount filesystem after EIO: err restore_linear failed: Command failed.
```

The pgrust side of that run was correct (`eio/postgres.log`):

```text
PANIC:  could not fdatasync file "000000010000000000000001": Input/output error
LOG:  client backend (PID 1043) was terminated by signal 6: Aborted
LOG:  terminating any other active server processes
LOG:  could not write to file "postmaster.pid": Read-only file system
LOG:  abnormal database system shutdown
```

No `panicked at` / `Box<dyn Any>` / double-panic lines appeared in the EIO log
either. The blocker is environmental/harness: after the injected dm-error EIO
aborts the ext4 journal, ext4 enters emergency read-only mode; the current
harness restore path runs `umount` + `dmsetup suspend/reload/resume` and fails
at the suspend/remount step (kept diagnostics showed `dmsetup suspend ...
failed: Read-only file system`, and on this Docker kernel `umount` of the
errored ext4 can leave the superblock pinned with `Open count 1` and
`/sys/fs/ext4/dm-N` present, so an `e2fsck`-based recovery cannot open the
device). A diagnostic alternative that skipped unmount/remount let dirty WAL
pages survive in page cache and made the failed row 2 visible after restart, so
it was rejected as invalid crash semantics. No experimental EIO harness change
was committed. Native PG18 EIO behavior was not rerun in W101.

### Artifacts (outside the repository)

```text
/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w101-current/
  bin/{postgres,initdb,psql,share}  + bin/SHA256SUMS
  logs/{build.log,apt.log,w96-fault-drill-main-final.txt,w96-eio-final.txt,...}
  evidence/w96-fault-pgrust-main.{md,json}, w96-eio-final.{md,json}
  fault-final-w96/fd.ntSUSw/          (kept per-mode logs)
  fault-eio-final/fd.fQZRjH/          (kept EIO run logs)
```

Remaining W96 gaps: `eio` restore/remount on this host kernel, native PG18 EIO
regression for any future harness fix, `fsync`/true power loss,
`checkpoint_interrupt` product hook (W129 later added the test-only hold hook
and experimental PASS), and release/x86_64 builds remain open.
(W114 below later adds an fsync syscall error-return lane whose live result is
explicit SKIP because the failed row replayed; true power loss remains open.)


## W114 follow-up (2026-12-23): live fsync/fdatasync syscall error-return injection

Status: **live Linux aarch64 execution on one experimental fast-profile pgrust
artifact** (`w109-current`, built from checkout `7b966c5883`), plus a native
PostgreSQL 18.7 reference rerun. This is a syscall **error-return** drill, not
a silent-loss, torn-write, or power-cut test; pgrust remains experimental, not
production evidence, and no Rust/product code was changed. The live injection
fired and was observed on both targets, but failed row 2 was replayed/visible
after restart, so `fsync` mode returns explicit **SKIP** (0 PASS, 0 FAIL,
1 SKIP; not a fake PASS) with the full evidence below.

### Artifact and environment

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-22T18:31:40Z–18:31:50Z (local 2026-12-23) |
| Worktree / branch | `/Users/nx3/ws_outrepo/pgrust-wt/w114-fsync-inject`, branch `swarm/w114-fsync-inject` (base `d1f635bc6a`) |
| pgrust artifact (read-only) | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w109-current/bin/` (built from `7b966c5883`, fast-profile) |
| Binary SHA-256 | `postgres 5cf8d182a00befe1704ffe7abda41149ece188e28d50953873f2b104ad365370`, `initdb 3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`, `psql 24fb963ceb13d43aa4ea80cbcef4afb7f383531b71e1487d5f8a19a95f5dc876` |
| Native reference | `postgres:18` (`sha256:5bf055c7...`), PostgreSQL 18.7-1.pgdg13+5 |
| Containers | Docker 29.8.2, Linux `7.2.12-orbstack-00394-gbecdd6130068` aarch64; native needed in-container `apt-get install gcc libc6-dev` (network bridge); pgrust used `rust:1.96-bookworm` existing gcc with `--network none` |
| Harness files | `scripts/ops/fault_injection_drill.sh` (`mode_fsync` + optional server preload env), `scripts/ops/fsync_fault_shim.c`, `scripts/ops/test_fsync_fault_shim.sh` |

### Mechanism and assertions

`fsync_fault_shim.c` is an LD_PRELOAD interposer for `fsync`/`fdatasync`. The
drill starts the server with the shim and an absent one-shot trigger file;
seeds `public.fsync_t` row 1 and `CHECKPOINT`s; then creates the trigger and
runs `BEGIN; INSERT row 2; COMMIT;`. The shim checks `/proc/self/fd/<fd>`,
matches paths containing `pg_wal/`, atomically consumes the trigger with
`unlink(2)`, logs `injected fdatasync EIO ... pid/tid/path`, and returns `-1`
with `errno=EIO` without invoking the real sync. All subsequent syncs
(recovery/restart) pass through. The mode asserts: injection log fired; no
`COMMIT` success line; client rc nonzero with PANIC/sync error; server log has
`PANIC:` + `could not fdatasync|fsync` + crash-recovery evidence; server
crash-restarts (or exits nonzero and is manually restarted); committed row 1
survives; post-recovery row 3 + `CHECKPOINT` commits and final rows are exact.
PASS requires failed row 2 to be absent; observed row-2 replay returns explicit
SKIP (not PASS) with this evidence. Unsupported environments (non-Linux, no
`/proc/self/fd`, no C compiler, static server) are also explicit SKIP, never
PASS.

### Exact live commands

```bash
# native PG18.7 reference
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

# experimental pgrust (w109-current artifact)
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

### Results

| Target | Mode | Result | Live evidence |
|---|---|---|---|
| Native PG18.7 | `fsync` | **SKIP** (2 s, rc=0; injection executed, not counted PASS) | `injected fdatasync EIO fd=10 path=/work/fd.VtRb6r/fsync/data/pg_wal/000000010000000000000001 pid=576 tid=576`; COMMIT rc=2 `PANIC: could not fdatasync file "000000010000000000000001": Input/output error`; backend signal 6, `all server processes terminated; reinitializing`, crash recovery `redo starts at 0/17A9E80`, ready; rows 1,2,3 (row 2 replayed/visible, post-recovery row 3 committed+checkpointed); failed-row-not-committed invariant not met. |
| pgrust `7b966c5883` fast-profile | `fsync` | **SKIP** (2 s, rc=0; injection executed, not counted PASS) | `injected fdatasync EIO fd=87 path=/work/fd.0f5ucL/fsync/data/pg_wal/000000010000000000000001 pid=89 tid=147`; COMMIT rc=2 same `PANIC: could not fdatasync ... Input/output error`; backend signal 6, `all server processes terminated; reinitializing`, crash recovery `redo starts at 0/17961C8`, ready; rows 1,2,3 (row 2 replayed/visible); recursive scan found no `panicked at`/`Box<dyn Any>`/double-panic lines. |
| Unprivileged `postgres:18 --user postgres --network none` | `fsync` | **SKIP** (0 s, rc=0) | Explicit SKIP: no C compiler available to build LD_PRELOAD shim; not counted as PASS. |

pgrust log excerpt (`pgrust-keep/fd.0f5ucL/fsync/postgres.log`):

```text
PANIC:  could not fdatasync file "000000010000000000000001": Input/output error
LOG:  client backend (PID 1043) was terminated by signal 6: Aborted
LOG:  all server processes terminated; reinitializing
LOG:  database system was interrupted; last known up at 2026-12-22 18:31:41 UTC
LOG:  database system was not properly shut down; automatic recovery in progress
LOG:  redo starts at 0/17961C8
LOG:  redo done at 0/179DA10 ...
LOG:  database system is ready to accept connections
```

Caveat: as in native PG18, the failed COMMIT's WAL record was already written
before the failed `fdatasync`, so recovery replayed row 2 (visible after
restart). Because that violates the required failed-transaction-not-committed
invariant, both live modes returned explicit SKIP, not PASS; the client still
failed with rc=2/PANIC (no silent success). This is not a model of lost
unsynced pages, torn writes, or a power cut. W102 strict readiness writes and
other pgrust code paths were not changed or separately exercised by this mode.

Evidence outside repo:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w114-fsync/` (`logs/`,
`evidence/native-fsync.{md,json}`, `evidence/pgrust-fsync.{md,json}`,
`evidence/skip-fsync.{md,json}`, `native-keep/fd.VtRb6r/fsync/`,
`pgrust-keep/fd.0f5ucL/fsync/`, `logs/artifact-sha256.txt`). Full harness
details and commands are in `docs/production/fault-injection-lab.md` §4.1.

## W129 follow-up (2026-12-23): pgrust `checkpoint_interrupt` via test-only hold hook (experimental PASS)

Status: **live Linux aarch64 experimental PASS** on a fresh fast-profile
artifact built from the W129 branch working tree, plus offline unit/script
validation. This closes the W28/W44/W96/W109/W114 "pgrust `checkpoint_interrupt`
SKIP" gap for the pending-checkpoint freeze mode, without weakening production
behavior. It remains experimental evidence on one arm64 fast-profile build and
is **not production evidence**; native PG18 remains the verified reference.

### Product hook (test-only, default off)

`crates/backend/postmaster/checkpointer/src/lib.rs` adds a narrow hook gated by
`PGRUST_TEST_CHECKPOINT_HOLD=<existing-directory>` in the server environment at
startup (plus optional `PGRUST_TEST_CHECKPOINT_HOLD_TIMEOUT_MS`, default
60000 ms, clamped to 1..=600000). At the safe point just before a normal
checkpoint starts (outside all locks/critical sections, before request flags
are consumed and before `ckpt_started`/`ckpt_done` change), the checkpointer
writes `<dir>/checkpointer.held` (pid/seq/flags) atomically and polls for
`<dir>/checkpointer.release`. Creating the release file consumes it and the
held marker, then the normal checkpoint proceeds; timeout or a shutdown
request ends the wait and cleans up; restartpoints/recovery are never held.
Marker I/O failure disables the hook fail-open (LOG only) rather than affecting
checkpoint correctness. With the env var unset (production default) the hook
is one `OnceLock` check and does nothing; no `Cargo.lock` or dependency change
was needed.

`mode_checkpoint_interrupt_pgrust` in `scripts/ops/fault_injection_drill.sh`
starts the server with the hold env, verifies the baseline `CHECKPOINT` parks
at marker seq=1 and is released/cleaned, inserts committed rows 2-500 and opens
the uncommitted row 9999 session, issues pending `CHECKPOINT`, verifies the
marker advances to seq=2 while the client stays blocked and
`checkpoint starting/complete` counts do not change, SIGKILLs the process tree
while the marker is held, restarts without the env, and asserts crash recovery
plus exactly 500 committed rows and zero uncommitted (`9999` absent). If the
binary lacks the `PGRUST_TEST_CHECKPOINT_HOLD` string, the mode returns an
explicit SKIP (never a fake PASS).

### Artifact, build, and environment

| Item | Value |
|---|---|
| Date (UTC) | 2026-12-22T20:01Z (local 2026-12-23) |
| Worktree / branch | `/Users/nx3/ws_outrepo/pgrust-wt/w129-checkpoint-interrupt`, `swarm/w129-checkpoint-interrupt` (base `e1139df7bc` + W129 changes) |
| Build container | `rust:1.96-bookworm` (`rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`), Linux aarch64, `rustc`/`cargo 1.96.0` |
| Build command | `cargo build --locked --offline --profile fast-profile -p main_main -p initdb -p psql -j 12` (84 s, `BUILD_RC=0`; host `~/.cargo` copied to external writable `/out/cargo-home`, never mounted writable) |
| Artifact (external) | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w129-ckpt/bin/` (`postgres`, `initdb`, `psql`, `share/`, `SHA256SUMS`) |
| Binary SHA-256 | `postgres 6aa1a6337d514cf18b2c75fe33b85aa02deef82ee66e9713b986bba46b47f17f`, `initdb 3466cc16ca00930acc2ceeb735a82e379f1f61ff1c0490405ccb58cabbdf18e6`, `psql 6f227769604a157a556ad1a96635f1ff5d9214c077d3a57abd42d8c552848f6a` |
| pgrust identity | `pgrust 0.4-beta (PostgreSQL 18.6 compatible)` on aarch64 Linux, fast-profile, default features, no test modules |
| Live container | `rust:1.96-bookworm --rm --init --network none`, unprivileged uid matching host, read-only repo/artifact mounts; disposable `/tmp`, `/work`, `/out` |

### Live commands and results

```bash
# pgrust checkpoint_interrupt (hold hook path)
docker run --rm --init --network none \
  --tmpfs /tmp:rw,exec,nosuid,nodev,size=512m \
  -v /Users/nx3/ws_outrepo/pgrust-wt/w129-checkpoint-interrupt:/repo:ro \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w129-ckpt/bin:/pgrust-bin:ro \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w129-ckpt/work-ckpt:/work:rw \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w129-ckpt/evidence:/out:rw \
  -w /repo rust:1.96-bookworm bash -c '
    groupadd -g 20 nx3 2>/dev/null || true
    id nx3 >/dev/null 2>&1 || useradd -u 501 -g 20 -M -d /tmp -s /bin/bash nx3
    exec runuser -u nx3 -- env HOME=/tmp USER=nx3 \
      bash scripts/ops/fault_injection_drill.sh \
        --target-flavor pgrust --experimental-pgrust --pg-bin /pgrust-bin \
        --modes checkpoint_interrupt --work-dir /work --port-base 56000 \
        --timeout 60 --keep \
        --report /out/pgrust-checkpoint-interrupt.md \
        --json-report /out/pgrust-checkpoint-interrupt.json
  '
```

Result: **exit 0**, overall **PASS** (1 PASS, 0 FAIL, 0 SKIP), 2 s.

```text
[PASS] checkpoint_interrupt (2s) - pgrust checkpointer thread parked at
PGRUST_TEST_CHECKPOINT_HOLD marker (baseline: pid=1000 seq=1 flags=0; pending:
pid=1000 seq=2 flags=0); pending CHECKPOINT queued uncompleted (starts=1,
completes=1); crashed postmaster + 1 children; restart recovered 500 committed
rows, 0 uncommitted (row 9999 absent)
```

Held marker at crash time (`checkpoint_interrupt/checkpoint-hold/checkpointer.held`):

```text
pid=1000
seq=2
flags=0
```

Restart log evidence (`checkpoint_interrupt/postgres.log`): baseline
`checkpoint complete` at 20:01:30.562, no checkpoint start/complete between
pending `CHECKPOINT` and crash, then crash recovery:

```text
LOG:  database system was interrupted; last known up at 2026-12-22 20:01:30 UTC
LOG:  database system was not properly shut down; automatic recovery in progress
LOG:  redo starts at 0/1796BF8
LOG:  invalid record length at 0/17BD7B8: expected at least 24, got 0
LOG:  redo done at 0/17BD790 system usage: CPU: user: 0.00 s, system: 0.00 s, elapsed: 0.00 s
LOG:  database system is ready to accept connections
```

The pending `CHECKPOINT` and uncommitted session logs both show `server closed
the connection unexpectedly` (killed while pending/active); the post-restart
query verified `count(*)=500`, row `9999` count `0`, min `1`, max `500`.

### Regression, skip, and offline validation

- Fresh pgrust artifact `--modes kill9,page_corruption,wal_truncate,wal_corruption,checkpoint_interrupt`:
  exit 0, **5 PASS, 0 FAIL, 0 SKIP** in ~8 s; `kill9` (whole tree), page
  corruption, WAL truncate/corruption behavior unchanged from W101/W109.
- Old `w109-current` artifact (`7b966c5883`, no hook string):
  `checkpoint_interrupt` explicit **SKIP** (exit 0, not counted PASS):
  `pgrust binary /old-bin/postgres does not contain the PGRUST_TEST_CHECKPOINT_HOLD checkpointer test hook (older artifact); rebuild pgrust and rerun; not counted as PASS`.
- Native PG18.7 reference `postgres:18 --user postgres --network none --modes checkpoint_interrupt`:
  **PASS** (2 s): checkpointer pid SIGSTOPped, `CHECKPOINT` queued uncompleted
  (starts=1, completes=1), postmaster + 10 children incl. stopped checkpointer
  killed, restart recovered 500 committed rows and 0 uncommitted (`9999`
  absent).
- `cargo test -p checkpointer --locked --offline --lib`: **19 passed** (7 new
  hook tests: default-off parse/no-op, timeout bounds + u64 overflow fallback,
  release handshake + marker cleanup + seq advance, seq counter overflow wrap,
  bounded timeout cleanup, shutdown abort cleanup, marker-write fail-open
  disable).
- `cargo clippy -p checkpointer --all-targets --locked --offline --no-deps -- -D warnings`: OK.
- `bash -n`, `shellcheck scripts/ops/fault_injection_drill.sh` (0.12.0): OK.
- `python3 scripts/ci/security_ratchet.py --check`: OK (no new
  unwrap/expect/panic/unsafe; baseline unchanged).
- Evidence outside repo:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w129-ckpt/` (`bin/`, `logs/`,
  `evidence/`, kept run directory under `work-ckpt/`).

Remaining caveats: this mode freezes a pending checkpoint before any write or
progress begins, not mid-checkpoint buffer/fsync writes; the hook is test-only
and explicitly enabled, on one arm64 fast-profile build; release/x86_64 builds
and production-power-loss/torn-write labs remain open.

## W192 follow-up (2026-12-24): userspace-NBD volatile-cache power-cut PASS (modelled cache, real block faults)

New `scripts/ops/powerloss_nbd_drill.sh` +
`scripts/ops/nbd_powerloss_server.py` + offline
`scripts/ops/test_powerloss_nbd_drill.sh` (14 bash cases + 21 in-process
NBD Store checks, wired into `verify-all.sh --lane script-dry-runs`).
Full probe table, true-vs-modelled boundary, and negatives:
`docs/production/fault-injection-lab.md` §9. Live on the W168 arm64
release artifact (`f1f6ea6c2e`) in privileged OrbStack containers
(`/dev/kvm` absent, qemu absent on host, dm targets
striped/linear/error only — no dm-flakey; `/dev/nbd0..3` +
`/dev/ublk-control` present): three single-scenario runs **PASS** —
drop (524288 B unflushed dropped), tear (366592 B pending, 3072 B torn),
acked-commits-reorder (**214 acknowledged commits survived**, 532480 B
reordered); committed rows survived, uncommitted 9001 absent, WALGEN ==
CURRENT, retry publish worked, offline `pg_checksums --check --wal-dir`
0 bad (after recorded removal of the all-zero future WAL segment 2,
same sha256 `080acf35...` each run — `pg_checksums` segment-size
discovery rejects zero files; proper fix tracked as gap), `e2fsck -fn`
clean. Kernel negative: a crashed ext4-mounted NBD device's pid never
clears on this 7.2.12-orbstack kernel (reattach fake-handshakes with
0 IO), hence `--only` fresh-container scenarios; multi-scenario runs
fail honestly there. Experimental modelled-cache evidence only
(`true_power_loss=false`, `production_supported=false`); evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w192-powerloss/`.

## W199 follow-up (2026-12-28): NBD power-cut rerun with W194-fixed pg_checksums (zero-WAL workaround removed)

Rebuilt current-main `pg_checksums` Linux arm64 in the existing
`w168-arm64-builder:rust1.96` image (SHA-256
`bd1ca3fdc7ef3d7e3641203c51e33f6612810eb95ef2d630b36c2cdcdba6a5b2`) and
reran `scripts/ops/powerloss_nbd_drill.sh` on the W168 arm64 artifact
(tarball SHA-256 `97b6218d...825ae`) in the disposable `w199-nbd-lab:local`
image (privileged OrbStack container, `/dev/nbd0`). The drill now leaves
`pg_wal` untouched and requires the fixed `pg_checksums` to skip/count
trailing all-zero WAL segments directly (`Columnar WAL zero segments
skipped: N` + diagnostic); the W192 delete-the-zero-segment workaround is
gone (`os.remove` no longer in the drill; offline test asserts its absence),
and a read-only corrupt-WAL copy negative control must fail closed. Offline
`test_powerloss_nbd_drill.sh`: **18 PASS / 0 FAIL** (14 bash cases incl.
stale-stub refusal and fixed-binary requirement + 21 in-process NBD Store
checks; shellcheck/bash -n/py_compile clean).

Live per-scenario results (fresh container, `--only`; all PASS):
- `powercut-drop-uncommitted`: pending/dropped **524288 B** (flush 1495);
  committed survive, uncommitted 9001 absent; zero segment 2 retained
  (`080acf35...`), `Columnar WAL zero segments skipped: 1`, corrupt-WAL
  copy rejected `invalid WAL page magic 0xD1AA`; e2fsck -fn clean.
- `powercut-torn-reorder-uncommitted`: pending **2086912 B**, **3072 B**
  torn from the last 4 KiB page, 2083840 B persisted reversed; same
  outcomes, zero skipped=1, negative rc=1.
- `powercut-acked-commits-reorder`: **141 acknowledged commits survived**
  (sum 10011) across 532480 B reversed pending writes; uncommitted 9001
  and baseline rows preserved, zero skipped=1, negative rc=1.
- All: WALGEN == CURRENT, retry publish OK, offline `pg_checksums
  --check --wal-dir` rc=0 with 0 bad checksums/columnar/WAL generations.
- Honest boundaries unchanged: `true_power_loss=false`,
  `production_supported=false`, userspace-NBD modelled volatile cache,
  OrbStack kernel leaves crashed NBD pid stuck (`--only` fresh containers);
  VM-reset/dm-flakey/x86_64 still open. Evidence:
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w199-nbd-fixed/`.
