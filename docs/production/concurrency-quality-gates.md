# Concurrency quality gates (loom / shuttle / Miri / sanitizers)

Status: W69 Phase 3 wiring, W71 finding fixes, W72 wiring update, W73
`shuttle_r1` fix/promotion, W79 loom static-cone unblock / lane promotion,
W83 pagepool TSan wrapper / lane restoration, W84 pagepool TSan finding
fixes / target promotion, and W89 pagepool small-tier TLS exit fix
(2026-12-22).
Local evidence was collected on this checkout with:

- host: macOS arm64, Rust 1.96.0 (pinned) for loom/shuttle, and a temporary
  `RUSTUP_HOME` containing `nightly-2026-12-21` (rustc 1.103.0-nightly
  `47a8f579a`, 2026-12-20) with `miri` + `rust-src` for Miri;
- Linux container: Docker `rust:1.96-bookworm` (Linux arm64 on this host;
  `rust-toolchain.toml` auto-installs pinned 1.96.0 inside the container) for
  ASan/TSan probes.

W69/W71/W72 changed no Rust source, `Cargo.toml`, `Cargo.lock`, or expected
test output; W73 changed only the pagepool `return_warm` non-Linux fallback
(and promoted `shuttle_r1` into the shuttle gate; see the W73 section below).
W79 converted remaining static `pgsync` sync state in the `memledger`/`pgstat`
cone to the sanctioned `process_global!` shim, added `pgsync` papering for
loom's missing atomic/poison APIs, fixed the pgrc_write loom test harness
stack/atomic issues, and promoted five previously blocked loom targets into
the gate (see the W79 section below; `Cargo.lock` unchanged). W83 restored
`scripts/pagepool-tsan.sh`, added the `pagepool-tsan` lane, and gated two
mimalloc benchmark test modules under `cfg(pagepool_tsan)` (test-only Rust
changes; no production Rust source, `Cargo.toml`, or `Cargo.lock` changed;
see the W83 section below). W84 fixed the two W83 TSan findings in
`crates/_support/pagepool/src/os.rs` and `central.rs` and promoted
`pagepool_suite_a` and `global_alloc` into the default `pagepool-tsan` set
(34 default targets / 109 TSan test executions; no `Cargo.toml` or
`Cargo.lock` change; see the W84 section below).
The hosted workflow `.github/workflows/quality-gates.yml` was green in the
W69 hosted run `51038179057` with the original lanes; hosted Ubuntu x86_64
run `51079563893` then failed the `pagepool-tsan` lib `--features global`
test on the small-tier pthread-key/TLS ordering bug fixed by W89 below (see
W89). The W72-extended Miri/ASan lanes, W73 six-model shuttle lane, W79
104-test loom lane, and the post-W89 34-target `pagepool-tsan` lane still
need a hosted re-dispatch; hosted x86_64 timings, runner limits, and image
pulls for the extended lanes remain unvalidated until then.

- Entry point: `scripts/ci/concurrency-quality-gates.sh` (`--help`, `--list`,
  `--lanes <csv>`, `--lane <name>`, `--dry-run`, `--offline`, `--self-test`);
  also exposed locally as `scripts/ci/verify-all.sh --lane concurrency-models`
  (loom + shuttle only; not added to `nightly.yml` or its mirror list).
- Pagepool TSan wrapper: `scripts/pagepool-tsan.sh` (`--docker`, `--offline`,
  `--jobs`, `--timeout`, `--filter`, `--include-known-findings` compatibility
  no-op, `--dry-run`, `--list-targets`, `--help`); invoked by the
  `pagepool-tsan` lane as `scripts/pagepool-tsan.sh --docker`.
- Hosted workflow: `.github/workflows/quality-gates.yml` (weekly Monday 05:23
  UTC + `workflow_dispatch`, Ubuntu 24.04, pinned 1.96.0 and pinned
  `nightly-2026-12-21` for Miri, Docker for sanitizers).
- Validation performed locally: `/bin/bash -n` (stock macOS bash 3.2.57),
  `shellcheck` 0.12.0, `scripts/ci/verify-all.sh --lane script-lint`,
  `scripts/ci/verify-all.sh --lane doc-paths`, and actual lane executions
  below; W83 also ran `bash -n`/`shellcheck` on `scripts/pagepool-tsan.sh`,
  `cargo fmt --check -p pagepool`, `cargo xtask check test-registry`,
  `actionlint .github/workflows/quality-gates.yml`, and the pagepool TSan
  lane below.

## Gate lanes and local results

All commands below are what `scripts/ci/concurrency-quality-gates.sh` runs.
`--offline` was passed to host cargo lanes locally (populated cargo cache);
the hosted workflow omits it so cargo can fetch crates normally. Sanitizer
containers fetch `rust-src` and `-Zbuild-std` crates inside the disposable
container over network; no host `~/.cargo` is mounted or modified.

### `loom` gate — 104 passed, 0 failed (W79: was 41)

```sh
RUSTFLAGS="--cfg loom" cargo test -p waiter --test loom --release --locked --offline
RUSTFLAGS="--cfg loom" cargo test -p waiter --test loom_litmus --release --locked --offline
RUSTFLAGS="--cfg loom" cargo test -p fdnb --test loom --release --locked --offline
RUSTFLAGS="--cfg loom" cargo test -p pgrc_marks --test loom --release --locked --offline
RUSTFLAGS="--cfg loom" cargo test -p pagepool --features global \
  --test loom_central --test loom_abandoned --test loom_small \
  --release --locked --offline -- --skip three_threads_pop_and_push_back
RUSTFLAGS="--cfg loom" cargo test -p latch --test loom --release --locked --offline
RUSTFLAGS="--cfg loom" cargo test -p pg_barrier --test loom --release --locked --offline
RUSTFLAGS="--cfg loom" cargo test -p pgrc_read --test loom --release --locked --offline
RUSTFLAGS="--cfg loom" cargo test -p runtime --test loom --release --locked --offline -- \
  --skip dag_abort_live_siblings_completes_once --skip dag_fanout_publish_exactly_once \
  --skip finalization_protocol --skip ledger_starved_leave_wake_gate_no_lost_wakeup \
  --skip mailbox_bounded_pipeline_delivers_and_closes --skip mailbox_mpmc_close_wakes_every_receiver \
  --skip mailbox_try_send_feeder_never_loses_a_chunk --skip standing_predrive_death_reap_unparks_leader \
  --skip stream_source_handshake --skip stride_two_active_rgs_exactly_once
RUSTFLAGS="--cfg loom" cargo test -p pgrc_write --test loom --release --locked --offline
```

| Target | Result | Test time | Notes |
|---|---|---|---|
| `waiter --test loom` | **25 passed, 0 failed** | 0.33 s | park/unpark, handle reuse/stale, poison, latch Dekker mirror, pg_sema, flushpipe, ticket, uring wait |
| `waiter --test loom_litmus` | **1 passed, 0 failed** | 0.00 s | documents loom 0.7 SC store-buffer allowance |
| `fdnb --test loom` | **2 passed, 0 failed** | 0.50 s | duplex capped flush / readiness wake |
| `pgrc_marks --test loom` | **7 passed, 0 failed** | 0.46 s | single owner, writer vs refresh, stale handle, overflow, seeded missing mark |
| `pagepool --features global` fast loom subset | **6 passed, 0 failed** | 8.33 s total | `loom_abandoned` 2 (0.02 s), `loom_central` 2 (8.27 s; slow test skipped), `loom_small` 2 (0.04 s) |
| `latch --test loom` (W79) | **6 passed, 0 failed** | 41.51 s | direct set-before-wait, set-vs-wait, reset-rewait, two-setters + dialect guards |
| `pg_barrier --test loom` (W79) | **3 passed, 0 failed** | 0.00 s | static party single election, detach release, arrive-and-detach |
| `pgrc_read --test loom` (W79) | **5 passed, 0 failed** | 0.13 s | write-once fault, racing opens, janitor pin, lazy dict region, cached-image pin |
| `runtime --test loom` fast subset (W79) | **43 passed, 0 failed** | 15.64 s | `--skip` 10 slow models (see below) |
| `pgrc_write --test loom` (W79) | **6 passed, 0 failed** | 2.40 s | coordinator mutex/cut/error/backpressure models + seeded lost-wake calibration |

Combined `scripts/ci/concurrency-quality-gates.sh --lane loom --offline` run
on macOS arm64 with W79 changes: **104 passed, 0 failed**, exit 0, **151.38 s
wall** (2:31; includes a rebuild of the touched cone in this run; test-time
sum ~69 s dominated by `latch` 41.51 s + `runtime` 15.64 s + `pagepool`
8.33 s + `pgrc_write` 2.40 s). W69's 41-test combined
`--lanes loom,shuttle,miri --offline` run was 30 s after compilation; the
hosted workflow has not yet been dispatched with the W79-expanded loom lane.

Excluded/slow loom targets (not in the gate; no compile blockers remain for
these crates):

| Target | Observed status under `RUSTFLAGS="--cfg loom"` |
|---|---|
| `runtime` 8 models: `dag_abort_live_siblings_completes_once`, `dag_fanout_publish_exactly_once`, `finalization_protocol`, `ledger_starved_leave_wake_gate_no_lost_wakeup`, `mailbox_bounded_pipeline_delivers_and_closes`, `mailbox_mpmc_close_wakes_every_receiver`, `mailbox_try_send_feeder_never_loses_a_chunk`, `standing_predrive_death_reap_unparks_leader` | **Still running after 180 s** in the full-suite probe (CPU-bound, not deadlocked; killed at 180 s). Excluded by `--skip`; 43 other runtime models pass in 15.64 s. |
| `runtime` 2 models: `stream_source_handshake`, `stride_two_active_rgs_exactly_once` | **Each >60 s** (the 45-test probe including both took 151.36 s vs 16.43 s for the 43-test subset). Excluded by `--skip` for gate runtime budget. |
| `pagepool --test loom_central three_threads_pop_and_push_back` | **Too slow**: still running after 60 s, killed after 30 min. Excluded; the filter `--skip three_threads_pop_and_push_back` keeps the two fast central tests. |
| `pagepool --test loom_runs` (`cross_class_takes_and_frees`) | **Too slow**: still running after 120 s, killed. Excluded from gate. |

Previously blocked loom targets now fixed (W79; details in the W79 section):
`latch`, `pg_barrier`, `pgrc_read`, `runtime`, and `pgrc_write` all compile
and their fast models pass. The W79 fixes are `pgsync::process_global!` for
static `pgsync::Mutex`/atomic state in `memledger`, `mempolicy`, `pgstat`,
`fd`, `types_rel`, `adt_datetime`, `miscinit`, `guc`, `bufmgr`,
`pgrc_codec`, `pgrc_spool`, `pgrc_am`, `pgrc_write`, and `pgrc_wal`;
`pgsync::AtomicTryUpdate` (std `try_update` vs loom `fetch_update`) and
`pgsync::clear_poison` (no-op under loom) papering; and a `--cfg loom`
release-family carve-out in `regexp_alt/build.rs` for test-only Spencer-only
loom model builds when libre2 is absent (productions release builds still
panic without RE2).

### `shuttle` gate — 6 passed, 0 failed (W73 adds `shuttle_r1`)

```sh
RUSTFLAGS="--cfg shuttle" cargo test -p pagepool \
  --test shuttle_claim --test shuttle_dead --test shuttle_retag \
  --test shuttle_shed --test shuttle_shelf --test shuttle_r1 \
  --release --locked --offline
```

| Target | Result | Test time | Notes |
|---|---|---|---|
| `shuttle_claim` | **1 passed** | 0.02 s | default `SHUTTLE_ITERS=2000` |
| `shuttle_dead` | **1 passed** | 1.88 s | check_random + check_pct |
| `shuttle_retag` | **1 passed** | 5.77 s | check_random + check_pct |
| `shuttle_shed` | **1 passed** | 2.37 s | check_pct |
| `shuttle_shelf` | **1 passed** | 1.74 s | check_random + check_pct |
| `shuttle_r1` | **1 passed** | 0.76 s | W73 fix; default `SHUTTLE_ITERS=2000` (was deterministic failure) |

Combined W73 shuttle lane run (cold compile 3.95 s, then 13.1 s of test
targets) took **18.17 s** wall, exit 0; the earlier warm-compile five-model
run took 13 s. W73 also added `shuttle_r1` to `lane_shuttle` and kept
`--lane shuttle-r1` as a focused single-model lane (now passing).

**Resolved finding: `shuttle_r1`** (previously deterministic failure on
macOS; not in the W69/W72 gate, expected non-zero via `--lane shuttle-r1`):

```sh
RUSTFLAGS="--cfg shuttle" cargo test -p pagepool --test shuttle_r1 --release --locked --offline
```

Before W73 this failed with **exit 101** in 0.00 s at default iterations with
pinned Rust 1.96.0 on this host:

```text
test r1_ask_races_the_purgers_pass ... FAILED
thread 'r1_ask_races_the_purgers_pass' panicked at crates/_support/pagepool/tests/shuttle_r1.rs:55:9:
R1's ask was served by a plain purge, not return_warm_now
```

W73 root cause/decision: `pagepool::return_warm()`'s non-Linux no-pool-thread
fallback called the uncounted plain `purge_now(can, None)` and cleared
`LANDING` without the R1 step/call accounting, contradicting the documented
R1 contract (`r1_counts` counts every `return_warm_now`, "the purger's and
the ladder thread's own", in R1 order). The fallback now calls counted,
R1-ordered `return_warm_now(can)`, keeping the same inline-release,
`LANDING` clear/CAS and return-value behavior on macOS/others while fixing
the counter drift. Under `cfg(shuttle)`, the non-Linux inline fallback is
gated off (`cfg!(all(not(target_os = "linux"), not(shuttle)))`) because the
model supplies the purger thread on every host; that preserves the deferred
LANDING/`serve_ask` race on macOS exactly as on Linux instead of weakening
the model. Linux behavior is unchanged. See the W73 section below.

### `miri` gate — 27 passed, 0 failed (W72: adds `pg_qsort` + `secure_zero`)

Toolchain: `nightly-2026-12-21` with `miri` + `rust-src` (installed locally
only into a temporary `RUSTUP_HOME`; no host package installs).

```sh
cargo +nightly-2026-12-21 miri test -p types_error -p pg_errno \
  -p pg_qsort -p secure_zero --lib --locked --offline
```

| Package | Result | Test time |
|---|---|---|
| `types_error --lib` | **15 passed, 0 failed** | 5.30 s |
| `pg_errno --lib` | **1 passed, 0 failed** | 0.15 s |
| `pg_qsort --lib` | **6 passed, 0 failed** | 401.70 s (W71; dominates runtime) |
| `secure_zero --lib` | **5 passed, 0 failed** | 0.81 s (W71) |

The original 16-test subset elapsed **14 s** with warm Miri cache (including
compile); the full 27-test command adds ~402 s dominated by `pg_qsort`'s
large duplicate/sorted cases (~416 s warm, plus cold compile). The W72
workflow sets a **60-minute** Miri job timeout for hosted runners. W71
validated the two new packages directly with the same temporary-`RUSTUP_HOME`
recipe; W72 wired them into the lane and validated the script with dry-run/
self-test/syntax/lint only.

Miri findings/blockers outside the passing set:

- **Resolved and wired (W71 fix + W72 lane):** `pg_qsort` empty-slice pointer
  arithmetic UB (`crates/_support/pg_qsort/src/lib.rs:155`) and `secure_zero`
  test Stacked Borrows UB (`crates/_support/secure_zero/src/lib.rs:98`) are
  fixed and pass under Miri in the lane above.
- `mempolicy --lib` (186 unit tests) did not complete within a 120 s local
  probe cap; not wired in this pass.
- `stack_depth_core`'s tests are gated `not(miri)` in source
  (`crates/backend/utils/misc/stack_depth_core/src/lib.rs`), so it provides
  no Miri coverage.
- Larger FFI/allocator/mmap crates (`latch`, `mcx`, `pagepool`, backend
  static-heavy crates) were not added; direct loom probes already show the
  `memledger` static cone is incompatible with `--cfg loom`, and full
  workspace Miri remains a tracked gap.

### `asan` gate — `pg_qsort` 6 + `waiter` 26 passed, 1 ignored (W72; Docker Linux arm64)

```sh
# via scripts/ci/concurrency-quality-gates.sh --lanes asan
# (run twice: CRATE=pg_qsort and CRATE=waiter, each in a fresh container)
docker run --rm --volume "$PWD:/repo:ro" --workdir /repo \
  -e CARGO_HOME=/tmp/cargo -e CARGO_TARGET_DIR=/tmp/target \
  -e SANITIZER=address -e CRATE=pg_qsort rust:1.96-bookworm bash -c '
set -euo pipefail
export PATH=/usr/local/cargo/bin:$PATH
rustc --version >/dev/null
rustup component add rust-src >/dev/null
target="$(rustc -vV | sed -n "s/^host: //p")"
RUSTC_BOOTSTRAP=1 RUSTFLAGS="-Zsanitizer=${SANITIZER}" \
  cargo test -p "${CRATE}" --lib --locked -Zbuild-std --target "$target"
'
```

Inside the container the toolchain is pinned 1.96.0 (from
`rust-toolchain.toml`, installed by rustup over the image's cached toolchain;
network required). `RUSTC_BOOTSTRAP=1` enables unstable `-Zsanitizer` and
`-Zbuild-std` on the pinned stable toolchain; std is rebuilt with the
sanitizer runtime.

| Probe | Result | Test time | Container wall time |
|---|---|---|---|
| `pg_qsort --lib` under ASan | **6 passed, 0 failed** (W71 added empty/singleton test; W69 baseline 5) | 0.04 s | ~23 s (fresh container, includes rust-src/crate downloads + build-std) |
| `waiter --lib` under ASan | **26 passed, 0 failed, 1 ignored**, exit 0, no LeakSanitizer report (W71 leak fix; W69 probe previously failed with a 40-byte leak) | 0.04 s | ~25 s (fresh container) |

W72 wires both crates into the `asan` lane as two sequential fresh-container
runs (leak detection left enabled). The stale W69 `waiter` 40-byte
LeakSanitizer note no longer applies: W71 fixed the test-only `Box::leak`
slots in `waiter::tests`. Combined local W72 `--lanes asan` run (two fresh
containers, Linux arm64 Docker): **42.7 s total**, exit 0, no ASan/LSan
reports.

### `tsan` gate — 26 passed, 0 failed, 1 ignored (Docker Linux arm64)

Same container mechanism as `asan` with `SANITIZER=thread` and
`CRATE=waiter`:

```sh
RUSTC_BOOTSTRAP=1 RUSTFLAGS="-Zsanitizer=thread" \
  cargo test -p waiter --lib --locked -Zbuild-std --target "$target"
```

Result: **26 passed, 0 failed, 1 ignored** (`tests::virtual_time_drives_timeouts`
is intentionally ignored), test time 0.04 s, fresh container wall time
~25 s. Combined `--lanes asan,tsan` script run: **56 s**, exit 0.

### `pagepool-tsan` gate — 34 default targets passed, 0 failed (W84; Docker Linux arm64)

`scripts/pagepool-tsan.sh --docker` (also the `pagepool-tsan` lane) runs
pagepool under the crate's `cfg(pagepool_tsan)` hooks with
`RUSTC_BOOTSTRAP=1`, `RUSTFLAGS="--cfg pagepool_tsan -Zsanitizer=thread"`,
and `-Zbuild-std`, in one fresh disposable `rust:1.96-bookworm` container
(shared `/tmp/target` across targets, repo mounted read-only, no host cargo
state, container removed on exit). Per-target cargo command:

```sh
RUSTC_BOOTSTRAP=1 RUSTFLAGS="--cfg pagepool_tsan -Zsanitizer=thread" \
  cargo test -p pagepool --features global --lib|--test <target> \
  --locked -Zbuild-std --target "$target" -- --test-threads=1
```

Default selection is 34 targets: `--lib`, `pagepool_suite_a..e`, and 28
standalone `[[test]]` targets (`age_claimer`, `base_pages`, `by_arch_order`,
`dead_runs_sweep`, `faults`, `frames`, `global_alloc`, `global_cap`,
`global_fit_fence`, `global_fit_tail`, `global_live`, `global_policy`,
`global_realloc_moves`, `global_va_full`, `hatch`, `host_press_age`,
`host_pressure`, `idle_home`, `idle_tails`, `idle_tails_held`,
`idle_tails_held_budgeted`, `no_alloc`, `peak_warmzero`, `present`,
`reclaim`, `scatter`, `spans`, `tenants_default`). `global_fit_tail` skips
`realloc_guard` (>120 s under TSan locally); `faults`, `frames`, `spans`'
`spans` test, and `global_fit_fence` are reported ignored by their existing
`cfg_attr(pagepool_tsan, ignore = "...")` attributes; `global_policy`'s
child test is reported ignored (its parent spawns it).

`pagepool_suite_a` and `global_alloc` were promoted into the default set in
W84 after fixing W83-F1/F2 (see the W84 section below);
`--include-known-findings` remains accepted as a compatibility no-op.
Still excluded from all default runs: `microbench`/`small_bench` (mimalloc
benchmark modules, cfg-gated under `cfg(pagepool_tsan)`, not built under
TSan), `loom_*`/`shuttle_*` (gated by their own lanes), and the
`global_fit_tail::realloc_guard` slow test (>120 s under TSan).

Result (`scripts/ci/concurrency-quality-gates.sh --lane pagepool-tsan
--offline`, fresh Docker Linux arm64 container, W84 fix): **exit 0, 126 s
wall**; 34 target summaries: **59 passed, 0 failed, 55 ignored, 1 filtered**,
no ThreadSanitizer warnings. The 55 parent-level ignored entries include 50
process-isolated child tests actually executed by `pagepool_suite_a..e`
(15 + 7 + 6 + 10 + 12), so **109 TSan-instrumented test executions** ran in
total (59 parent-level tests including 5 suite wrappers + 50 child tests).
`lib` runs 14 tests (1.7 s), `global_alloc` 10 tests (5.9 s), and
`pagepool_suite_a` its 15 process-isolated cross-thread/free-present/purger/
span-fit/span-move/warmres-age modules (8.7 s); `base_pages` is the slowest
single target (~13 s); total test time is ~55 s plus cold
build-std/compile and per-target cargo overhead.

### `ubsan` — documented GAP (exit 78), no passing lane

Probe with pinned 1.96.0:

```sh
RUSTC_BOOTSTRAP=1 RUSTFLAGS="-Zsanitizer=undefined" cargo check -p pg_qsort --lib --locked
```

Exact error:

```text
error: incorrect value `undefined` for unstable option `sanitizer` - comma separated list of sanitizers: `address`, `cfi`, `dataflow`, `hwaddress`, `kcfi`, `kernel-address`, `kernel-hwaddress`, `leak`, `memory`, `memtag`, `safestack`, `shadow-call-stack`, `thread`, or 'realtime' was expected
```

Rust has no UBSan sanitizer on this toolchain. UBSan for C/FFI code would
need a separate C compiler-instrumented build (`-fsanitize=undefined` via
`CC`/C build flags), which is a tracked gap. `--lane ubsan` prints this GAP
and exits 78 (never a pass).

## Coverage matrix

| Area / crate | Concurrency models in tree | Wired gate coverage | Remaining gap |
|---|---|---|---|
| `waiter` (park/unpark, latch Dekker mirror, flushpipe, pg_sema, io tokens) | loom 25 + loom_litmus 1 | `loom`: 26 passed; `tsan`: 26 passed / 1 ignored; `asan`: 26 passed / 1 ignored (W72) | No Miri (direct `latch` model now in the loom gate) |
| `latch` direct lost-wakeup model | `crates/backend/storage/ipc/latch/tests/loom.rs` | `loom`: 6 passed (W79, 41.51 s) | Slow (~42 s); no sanitizer/Miri lane |
| `pg_barrier` phase protocol | `crates/backend/storage/ipc/pg_barrier/tests/loom.rs` | `loom`: 3 passed (W79, 0.01 s) | Covered |
| `fdnb` duplex protocol | `crates/backend/libpq/fdnb/tests/loom.rs` | `loom`: 2 passed | Mirror dialect; no real syscalls |
| `pgrc_marks` | `crates/backend/access/pgrcolumnar/pgrc_marks/tests/loom.rs` | `loom`: 7 passed | No sanitizer/Miri |
| `pgrc_read` | `crates/backend/access/pgrcolumnar/pgrc_read/tests/loom.rs` | `loom`: 5 passed (W79, 0.13 s) | Covered |
| `pgrc_write` | `crates/backend/access/pgrcolumnar/pgrc_write/tests/loom.rs` | `loom`: 6 passed (W79, 2.40 s) | Covered; test harness uses 4 MiB loom stacks for real seal call chains and loom atomics in the seeded calibration twin |
| `runtime` scheduler/ledger models | `crates/backend/executor/runtime/tests/loom.rs` | `loom`: 43 fast models passed (W79, 15.64 s) | 10 slow models excluded (>180 s for 8; >60 s each for `stream_source_handshake`/`stride_two_active_rgs_exactly_once`); decide timeout/budget |
| `pagepool` loom | `loom_central`, `loom_abandoned`, `loom_small`, `loom_runs` | Fast subset: 6 passed (`loom_abandoned` 2, `loom_central` 2, `loom_small` 2) | `three_threads_pop_and_push_back` (>30 min locally) and `loom_runs` (>120 s) excluded; not wired to a timeout gate |
| `pagepool` shuttle | `shuttle_claim`, `shuttle_dead`, `shuttle_retag`, `shuttle_shed`, `shuttle_shelf`, `shuttle_r1` | 6 passing models (W73 fixed and promoted `shuttle_r1` into the shuttle gate) | None in the wired shuttle set; `--lane shuttle-r1` remains as a focused single-model lane |
| `types_error` | unit tests | `miri`: 15 passed | No loom/sanitizer needed; pure logic |
| `pg_errno` | unit test | `miri`: 1 passed (Miri covers the errno FFI shim) | No sanitizer lane |
| `pg_qsort` | unit tests | `asan`: 6 passed; `miri`: 6 passed (W72) | Covered (W71 fixed empty-slice pointer UB) |
| `secure_zero` | unit tests | `miri`: 5 passed (W72) | No sanitizer lane; Miri covers volatile wipe test |
| Page-pool TSan | `cfg(pagepool_tsan)` hooks in `crates/_support/pagepool` + `scripts/pagepool-tsan.sh` | W84 `pagepool-tsan`: **34 default targets / 109 test executions passed** (126 s fresh Docker container, no TSan reports); W84 fixed W83-F1/F2 and promoted `pagepool_suite_a`/`global_alloc` | `global_fit_tail::realloc_guard` >120 s (skipped); `faults`/`frames`/`spans`/`global_fit_fence` minor-fault/fork tests ignored under TSan; `microbench`/`small_bench` gated under `cfg(pagepool_tsan)`; full-workspace sanitizer coverage still unwired |
| Everything else (full workspace) | dozens of additional loom/shuttle/FFI paths | None | Full 943-crate workspace tests/sanitizers/Miri remain unwired |

## Known gaps / recommended follow-ups

1. **Resolved (W73): `shuttle_r1`** (`crates/_support/pagepool/tests/shuttle_r1.rs`):
   the non-Linux inline `return_warm` fallback now uses counted R1-ordered
   `return_warm_now` and is excluded under `cfg(shuttle)` so the model runs
   the deferred landing/`serve_ask` path on every host. `shuttle_r1` passes
   and is part of the default shuttle gate (6 models); `--lane shuttle-r1`
   remains for a focused run.
2. **Resolved (W79): loom static `pgsync::Mutex` cone** — static `Mutex::new`
   sites across the `memledger`/`mempolicy`/`pgstat`/`fd`/`types_rel`/columnar
   cone now use `pgsync::process_global!` (plain static native/sim,
   per-iteration lazy state under loom), with `pgsync::AtomicTryUpdate` and
   `pgsync::clear_poison` papering and a test-only `--cfg loom`
   release-family RE2 carve-out in `regexp_alt/build.rs`. `latch`,
   `pg_barrier`, `pgrc_read`, the 43 fast `runtime` models, and `pgrc_write`
   are wired into the loom gate (104 tests). Remaining: 10 slow `runtime`
   models and slow pagepool models are excluded by budget.
3. **Miri findings — fixed and wired (W71/W72):** `pg_qsort` empty-slice
   pointer arithmetic UB (`crates/_support/pg_qsort/src/lib.rs:155`) and
   `secure_zero` test Stacked Borrows UB
   (`crates/_support/secure_zero/src/lib.rs:98`) are fixed and included in
   the `miri` lane (27 tests; ~402 s, 60-minute hosted job timeout).
4. **Page-pool coverage:** gate the fast loom subset (done); decide on
   timeout/budget for `three_threads_pop_and_push_back` and `loom_runs`;
   W83 restored `scripts/pagepool-tsan.sh` and wired the `pagepool-tsan`
   lane, and W84 fixed the two TSan findings (**W83-F1**
   `os.rs::mapped_of` Relaxed fd publication; **W83-F2** central stale
   `next_batch` reads racing reused-block writes) and promoted
   `pagepool_suite_a`/`global_alloc`: all 34 default targets / 109 test
   executions pass in 126 s fresh Docker with no TSan reports.
   `global_fit_tail::realloc_guard` is >120 s under TSan and excluded; the
   `faults`/`frames`/`spans`/`global_fit_fence` minor-fault/SEGV tests are
   ignored under `cfg(pagepool_tsan)`; `microbench`/`small_bench` remain
   cfg-gated under `cfg(pagepool_tsan)`. The `waiter` ASan 40-byte leak was
   a test-only leak fixed by W71; `waiter` is now wired into the `asan` lane.
5. **UBSan:** no Rust UBSan is available on pinned 1.96.0. If C/FFI sanitizer
   coverage is needed, add a separate C-instrumented build lane
   (`CC=clang CFLAGS=-fsanitize=undefined,address`) rather than claiming Rust
   UBSan.
6. **Hosted execution:** run `.github/workflows/quality-gates.yml` via
   `workflow_dispatch` on Ubuntu 24.04 x86_64 and record the run on the
   workflow/docs; local evidence is macOS arm64 host + Linux arm64 Docker only.
   The next dispatch will also be the first hosted run of the W73 `shuttle_r1`
   model in the shuttle gate, the W72-extended Miri/ASan lanes, and the W79
   104-test loom lane (cold compile of the expanded cone/timings unvalidated
   on hosted runners).

## W71 Miri/ASan fixes (2026-12-22)

Phase 3 item 6 follow-up. This section records fixes for the three findings
above (`pg_qsort` Miri UB, `secure_zero` Miri UB, and the `waiter` ASan
40-byte leak) without changing W69's original wiring/evidence. No Rust
`Cargo.toml`/`Cargo.lock`, script, workflow, or other doc was modified.

Miri was validated with a temporary `RUSTUP_HOME` containing
`nightly-2026-12-21` (`rustc 1.103.0-nightly (47a8f579a 2026-12-20)`) with
`miri` + `rust-src`; host `~/.rustup`/`~/.cargo` were not modified. ASan was
validated with the same disposable Docker `rust:1.96-bookworm` container
recipe as W69 (Linux arm64, leak detection left enabled).

### 1. `pg_qsort`: empty-slice pointer arithmetic (fixed)

- **Root cause:** in `qsort_rec` (`crates/_support/pg_qsort/src/lib.rs`) the
  `n < 7` insertion-sort path computed `a.add(1)` (and `a.add(n)` in the loop
  condition) before either loop. For an empty slice, `a = v.as_mut_ptr()` is
  the dangling aligned pointer of a zero-length `&mut [T]`; offsetting it by
  one element (`8` bytes for the test element type) is UB under Rust's
  in-bounds pointer rules and Miri rejected it. C's `sort_template.h` forms the
  same pointer expressions, but the loops have zero iterations for `n <= 1`.
- **Fix:** after the existing top-of-loop `chk()?`, return early for `n <= 1`
  before any pointer arithmetic. This preserves the exact C comparator/swap
  order and interrupt-check placement (the check still runs once for `n == 0`),
  and keeps `n == 1` a no-op.
- **Test:** added `empty_and_singleton_inputs_are_noops` to the existing unit
  test module (no new integration test file; `autotests = false` registry guard
  untouched): exercises `pg_qsort`, `pg_qsort_arg`, and
  `pg_qsort_interruptible` on empty and one-element slices, asserting no
  comparator calls for empty input and the one interrupt check.

### 2. `secure_zero`: Stacked Borrows UB in test (fixed)

- **Root cause:** `tests::not_elided_when_result_unused`
  (`crates/_support/secure_zero/src/lib.rs`) saved `let ptr = secret.as_ptr()`
  before `secure_zero(&mut secret)`. The mutable reborrow inside `secure_zero`
  invalidated that shared-raw-pointer tag under Stacked Borrows, so the later
  `read_volatile(ptr.add(i))` was UB. The implementation itself (`write_volatile`
  loop over non-empty ranges plus `compiler_fence(SeqCst)`; empty/ZST guards)
  needed no change and preserves zeroization/optimization-barrier semantics.
- **Fix:** derive the readback pointer from `secret` after `secure_zero(&mut
  secret)` returns, keeping the volatile readback so the test still checks the
  wiped bytes without enabling dead-store elimination assumptions.

### 3. `waiter`: 40-byte LeakSanitizer report (fixed; test-only leak)

- **Root cause:** not a production leak. LeakSanitizer attributed the single
  40-byte allocation to the test-only `Box::leak(Box::new(Slot::new()))` in
  `waiter::tests::owner_token_is_the_locked_token_through_a_slot_life`
  (`crates/backend/storage/ipc/waiter/src/tests.rs:594` before the fix;
  `Slot` is 40 bytes on Linux arm64). A second test
  (`timed_park_lapped_by_cadence_returns_recheck`, `tests.rs:69`) also used
  `Box::leak(Box::new(Slot::new()))`; both deliberately created `'static`
  slots even though the tests only need a call-scoped slot. The production
  boot slab is the static `SLOTS` array in `.bss` and the extension slab is
  the intentional boot-lived `Vec::leak` in `WaiterSlabInit`; neither was
  reported.
- **Old symbolized LSan trace (before fix):**
  `Direct leak of 40 byte(s) in 1 object(s)` allocated via
  `alloc::alloc::alloc` -> `Box::new` in
  `waiter::tests::owner_token_is_the_locked_token_through_a_slot_life`
  (`tests.rs:593/594`, `Box::leak(Box::new(Slot::new()))`); 25 tests passed
  before LSan failed the process with exit 1.
- **Fix:** use stack-owned `let slot = Slot::new()` in both tests; no thread
  retains the slot after the test call and `VirtualClock` sleeper registration
  is scoped to the blocking wait, so behavior is unchanged and no heap slot is
  leaked.

### W71 validation results

- **Unit tests (macOS arm64, pinned 1.96.0, `--locked --offline`):**
  `cargo test --locked --offline -p pg_qsort -p secure_zero`:
  `pg_qsort --lib` **6 passed, 0 failed**;
  `pg_qsort_suite` **5 passed, 0 failed**;
  `secure_zero --lib` **5 passed, 0 failed**; doc-tests 0.
  `cargo test -p waiter --lib --locked --offline`:
  **25 passed, 0 failed, 1 ignored** (`tests::virtual_time_drives_timeouts`).
- **Miri (`RUSTUP_HOME=<temp>` `cargo +nightly-2026-12-21 miri test -p
  pg_qsort -p secure_zero --lib --locked --offline`):**
  `pg_qsort` **6 passed, 0 failed** (401.70 s on this host; `sorts_correctly`
  runs large cases under Miri); `secure_zero` **5 passed, 0 failed** (0.81 s).
  Exit 0, no UB diagnostics.
- **ASan (Docker `rust:1.96-bookworm`, Linux arm64, leak detection enabled):**
  same container command as the W69 `asan` lane, run for `CRATE=waiter` and
  `CRATE=pg_qsort`:
  `waiter --lib` **26 passed, 0 failed, 1 ignored**, exit 0, **no
  LeakSanitizer report** (previously 40-byte leak / exit 1);
  `pg_qsort --lib` **6 passed, 0 failed**, exit 0, no ASan/LSan report.

### Optional triage: `shuttle_r1` (not fixed in W71; superseded by W73 below)

Re-ran `RUSTFLAGS="--cfg shuttle" cargo test -p pagepool --test shuttle_r1
--release --locked --offline` on the macOS arm64 host: deterministic failure
reproduced at `tests/shuttle_r1.rs:55` ("R1's ask was served by a plain purge,
not return_warm_now"). Root-cause observation from code reading:
`pagepool::return_warm()` has a `cfg!(not(target_os = "linux"))` inline path
that calls `purge_now(can, None)`, clears `LANDING`, and returns the asked
bytes without calling `return_warm_now`; `r1_counts().calls` is incremented
only inside `return_warm_now`. Thus on macOS an ask can be served through the
plain-purge branch with `asked != 0` yet zero `r1_counts().calls` delta, and
the following `serve_ask_now()` calls see `LANDING` already cleared. The test
assertion/model and that macOS fallback path need a pagepool-owner decision
(route the fallback through counted `return_warm_now`, or make the test accept
the plain-purge path); no pagepool source/test was changed here.

### Remaining Miri/ASan blockers at end of W71 (superseded by W72 below)

- `scripts/ci/concurrency-quality-gates.sh` was intentionally not edited in
  W71's disjoint scope: its `miri` lane still ran only `types_error` +
  `pg_errno`, and its `asan` lane only `pg_qsort`. Both `pg_qsort` and
  `secure_zero` are now Miri-clean; `waiter` is now ASan-clean with leak
  detection enabled. (W72 wired all of these into the lanes below.)
- `pg_qsort`'s Miri runtime (~402 s) is dominated by the existing large
  duplicate/sorted cases; adding it to the default Miri lane needs a lane
  timeout/budget decision (or a slower scheduled lane), while `secure_zero`
  adds <1 s. (W72 included it in the default lane with a 60-minute hosted
  job timeout.)
- `waiter` still has no Miri lane (loom + TSan + now ASan cover it); full
  workspace Miri/sanitizers and the `memledger`/`pgstat` static loom blocker
  remain as recorded above.
- **Recommended next task:** extend the script/workflow (separate from W71's
  scope) to add `-p pg_qsort -p secure_zero` to the Miri lane with an adequate
  timeout and to run `waiter` as an ASan crate (either a multi-crate loop or a
  dedicated asan crate list), then re-run the hosted workflow dispatch. The
  `shuttle_r1` macOS fallback/counting mismatch is a good follow-up for the
  pagepool owner. (Script/workflow wiring done in W72 below.)

## W72 wiring update (2026-12-22)

Wired the W71 fixes into the gates; no Rust source, `Cargo.toml`/
`Cargo.lock`, or expected output changed.

- `scripts/ci/concurrency-quality-gates.sh`: the default `miri` lane now runs
  `cargo +<toolchain> miri test -p types_error -p pg_errno -p pg_qsort -p
  secure_zero --lib --locked` (27 tests; ~402 s locally, dominated by
  `pg_qsort`; help/list/lane notes record the runtime). The `asan` lane runs
  `run_sanitizer_container address pg_qsort` then
  `run_sanitizer_container address waiter` (every sanitizer lane uses one
  fresh container per crate; sequential exit handling under
  `set -euo pipefail`, leak detection enabled). Self-test required tokens now
  cover `secure_zero`, `pg_qsort`, and both ASan crate invocations.
- `.github/workflows/quality-gates.yml`: Miri job
  name/command/summary now cover all four packages and its timeout is
  **60 minutes** (accommodates ~402 s local `pg_qsort` Miri plus cold
  compile); sanitizer job name/summary cover ASan `pg_qsort` + `waiter` and
  the stale `waiter` leak note is removed. Remaining documented gaps are
  unchanged: UBSan GAP (`rustc 1.96.0` rejects `-Zsanitizer=undefined`),
  loom static blockers (`memledger` E0015 for
  `latch`/`pg_barrier`/`pgrc_read`/`runtime`, `pgstat` + libre2 for
  `pgrc_write`), and the separate `shuttle-r1` deterministic reproducer
  (fixed and promoted in W73 below).
- Local W72 validation: `bash -n` and `/bin/bash -n` (stock 3.2.57) pass;
  `shellcheck scripts/ci/concurrency-quality-gates.sh` is clean; `--help`,
  `--list`, `--dry-run --lanes miri,asan,tsan --offline`, and `--self-test`
  pass; workflow YAML parses and `actionlint .github/workflows/quality-gates.yml`
  is clean; `python3 scripts/ci/check_doc_paths.py` passes (72 files, 3082
  citations, 0 missing). Local Docker ASan lane run (`--lanes asan`, Linux
  arm64 `rust:1.96-bookworm`): **42.7 s total, exit 0**;
  `pg_qsort --lib` 6 passed, 0 failed; `waiter --lib` 26 passed, 0 failed,
  1 ignored; no ASan/LSan reports. The Miri lane was not re-run in W72 (W71
  recorded the same four-package set: 27 passed, 0 failed; pinned
  `nightly-2026-12-21` + `miri` is not installed on this host), so W72
  validated its command via dry-run/self-test only.
- Remaining gaps / next steps: dispatch the W72-extended hosted workflow to
  validate x86_64 timings (Miri 60-min job, sanitizers 45-min job) and image
  pulls; `shuttle_r1` was still triaged as a follow-up in W72 and is fixed
  and promoted in W73 below; `scripts/pagepool-tsan.sh` (pagepool TSan) and
  full workspace Miri/sanitizer coverage (including `mempolicy`) remain
  unwired; no Rust UBSan exists on pinned 1.96.0.


## W73 `shuttle_r1` fix and promotion (2026-12-22)

Resolved the deterministic `shuttle_r1` failure on the macOS arm64 host and
promoted it into the default shuttle gate; no model assertion or weakening
was needed.

### Decision / root cause

`pagepool::return_warm()` asks the purger for an R1 release by setting
`LANDING`; when `THREAD` is null on non-Linux hosts (no pool threads), its
`cfg!(not(target_os = "linux"))` fallback released inline and cleared
`LANDING` via `purge_now(can, None)`. That plain purge path did not call
`return_warm_now`, so `r1_counts().calls` (and step counters) never moved on
macOS even when an ask was served inline, and it used the plain-purge
release order instead of R1's order. The documented R1 clock contract
(`R1Counts`: "every `return_warm_now` (the purger's and the ladder thread's
own), by step") and the model assertion both expect the counted R1 path.

Changes in `crates/_support/pagepool/src/purger.rs`:

- The non-Linux no-pool-thread fallback now calls `return_warm_now(can as
  usize)` rather than `purge_now(can as usize, None)`. It still releases
  inline on the ladder thread, clears `LANDING` with the same CAS, and returns
  the same asked bytes; only the R1 order and accounting are corrected.
  Linux's threaded path is untouched.
- The fallback condition is now `cfg!(all(not(target_os = "linux"),
  not(shuttle)))`. Under `cfg(shuttle)` the test supplies the purger thread
  on every host, so macOS now models the same deferred `LANDING`/`serve_ask`
  race as Linux rather than taking the inline branch. This strengthens model
  portability without changing production mac/Linux behavior.

Promotion/wiring:

- `scripts/ci/concurrency-quality-gates.sh`: `lane_shuttle` now runs
  `shuttle_claim`, `shuttle_dead`, `shuttle_retag`, `shuttle_shed`,
  `shuttle_shelf`, and `shuttle_r1` (6 tests). `shuttle-r1` remains a valid
  lane selecting only `shuttle_r1` (now passing, no longer a known-failing
  reproducer). Help/list/top comments and self-test tokens were updated
  (`shuttle_r1` now checked in `--dry-run --lanes all`).
- `.github/workflows/quality-gates.yml`: model summary records the six-model
  shuttle gate and that `shuttle-r1` is no longer a known failure (still
  available as `--lane shuttle-r1`).

### W73 validation (macOS arm64, pinned Rust 1.96.0, `--locked --offline`)

| Command | Result | Time |
|---|---|---|
| `RUSTFLAGS="--cfg shuttle" cargo test -p pagepool --test shuttle_r1 --release --locked --offline` | **1 passed, 0 failed**, exit 0 | 0.78 s test (7.27 s cold compile+run) |
| `scripts/ci/concurrency-quality-gates.sh --lane shuttle-r1 --offline` | **1 passed, 0 failed**, exit 0 | 1.70 s wall |
| `scripts/ci/concurrency-quality-gates.sh --lane shuttle --offline` | **6 passed, 0 failed**, exit 0 (claim 0.02 s, dead 1.88 s, r1 0.76 s, retag 5.77 s, shed 2.37 s, shelf 1.74 s) | 18.17 s wall (cold compile 3.95 s) |
| `scripts/ci/concurrency-quality-gates.sh --lane loom --offline` | **41 passed, 0 failed**, exit 0 (waiter 25 0.36 s, litmus 1 0.00 s, fdnb 2 0.51 s, pgrc_marks 7 0.50 s, pagepool fast subset 6: abandoned 2 0.03 s, central 2 8.42 s, small 2 0.07 s) | 40.77 s wall (cold compile) |
| `cargo fmt --check -p pagepool` | clean, exit 0 | — |
| `bash -n`, `/bin/bash -n`, `--self-test`, `--dry-run --lanes shuttle --offline` | pass (dry-run lists `--test shuttle_r1`); `shellcheck` clean; `actionlint .github/workflows/quality-gates.yml` clean | — |
| `python3 scripts/ci/check_doc_paths.py` | pass (72 files, 3091 citations checked: 2930 exist, 161 allowlisted, 0 missing) | — |

A temporary non-`cfg(shuttle)` macOS test (added and removed without touching
committed files; `cargo test -p pagepool --test w73_tmp --locked --offline`)
exercised the non-Linux inline fallback directly: `return_warm()` on one
WarmDirty superpage returned `asked > 0`, incremented `r1_counts().calls` by
exactly 1, left `landing(u32::MAX) == 0`, and passed `hooks::check()`.

Existing default lib tests: `cargo test -p pagepool --lib --locked --offline
-- --test-threads=1` gives **11 passed, 1 failed** because
`tests::pool_kernels` fails its `s.claimed == 0` assertion on this macOS host
(parked/stranded shelf bytes). Re-running with the unchanged pre-W73
`purger.rs` reproduces the identical failure, so it is pre-existing and
unrelated to this fallback change; the default lib lane is not part of the
concurrency quality gate. All gated shuttle/loom models above pass.

Remaining blockers/recommendation: no `shuttle_r1` blocker remains. Hosted
x86_64 dispatch of `.github/workflows/quality-gates.yml` (now including W73
shuttle_r1 and the W72-extended Miri/ASan lanes) is still pending; the
pre-existing macOS `pagepool --lib` `pool_kernels` failure and absent
`scripts/pagepool-tsan.sh` / full-workspace sanitizer coverage remain
separate tracked gaps.

## W79 loom static-cone unblock and lane promotion (2026-12-22)

Unblocked the `memledger`/`pgstat` static synchronization cone under
`RUSTFLAGS="--cfg loom"` without changing production build behavior, then
promoted the newly passing fast models into the default `loom` lane
(41 -> 104 tests). `Cargo.lock` is unchanged.

### Root cause and fixes

- **E0015 static `pgsync::Mutex::new` / `AtomicU64::new`**: `pgsync`'s loom
  world uses loom's synchronization types, whose constructors are not const.
  Static sync state in the affected dependency cone was converted to the
  existing `pgsync::process_global!` shim (plain `static` native/sim,
  per-iteration `lazy_static::Lazy` unit struct under `--cfg loom`), preserving
  the exact native static initializer and call-site text:
  - `memledger` (`REG`, `PASS`, `HOOKS`, `TAIL_BUF`, `SHARED`), `mempolicy`
    (`TEST_LOCK`, `STATE`)
  - `pgstat` (`SHARED_ARCHIVER`, `SHARED_BGWRITER`, `SHARED_CHECKPOINTER`,
    `SHARED_IO`, `SHARED_STATS`, `SHARED_SLRU`, `SHARED_WAL`,
    `STATES_AFTER_SHUTDOWN`)
  - `types_rel` (`INTERNED`), `adt_datetime` (`INTERNED`), `miscinit`
    (`INTERNED`), `fd` (`OWNERS`, `NAMED_TEMP`), `guc`
    (`PUBLISH_BUILTIN_INDEX`), `bufmgr` (`ACTIVE_HELD`), `pgrc_read`
    (`CLOSED_PARTS`), `pgrc_codec` (`DCTX`, `CCTX`), `pgrc_spool` statics
    already used the shim; its const constructors and `pgrc_am`/`pgrc_read`/
    `pgrc_spool` const constructors that built loom mutexes now have a
    non-const `--cfg loom` arm (`KeptPool::new`, `StandIns::new`,
    `Cache::new`, `Registry::new`, `Ledger::new`).
  - `pgrc_write` (`SWEPT`, `GATE_MU`), `pgrc_am` (`LOAD_FAILED`), `pgrc_wal`
    (`RECOVERY_ENDED`).
- **loom API deltas papered in `pgsync`**:
  - `pgsync::AtomicTryUpdate`: std renamed `fetch_update` to `try_update` on
    Rust 1.96; loom 0.7.2 has only `fetch_update`. Native/sim call the
    inherent std method; loom delegates to `fetch_update` with identical
    compare-exchange-loop semantics. Imported by `pgrc_read::openpart` and
    `runtime::sched`.
  - `pgsync::clear_poison(&mutex)`: std/sim call `Mutex::clear_poison`;
    loom's mutex never poisons, so the model-only arm is a no-op. `pgstat`'s
    seven reset callbacks call the helper.
  - `fd::buffile` uses `pgsync::thread::ThreadId` (std alias natively) so
    loom's `ThreadId` agrees with `fd::orphan`.
- **`regexp_alt/build.rs`**: release-family RE2 policy still panics for any
  shipped release build without libre2 (including `PGRUST_FORCE_NO_RE2`).
  Test-only `--cfg loom` model builds (detected from
  `CARGO_ENCODED_RUSTFLAGS`/`RUSTFLAGS`) are carved out: missing libre2 or
  `PGRUST_FORCE_NO_RE2=1` proceeds loudly with the Spencer-only engine. No
  production build changes; local host lacks libre2, so this lets
  `-p runtime`/`-p pgrc_write` `--release` loom builds run offline.
- **Manifest check-cfg**: added `[lints] workspace = true` to the seven
  crates whose new `process_global!` expansion first needed the workspace
  `unexpected_cfgs` check-cfg list (`memledger`, `mempolicy`, `types_rel`,
  `bufmgr`, `pgstat`, `adt_datetime`, `miscinit`), matching existing users.
- **`pgrc_write/tests/loom.rs` harness fixes (no model weakening)**:
  - loom's generator-backed threads default to a 32 KiB stack and its main
    model closure also runs on that stack; the real `ParEngine` seal call
    chain overflowed it. Tests now spawn workers/oracles through a helper
    with a 4 MiB loom stack (512 KiB generator words; fits an 8 MiB
    `RLIMIT_STACK`). The oracle runs in a spawned thread so its seal path
    is not on the model closure's small stack; modeled interleavings are
    unchanged.
  - the seeded lost-wake calibration twin now uses
    `loom::sync::atomic::AtomicU64` instead of `std::sync::atomic` (loom does
    not intercept the std atomic, so the earlier test could not observe the
    seeded lost wake). With loom's atomic, loom correctly reports the
    seeded deadlock.

### W79 local evidence (macOS arm64, pinned Rust 1.96.0, `--locked --offline`)

| Command | Result | Test time |
|---|---|---|
| `RUSTFLAGS="--cfg loom" cargo test -p latch --test loom --release --locked --offline` | **6 passed, 0 failed**, exit 0 | 41.51 s (earlier runs 42.75 s / 43.35 s) |
| `RUSTFLAGS="--cfg loom" cargo test -p pg_barrier --test loom --release --locked --offline` | **3 passed, 0 failed**, exit 0 | 0.00–0.01 s |
| `RUSTFLAGS="--cfg loom" cargo test -p pgrc_read --test loom --release --locked --offline` | **5 passed, 0 failed**, exit 0 | 0.13 s |
| `RUSTFLAGS="--cfg loom" cargo test -p runtime --test loom --release --locked --offline -- --skip <10 slow names>` | **43 passed, 0 failed, 10 filtered out**, exit 0 | 15.64 s (earlier 15.82 s) |
| `RUSTFLAGS="--cfg loom" cargo test -p runtime --test loom --release --locked --offline` (full, probe) | 45 passed before kill; 8 models still running after 180 s (`stream_source_handshake`/`stride_two_active_rgs_exactly_once` >60 s each) | killed at ~180 s |
| `RUSTFLAGS="--cfg loom" cargo test -p runtime --test loom --release --locked --offline -- --skip <the 8 still-running names>` | **45 passed, 0 failed** | 151.36 s |
| `RUSTFLAGS="--cfg loom" cargo test -p pgrc_write --test loom --release --locked --offline` | **6 passed, 0 failed**, exit 0 | 2.40 s (final full lane) / 2.37 s / 4.49 s (4 MiB stack run) |
| `scripts/ci/concurrency-quality-gates.sh --lane loom --offline` | **104 passed, 0 failed**, exit 0 | 151.38 s wall (2:31; includes compile of the touched cone + all 10 cargo invocations) |
| `bash -n`, `/bin/bash -n`, `shellcheck`, `actionlint .github/workflows/quality-gates.yml`, `--self-test`, `--dry-run --lanes loom --offline`, `python3 scripts/ci/check_doc_paths.py` | pass; dry-run lists all 10 loom invocations including runtime `--skip` list | — |

`runtime` fast gate excludes: `dag_abort_live_siblings_completes_once`,
`dag_fanout_publish_exactly_once`, `finalization_protocol`,
`ledger_starved_leave_wake_gate_no_lost_wakeup`,
`mailbox_bounded_pipeline_delivers_and_closes`,
`mailbox_mpmc_close_wakes_every_receiver`,
`mailbox_try_send_feeder_never_loses_a_chunk`,
`standing_predrive_death_reap_unparks_leader`,
`stream_source_handshake`, `stride_two_active_rgs_exactly_once`.
No compile blocker remains for those models; they are excluded only for the
gate's runtime budget (recommended follow-up: per-model timeout/size budget
or a slower scheduled lane).

### W79 remaining gaps / next steps

- Dispatch `.github/workflows/quality-gates.yml` on Ubuntu 24.04 x86_64 to
  validate the expanded loom lane cold-compile/timings, Miri 60-minute job,
  and Docker sanitizer lanes (all still unvalidated hosted runs).
- Decide timeout/budget for the 10 slow `runtime` loom models and the slow
  `pagepool` loom tests (`three_threads_pop_and_push_back`, `loom_runs`).
- Full-workspace loom/shuttle/sanitizer/Miri coverage remains unwired;
  `scripts/pagepool-tsan.sh` remains absent; UBSan is still unsupported on
  Rust 1.96.0.


## W83 pagepool TSan wrapper and lane restoration (2026-12-22)

Restored the crate-referenced `scripts/pagepool-tsan.sh` wrapper and wired a
new `pagepool-tsan` lane into `scripts/ci/concurrency-quality-gates.sh`
(also in the default/all lane set and the workflow sanitizer job). The
validated recipe uses `RUSTC_BOOTSTRAP=1` with
`RUSTFLAGS="--cfg pagepool_tsan -Zsanitizer=thread"` and `-Zbuild-std`, in a
disposable `rust:1.96-bookworm` container (host mode is also supported when
the active toolchain already has `rust-src`; no host packages/components are
installed). No production Rust source, `Cargo.toml`, or `Cargo.lock` was
changed; the only Rust changes are test-only `cfg(pagepool_tsan)` gates in
`crates/_support/pagepool/tests/microbench.rs` and
`crates/_support/pagepool/tests/small_bench.rs`.

### Wrapper usage and exact command

```sh
# Default 32-target pass (fresh disposable container; network for rust-src/build-std):
scripts/pagepool-tsan.sh --docker
# Or via the quality-gates script:
scripts/ci/concurrency-quality-gates.sh --lane pagepool-tsan --offline
# Reproduce a known-finding target / subset / timeout / jobs:
scripts/pagepool-tsan.sh --docker --filter pagepool_suite_a --timeout 300
scripts/pagepool-tsan.sh --docker --filter global_alloc
scripts/pagepool-tsan.sh --docker --include-known-findings
scripts/pagepool-tsan.sh --dry-run --docker --filter faults --jobs 4
```

Options: `--docker`, `--docker-image IMAGE`, `--offline` (passed to cargo;
in a fresh container `--offline` only works if crates/rust-src are already
cached, otherwise network is required), `--jobs N` (cargo `-j N`),
`--timeout SECS` (per-target timeout, default 300, 0 disables),
`--filter PATTERN` (comma-separated substring filter over all curated
targets; if no target name matches it is passed as a libtest test-name
filter), `--include-known-findings` (adds `pagepool_suite_a` and
`global_alloc`), `--dry-run`, `--list-targets`, `--help`. Bash 3.2 safe;
cleanup trap removes the container and host temp target dir; exit codes:
0 pass/dry-run, 1 test failure, 2 usage, 78 GAP (missing host
cargo/rustc/rust-src or Docker), 124 timeout.

Exact per-target cargo command inside the container (the container starts
with `CARGO_HOME=/tmp/cargo`, `CARGO_TARGET_DIR=/tmp/target`, repo mounted
read-only at `/repo`, `rustup component add rust-src` run inside the
disposable container, then each target runs):

```sh
RUSTC_BOOTSTRAP=1 RUSTFLAGS="--cfg pagepool_tsan -Zsanitizer=thread" \
  cargo test -p pagepool --features global --lib|--test <target> \
  --locked -Zbuild-std --target "$target" -- --test-threads=1
```

`--cfg pagepool_tsan` activates the crate's existing hooks: `src/lib.rs`
shrinks `FRAME_VA` from 16 TiB to 1 GiB (TSan app range), `src/global.rs`
uses `System` as the `Hatch` allocator so no mimalloc malloc override is
linked, `tests/hatch.rs` uses its `cfg(pagepool_tsan)` `hatch_block`, and
`tests/{faults,frames,spans,global_fit_fence}.rs` mark their
minor-fault/fork tests ignored (TSan shadow faults inflate `ru_minflt` and
its SEGV handler exits 66).

### Test-only fix: benchmark modules linking mimalloc

Before this fix, `pagepool_suite_c` segfaulted at startup under TSan:
`process didn't exit successfully: .../pagepool_suite_c-... --test-threads=1
(signal: 11, SIGSEGV: invalid memory reference)`; every child invocation
also exited 139 and `nm` showed `mi_malloc`/`mi_free` linked into the suite
binary. Cause: `tests/pagepool_suite_c.rs` includes `microbench.rs` and
`small_bench.rs`, which `use mimalloc::MiMalloc`; the unconditional mimalloc
dev-dependency with the `override` feature therefore took malloc from TSan,
contradicting the `Cargo.toml` comment that no test binary links mimalloc
under `cfg(pagepool_tsan)`. The test-only fix adds
`not(pagepool_tsan)` to the crate-level `#![cfg(...)]` of both benchmark
modules (they remain built normally for non-TSan runs). After the fix
`pagepool_suite_c` links no `mi_malloc`/`mi_free` and its 6 remaining
process-isolated modules pass under TSan (0.79 s).

### W83 local validation results

| Command | Result | Time |
|---|---|---|
| `scripts/ci/concurrency-quality-gates.sh --lane pagepool-tsan --offline` | **exit 0**, 32 default targets: 48 passed, 0 failed, 40 ignored (35 child tests actually run), 1 filtered; no TSan warnings | **106 s wall** (fresh Docker container, cold build-std) |
| `scripts/pagepool-tsan.sh --docker` (full 34-target probe before excluding findings) | exit 0 on that single run; 59 passed, 0 failed, 55 ignored (50 child tests run), 1 filtered; later repeated runs exposed W83-F1/F2 | 134 s wall |
| `scripts/ci/concurrency-quality-gates.sh --lane tsan --offline` | **exit 0**, `waiter --lib` 26 passed, 1 ignored | 27 s wall |
| `scripts/pagepool-tsan.sh --docker --filter global_alloc` (known finding) | **exit 66** (`ThreadSanitizer: reported 1 warnings`), 10 test assertions passed but TSan exit fails the process; reproduced W83-F2 (`api::zero_fill` write vs `central::next_batch` atomic read) | 29 s wall |
| `scripts/pagepool-tsan.sh --docker --filter by_arch_order --timeout 1` | exit **124** (per-target timeout enforced); cleanup trap removed the container (no leftover `pagepool-tsan` container) | 12 s wall |
| `bash -n`, `/bin/bash -n` (stock macOS 3.2.57), `shellcheck` on `scripts/pagepool-tsan.sh` and `scripts/ci/concurrency-quality-gates.sh` | pass | — |
| `scripts/pagepool-tsan.sh --help`, `--list-targets` (32), `--dry-run`, `--dry-run --docker --filter ...`, invalid `--jobs`/`--timeout`/unknown args (exit 2) | pass; dry-run prints exact `--cfg pagepool_tsan -Zsanitizer=thread` / `-Zbuild-std` commands without running cargo/Docker | — |
| `scripts/ci/concurrency-quality-gates.sh --self-test`, `--dry-run --lanes all --offline`, `--list` | pass (existing tokens preserved; new `pagepool-tsan` lane and `--cfg pagepool_tsan` tokens checked) | — |
| `actionlint .github/workflows/quality-gates.yml` | clean | — |
| `cargo fmt --check -p pagepool`; `cargo xtask check test-registry` | clean / DRY check ok | — |
| `python3 scripts/ci/check_doc_paths.py --root .` | pass (see W83 validation below; allowlist unused note only) | — |

### Findings (recorded in W83; fixed and promoted in W84 — see below)

Both findings are TSan-visible data races in production pagepool code; W83
scope allowed only test-only Rust fixes, so they are recorded here, excluded
from the default passing `pagepool-tsan` lane, and kept reproducible via
`scripts/pagepool-tsan.sh --docker --filter <target>` (or
`--include-known-findings`). No suppression file or masking is used.

**W83-F1 — `os.rs::mapped_of` PAGEMAP fd publication uses Relaxed ordering.**
Reproduced intermittently (~1/10 runs) in `pagepool_suite_a`'s
`t_cross_thread::cross_thread` (`tests/cross_thread.rs:116`, `take` →
`span::lazy_span` → `span::trim_reused` → `os::age_release_with` →
`os::residency` → `os::mapped_of`), and failed the `pagepool-tsan` lane once
with exit 101/child exit 66. Exact TSan summary/head:

```text
WARNING: ThreadSanitizer: data race (pid=...)
  Read of size 8 at 0xffff8da00060 by thread T6:
    #0 pread ...
    #1 pagepool::os::mapped_of /repo/crates/_support/pagepool/src/os.rs:466
    #2 pagepool::os::residency /repo/crates/_support/pagepool/src/os.rs:492
    #3 pagepool::os::age_release_with /repo/crates/_support/pagepool/src/os.rs:520
    ...
    #10 pagepool_suite_a::t_cross_thread::cross_thread::{closure#2} /repo/crates/_support/pagepool/tests/cross_thread.rs:116
  Previous write of size 8 at 0xffff8da00060 by thread T9:
    #0 open ...
    #1 pagepool::os::open_ro /repo/crates/_support/pagepool/src/os.rs:152
    #2 pagepool::os::mapped_of /repo/crates/_support/pagepool/src/os.rs:448
    ...
  Location is file descriptor 3 created by thread T9 at:
    #0 open ...
    #1 pagepool::os::open_ro /repo/crates/_support/pagepool/src/os.rs:152
    #2 pagepool::os::mapped_of /repo/crates/_support/pagepool/src/os.rs:448
SUMMARY: ThreadSanitizer: data race /repo/crates/_support/pagepool/src/os.rs:466 in pagepool::os::mapped_of
ThreadSanitizer: reported 1 warnings
```

Root cause: `static PAGEMAP: AtomicI32` uses `load(Relaxed)` and
`compare_exchange(-2, f, Relaxed, Relaxed)` in `mapped_of`
(`crates/_support/pagepool/src/os.rs:438-466`). A racing opener's fd is
published to another thread without a release/acquire edge, so TSan sees the
`open` (write) and the other thread's `pread` (read) unordered. The sibling
PAGEMAP_SCAN opener in `crates/_support/pagepool/src/present.rs:722-753`
already uses `load(Acquire)` and `compare_exchange(fd, f, AcqRel, Acquire)`.
Suggested follow-up fix: mirror that ordering in `mapped_of` (small
production change; not made in W83 per scope) and re-run
`--filter pagepool_suite_a` repeatedly.

**W83-F2 — central stack `next_batch` stale read races reused-block writes.**
Reproduced in `global_alloc` (3/5 direct runs failed; script
`--filter global_alloc` failed in 29 s with exit 66). Multiple distinct
TSan summaries were observed, all pairing a `pagepool::central::Stack::pop`
read of `central::Pool::next_batch` (`crates/_support/pagepool/src/central.rs:169`,
`link(addr_of_idx(i)).next_batch.load(Relaxed)`) with a non-atomic write to
the same address after the block was popped/reused by another thread. Exact
summary examples and representative stacks:

```text
# hashbrown reserve_rehash vs central next_batch (run 2)
  Write of size 8 at 0xff7200ba8008 by thread T264:
    #0 __tsan_memcpy
    #1 <hashbrown::raw::RawTable<(u64, alloc::string::String)>>::reserve_rehash ...
    #7 global_alloc::collections /repo/crates/_support/pagepool/tests/global_alloc.rs:109
  Previous atomic read of size 4 at 0xff7200ba8008 by thread T263:
    #0 core::sync::atomic::atomic_load::<u32>
    #2 <pagepool::central::Pool as pagepool::central::Nodes>::next_batch
       /repo/crates/_support/pagepool/src/central.rs:169
    #3 <pagepool::central::Stack>::pop::<pagepool::central::Pool>
       /repo/crates/_support/pagepool/src/central.rs:105
    #4 pagepool::central::pop /repo/crates/_support/pagepool/src/central.rs:285
    #5 pagepool::api::refill_block /repo/crates/_support/pagepool/src/api.rs:329
SUMMARY: ThreadSanitizer: data race .../core/src/ptr/mod.rs:552 in
  <hashbrown::raw::RawTable<(u64, alloc::string::String)>>::reserve_rehash::...

# api::zero_fill vs central next_batch (script --filter global_alloc run)
  Write of size 8 at 0xff7207222408 by thread T13:
    #0 __tsan_memset
    #1 pagepool::api::zero_fill (core/src/ptr/mod.rs:714)
    #2 pagepool::api::fill /repo/crates/_support/pagepool/src/api.rs:401
    #3 pagepool::api::take_block /repo/crates/_support/pagepool/src/api.rs:306
    #9 global_alloc::cache_blocks::{closure#0} /repo/crates/_support/pagepool/tests/global_alloc.rs:356
  Previous atomic read of size 4 at 0xff7207222408 by thread T9:
    #2 pagepool::central::Pool::next_batch /repo/crates/_support/pagepool/src/central.rs:169
    #3 pagepool::central::Stack::pop /repo/crates/_support/pagepool/src/central.rs:105
    #4 pagepool::central::pop /repo/crates/_support/pagepool/src/central.rs:285
    #5 pagepool::api::refill_block /repo/crates/_support/pagepool/src/api.rs:329
    #9 pagepool::global::imp::cache_alloc /repo/crates/_support/pagepool/src/global.rs:512
SUMMARY: ThreadSanitizer: data race .../core/src/ptr/mod.rs:714 in
  pagepool::api::zero_fill
ThreadSanitizer: reported 1 warnings
```

Root cause/context: `central.rs` documents that a `Stack::pop` read of the
head's `next_batch` may be stale because the pool zone is never unmapped or
`PROT_NONE`d, and relies on the tag CAS failing; the read is an atomic
`Relaxed` load, but once another thread pops and reuses that block the same
address is written non-atomically as user memory (or zero-filled), which is
a data race under the Rust/C++ memory model and TSan reports it. The pool
tests' correctness assertions still pass (10 passed), but TSan exits 66.
Follow-up needs a production design decision (e.g., make the header read
race-free by never reading a stale/reused node header or make user-visible
block writes atomic-safe/ordered with respect to stack reads) and is out of
W83's test-only scope. Re-run with
`scripts/pagepool-tsan.sh --docker --filter global_alloc`.

### W83 remaining coverage / next steps

- Fixed in W84: W83-F1 ordering in `os.rs::mapped_of` and W83-F2 central
  stale header read vs reused-block writes; `pagepool_suite_a` and
  `global_alloc` are now in the default `pagepool-tsan` set (all 34 targets)
  and `--include-known-findings` is a compatibility no-op. See W84 below.
- `global_fit_tail::realloc_guard` remains skipped (>120 s under TSan);
  decide a separate slow-lane budget if needed.
- `faults`, `frames`, `spans` (the `spans` test), and `global_fit_fence`
  fault-count/fork tests remain intentionally ignored under
  `cfg(pagepool_tsan)`; `microbench`/`small_bench` are not built under
  `cfg(pagepool_tsan)` (mimalloc override vs TSan).
- Hosted x86_64 dispatch of `.github/workflows/quality-gates.yml` (now
  including `--lanes asan,tsan,pagepool-tsan`) remains pending; local
  evidence is Linux arm64 Docker on this macOS arm64 host.
- Full-workspace sanitizer/Miri coverage and Rust UBSan remain unwired
  gaps outside pagepool.


## W84 pagepool TSan finding fixes and target promotion (2026-12-22)

Fixed both W83 TSan findings in production pagepool code without changing
`Cargo.toml`, `Cargo.lock`, or suppressing TSan, then promoted
`pagepool_suite_a` and `global_alloc` into the default `pagepool-tsan` gate.
Only Rust changes are in `crates/_support/pagepool/src/os.rs` (W83-F1) and
`crates/_support/pagepool/src/central.rs` (W83-F2); scripts/workflow/docs were
updated for the 34 default targets.

### 1. W83-F1 — `os.rs::mapped_of` PAGEMAP fd publication ordering (fixed)

- **Root cause:** `static PAGEMAP: AtomicI32` in
  `crates/_support/pagepool/src/os.rs` was loaded with `Relaxed` and
  populated with `compare_exchange(-2, f, Relaxed, Relaxed)`. A racing
  opener's `open("/proc/self/pagemap")` was therefore not ordered before
  another thread's `pread(fd, ...)` on the descriptor that thread loaded from
  `PAGEMAP`; TSan saw the `open` (write, in `open_ro`) and the `pread` (read,
  at `mapped_of`) unordered and reported a data race intermittently (~1/10)
  in `pagepool_suite_a`'s `t_cross_thread::cross_thread`.
- **All `PAGEMAP` sites:** the static is declared in `os.rs` and only
  accessed in `mapped_of` (the load and the compare_exchange); no other file
  references `PAGEMAP`. The sibling `PAGEMAP_SCAN` opener in
  `crates/_support/pagepool/src/present.rs` (`imp::fd`) already uses the
  matching `load(Acquire)` / `compare_exchange(..., AcqRel, Acquire)`
  pattern.
- **Fix:** in `mapped_of`, load with `Acquire` and publish the opened fd
  with `compare_exchange(-2, f, AcqRel, Acquire)`; a lost race's `Err(cur)`
  returns with `Acquire` ordering, pairing whatever opener won (and its
  published fd) with this thread's later `pread`. `open` failure (`-1`)
  semantics and the one-time racing-opener descriptor behavior are unchanged.
  No extra test was needed; `pagepool_suite_a`'s process-isolated
  `cross_thread` module exercises the race under TSan.

### 2. W83-F2 — central stack stale `next_batch` read vs reused block (fixed)

- **Root cause:** `Stack::pop` is a tagged Treiber stack (`central.rs`).
  A pop loads the head `i`, reads `Pool::next_batch(i)` from the block's
  `Link.next_batch` field, then CASes the head to the next node. The old
  comment said a stale read was safe because the pool zone is never
  unmapped/PROT_NONE'd and the tag fails the CAS. That is true for memory
  safety at the machine level, but not for the Rust/C++ data-race model: if
  another thread pops `i` first, hands the block to a user, and the user
  writes its first bytes (e.g. `api::zero_fill` or hashbrown `memcpy`), the
  stale pop's atomic `Relaxed` load of `Link.next_batch` (offset 8) races
  with the non-atomic user write to that same address. TSan reported this in
  `global_alloc` (3/5 runs before the fix, exit 66) with summaries pairing
  `central::Pool::next_batch`/`Stack::pop`/`central::pop`/`refill_block`
  against `api::zero_fill` or hashbrown `reserve_rehash`. `Stack::take_all`
  had the same stale-read exposure against concurrent pops of the node it
  was homing. The small tier's abandoned-run stack had already solved this
  shape with an external remover lock (`ab_pop`/`ab_take_all` in
  `small.rs`: "only a remover takes a run off ... Pushers stay lock-free").
- **Fix:** add a per-key `removers: AtomicU32` spin bit to `central::Head`
  (fits in the existing 64-byte aligned head, no extra cache line) and take
  it around only the removing `Stack::pop` (`central::pop`) and
  `Stack::take_all` (the CAS that detaches the chain in `central::take_all`)
  operations; release it immediately after, so the chain walk/homing still
  runs outside the bit. `Stack::push` stays lock-free (a pusher only writes
  its own unpublished node's header and publishes it with the existing
  `Release` CAS). With removers serialized, the current head's
  `Link.next_batch`/`n`/`zero` belong to a block that is still listed and
  cannot be popped/reused by another thread while read; once a remover
  returns a batch, no concurrent pop can read that block's header. Also
  strengthened `Stack::pop`'s success CAS ordering from `Acquire` to
  `AcqRel` (matching the release-sequence/head-publication protocol; push
  remains `Release`/`Relaxed`, pop head load `Acquire`, failure `Acquire`).
  Link reads/writes stay `Relaxed` where they were already ordered by the
  head acquire/release or the remover lock. No TSan suppression or data
  layout/user ABI change was made; layout/ABI sizes, blocks, `zero_fill`, and
  shelf/carve semantics are unchanged.
- **Test coverage:** `global_alloc` (10 tests, global allocator over
  pagepool with threads, collections, zeroed blocks) exercises the central
  stacks heavily and was rerun 5 times under TSan; `loom_central` continues
  to model the pure tagged `Stack` (its synthetic `Nodes` are never
  freed/reused outside the stack, and `loom_abandoned` keeps its external
  remover lock). No new test file was added.

### W84 exact TSan validation (Docker `rust:1.96-bookworm`, Linux arm64)

Same wrapper recipe as W83 (`RUSTC_BOOTSTRAP=1`,
`RUSTFLAGS="--cfg pagepool_tsan -Zsanitizer=thread"`, `-Zbuild-std`,
disposable container, no host cargo state):

| Command | Result | Wall / test time |
|---|---|---|
| `scripts/pagepool-tsan.sh --docker --filter global_alloc` (5 consecutive runs) | **5/5 exit 0**, each `10 passed; 0 failed; 0 ignored`, 0 TSan warnings | 26–30 s wall each; 5.82–6.03 s test each |
| `scripts/pagepool-tsan.sh --docker --filter pagepool_suite_a` (5 consecutive runs) | **5/5 exit 0**, each `1 passed; 0 failed; 15 ignored` (15 process-isolated child modules run), 0 TSan warnings | 28–33 s wall each (one 63 s host/Docker network outlier); 8.46–8.69 s test each |
| `scripts/ci/concurrency-quality-gates.sh --lane pagepool-tsan --offline` | **exit 0**, 34 targets: 59 passed, 0 failed, 55 ignored (50 child tests run), 1 filtered; 0 TSan warnings | **126.02 s wall** (fresh container, cold build-std) |
| `scripts/ci/concurrency-quality-gates.sh --lane tsan --offline` | **exit 0**, `waiter --lib` 26 passed, 1 ignored | 25.08 s wall |
| `cargo test -p pagepool --lib --locked --offline -- --test-threads=1` | pre-existing macOS failure: 11 passed, 1 failed (`tests::pool_kernels`, `s.claimed == 0` assertion; same pre-W84 failure recorded in W73/W83) | 0.06 s test |
| `RUSTFLAGS="--cfg loom" cargo test -p pagepool --features global --test loom_central --test loom_abandoned --test loom_small --release --locked --offline -- --skip three_threads_pop_and_push_back` | **6 passed, 0 failed, 1 filtered** (2+2+2; no regression from central remover lock/orderings) | 8.61 s test total |
| `scripts/ci/concurrency-quality-gates.sh --lane shuttle --offline` | **6 passed, 0 failed** (claim/dead/r1/retag/shed/shelf) | 18 s wall class |
| `cargo fmt --check -p pagepool` | clean | — |
| `bash -n`, `/bin/bash -n`, `shellcheck` on `scripts/pagepool-tsan.sh` and `scripts/ci/concurrency-quality-gates.sh`; `actionlint .github/workflows/quality-gates.yml`; `cargo xtask check test-registry`; `python3 scripts/ci/check_doc_paths.py --root .` | all pass (doc-paths 0 missing; existing unused allowlist note only) | — |
| `scripts/pagepool-tsan.sh --help/--list-targets/--dry-run` (incl. `--include-known-findings` compat and `--filter`), `scripts/ci/concurrency-quality-gates.sh --self-test`, `--dry-run --lanes all --offline` | pass; `--list-targets` is 34 targets incl. `pagepool_suite_a` and `global_alloc`; wrapper `--include-known-findings` accepted as no-op; self-test validates 34-target wrapper list | — |

### Before/after exclusions and remaining skips

- **Before W84:** default `pagepool-tsan` set was 32 targets and excluded
  `pagepool_suite_a` (W83-F1) and `global_alloc` (W83-F2);
  `--include-known-findings` added those two; full lane 106 s with 48
  passed/40 ignored/1 filtered parent summaries (83 TSan executions).
- **After W84:** default set is all 34 non-loom/non-shuttle targets
  (including `pagepool_suite_a` and `global_alloc`); `--include-known-findings`
  remains accepted as a compatibility no-op; full lane 126 s with 59
  passed/55 ignored/1 filtered parent summaries (109 TSan executions).
- **Still skipped/excluded from the default TSan run:**
  `global_fit_tail::realloc_guard` (>120 s under TSan; `--skip realloc_guard`,
  other global_fit_tail test runs); `faults` (1 ignored), `frames` (1
  ignored), `global_fit_fence` (1 ignored), `spans::spans` (1 ignored), and
  `global_policy`'s child test (1 ignored; parent runs it) carry existing
  `cfg_attr(pagepool_tsan, ignore = "...")` minor-fault/SEGV/fork
  exclusions; `microbench`/`small_bench` are not built under
  `cfg(pagepool_tsan)` (mimalloc override vs TSan); `loom_*`/`shuttle_*`
  targets belong to their own lanes. Hosted x86_64 dispatch of the updated
  workflow (34-target pagepool TSan ~126 s locally) remains unvalidated until
  the next GitHub Actions dispatch.


## W89 pagepool small-tier Rust TLS exit fix (2026-12-22)

### Hosted finding and root cause

The hosted Ubuntu x86_64 quality-gates run `51079563893` failed the
`sanitizers` job in the `pagepool-tsan` lane. The failing command was
`cargo test -p pagepool --lib --features global` under TSan; `tests::pool_kernels`
panicked during thread exit with
`cannot access a Thread Local Storage value during or after destruction:
AccessError` (`std/src/thread/local.rs:428`), then
`thread panicked while processing panic. aborting` (SIGABRT). The path was
`small.rs::exit::at_exit -> super::abandon() -> crate::shelf::flush_shelf() ->
SHELF.with(...)`: W87 moved `Shelf` cleanup to its Rust TLS `Drop`, but the
small tier still used a `pthread_key_create` destructor for `abandon()` and
called `flush_shelf()` after glibc had already run `Shelf`'s TLS destructor on
Linux. The same ordering leaked runs on macOS (`--lib --features global`
failed `small_kernels` with `class 14 kept a run`), and
`global_alloc::allocation_after_the_exit_destructor` failed its abandoned-run
assertion because the pthread-key exit path ran after Rust TLS teardown.

### Fix

- Removed the `small.rs` `exit` pthread-key module and `exit::arm` (three
  unsafe blocks). `start()` now arms a Rust TLS `HEAP_EXIT: HeapExit`, whose
  `Drop` calls `abandon(heap())`. `HEAP` itself stays a non-`Drop` TLS so a
  later pthread-key destructor can still allocate through the `DEAD` heap
  (`dead_alloc`) after Rust TLS teardown.
- `abandon(&Heap)` no longer calls `shelf::flush_shelf()`; `Shelf::drop`
  flushes the shelf and releases its stats slot independently, so heap and
  shelf teardown order no longer matters.
- Added the exiting path through `release(..., true)` / `give_run(..., true)`
  to `api::give_run_home_exiting`: it uses `stats::in_use_shared` and never
  touches the thread's shelf/stats slot (including the debug/dead-run branch,
  which revives dead runs, poisons in debug, and homes directly to central).
- `shelf.rs` now uses `try_with` fallbacks for `slot_index`, `pop_use`,
  `push_free`, `refill`, `flush_where`, and `mine`: a late allocation after
  `Shelf::drop` falls back to the central lists and the shared stats slot
  instead of panicking. This also removes the old `here()` raw-pointer unsafe
  block.
- Adjusted `global_alloc::allocation_after_the_exit_destructor` to allocate a
  fresh 512 B class and a 4 KiB big block in the late pthread-key destructor,
  exercising the dead-heap fresh path and the post-teardown shelf fallback.
- Unsafe ratchet refreshed for a real reduction: `crates/_support/pagepool`
  `unsafe_count` 307 -> 303 (three removed pthread-key unsafe blocks + the
  removed `here()` block); workspace total 16323 -> 16319.

### W89 validation (macOS arm64 host + Docker Linux arm64 TSan)

| Command | Result |
|---|---|
| `cargo test --locked --offline -p pagepool --lib -- --test-threads=1` | **12 passed, 0 failed** |
| `cargo test --locked --offline -p pagepool --lib --features global -- --test-threads=1` | **14 passed, 0 failed** (5 consecutive runs) |
| `cargo test --locked --offline -p pagepool --test pagepool_suite_a -- --test-threads=1` | **1 passed, 0 failed, 2 ignored** (process-isolated modules run) |
| `cargo test --locked --offline -p pagepool --features global --test global_alloc -- --test-threads=1` | **10 passed, 0 failed** |
| `cargo test --locked --offline -p pagepool --features global --test global_cap/global_policy/hatch/tenants_default` | **1/1/4/1 passed**, 0 failed (global_policy 1 ignored child) |
| `scripts/pagepool-tsan.sh --docker --filter lib` (Linux arm64 TSan) | **14 passed, 0 failed**, 0 TSan reports |
| `scripts/pagepool-tsan.sh --docker --filter lib,global_alloc` (Linux arm64 TSan) | **lib 14 passed; global_alloc 10 passed**, 0 TSan reports |
| `scripts/pagepool-tsan.sh --docker` full default 34-target lane | **exit 0**, 34 targets: 59 passed, 0 failed, 55 ignored (process-isolated child modules run), 0 TSan reports |
| `cargo clippy --locked --offline -p pagepool --no-deps --features global`; `cargo fmt -p pagepool -- --check`; `cargo metadata --locked --no-deps`; `cargo xtask check test-registry`; `python3 scripts/ci/security_ratchet.py --check/--self-test`; `python3 scripts/ci/check_doc_paths.py --root .`; `git diff --check` | all pass |

Note: on macOS `dead_runs_sweep` cannot run its purger-thread assertion
(`purger::spawn` is a no-op off Linux); that platform limitation predates W89
and the target runs in the Linux Docker TSan lane.
