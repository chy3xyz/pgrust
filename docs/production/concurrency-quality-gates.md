# Concurrency quality gates (loom / shuttle / Miri / sanitizers)

Status: W69 Phase 3 wiring, W71 finding fixes, W72 wiring update, W73
`shuttle_r1` fix/promotion, and W79 loom static-cone unblock / lane
promotion (2026-12-22).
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
the gate (see the W79 section below; `Cargo.lock` unchanged).
The hosted workflow `.github/workflows/quality-gates.yml` was green in the
W69 hosted run `51038179057` with the original lanes; the W72-extended
Miri/ASan lanes, W73 six-model shuttle lane, and W79 104-test loom lane have
**not yet been dispatched** on GitHub Actions. Hosted x86_64 timings, runner
limits, and image pulls for the extended lanes remain unvalidated until the
next dispatch.

- Entry point: `scripts/ci/concurrency-quality-gates.sh` (`--help`, `--list`,
  `--lanes <csv>`, `--lane <name>`, `--dry-run`, `--offline`, `--self-test`);
  also exposed locally as `scripts/ci/verify-all.sh --lane concurrency-models`
  (loom + shuttle only; not added to `nightly.yml` or its mirror list).
- Hosted workflow: `.github/workflows/quality-gates.yml` (weekly Monday 05:23
  UTC + `workflow_dispatch`, Ubuntu 24.04, pinned 1.96.0 and pinned
  `nightly-2026-12-21` for Miri, Docker for sanitizers).
- Validation performed locally: `/bin/bash -n` (stock macOS bash 3.2.57),
  `shellcheck` 0.12.0, `scripts/ci/verify-all.sh --lane script-lint`,
  `scripts/ci/verify-all.sh --lane doc-paths`, and actual lane executions
  below.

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
| Page-pool TSan | `cfg(pagepool_tsan)` hooks exist in `crates/_support/pagepool` | None | `scripts/pagepool-tsan.sh` is still absent (documented in `verification-gaps.md`); a follow-up can wrap the validated TSan recipe with `--cfg pagepool_tsan` |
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
   timeout/budget for `three_threads_pop_and_push_back` and `loom_runs`; add
   a TSan wrapper for pagepool (the missing `scripts/pagepool-tsan.sh` path is
   referenced by the crate). The `waiter` ASan 40-byte leak was a test-only
   leak fixed by W71; `waiter` is now wired into the `asan` lane.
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
