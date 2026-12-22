# Concurrency quality gates (loom / shuttle / Miri / sanitizers)

Status: W69 Phase 3 wiring and local feasibility evidence (2026-12-22).
Local evidence was collected on this checkout with:

- host: macOS arm64, Rust 1.96.0 (pinned) for loom/shuttle, and a temporary
  `RUSTUP_HOME` containing `nightly-2026-12-21` (rustc 1.103.0-nightly
  `47a8f579a`, 2026-12-20) with `miri` + `rust-src` for Miri;
- Linux container: Docker `rust:1.96-bookworm` (Linux arm64 on this host;
  `rust-toolchain.toml` auto-installs pinned 1.96.0 inside the container) for
  ASan/TSan probes.

No Rust source, `Cargo.toml`, `Cargo.lock`, or expected test output was
modified. The hosted workflow `.github/workflows/quality-gates.yml` has
**not yet been executed on GitHub Actions**; Linux x86_64 hosted runs,
runner limits, and image pulls remain unvalidated until the first run.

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

### `loom` gate — 41 passed, 0 failed

```sh
RUSTFLAGS="--cfg loom" cargo test -p waiter --test loom --release --locked --offline
RUSTFLAGS="--cfg loom" cargo test -p waiter --test loom_litmus --release --locked --offline
RUSTFLAGS="--cfg loom" cargo test -p fdnb --test loom --release --locked --offline
RUSTFLAGS="--cfg loom" cargo test -p pgrc_marks --test loom --release --locked --offline
RUSTFLAGS="--cfg loom" cargo test -p pagepool --features global \
  --test loom_central --test loom_abandoned --test loom_small \
  --release --locked --offline -- --skip three_threads_pop_and_push_back
```

| Target | Result | Test time | Notes |
|---|---|---|---|
| `waiter --test loom` | **25 passed, 0 failed** | 0.35–0.38 s | park/unpark, handle reuse/stale, poison, latch Dekker mirror, pg_sema, flushpipe, ticket, uring wait |
| `waiter --test loom_litmus` | **1 passed, 0 failed** | 0.00 s | documents loom 0.7 SC store-buffer allowance |
| `fdnb --test loom` | **2 passed, 0 failed** | 0.50–0.60 s | duplex capped flush / readiness wake |
| `pgrc_marks --test loom` | **7 passed, 0 failed** | 0.46–0.49 s | single owner, writer vs refresh, stale handle, overflow, seeded missing mark |
| `pagepool --features global` fast loom subset | **6 passed, 0 failed** | 8.4 s total | `loom_abandoned` 2 (0.02 s), `loom_central` 2 (8.32 s; slow test skipped), `loom_small` 2 (0.04 s) |

Combined `--lanes loom,shuttle,miri --offline` run on macOS arm64 after
compilation: **30 s**, exit 0.

Excluded/blocked loom targets (not in the gate):

| Target | Observed status under `RUSTFLAGS="--cfg loom"` |
|---|---|
| `latch --test loom` | **Compile failure, exit 101**: `error[E0015]: cannot call non-const associated function pgsync::Mutex::<...>::new in statics` in `crates/_support/memledger/src/resident.rs:55,70`, `value.rs:410,614`, `lib.rs:327` (5 errors). `latch` depends on `memledger`; its direct model is a tracked gap (waiter's latch-mirror models still run). |
| `pg_barrier --test loom` | **Compile failure, exit 101**: same `memledger` E0015 static `pgsync::Mutex::new` errors. |
| `pgrc_read --test loom` | **Compile failure, exit 101**: same `memledger` E0015 errors. |
| `runtime --test loom` | **Compile failure, exit 101** (with `PGRUST_FORCE_NO_RE2=1` to pass the local missing-libre2 build script): same `memledger` E0015 errors. |
| `pgrc_write --test loom` | Header (`crates/backend/access/pgrcolumnar/pgrc_write/tests/loom.rs`) documents a tree-wide block: `--cfg loom` reaches `pgstat` statics (E0015/E0599) through the columnar dep cone. Local probe first panicked at `crates/backend/utils/adt/regexp_alt/build.rs:82` (`libre2 not found`; host lacks libre2, `PGRUST_FORCE_NO_RE2=1` is the documented override). Not wired. |
| `pagepool --test loom_central three_threads_pop_and_push_back` | **Too slow**: still running after 60 s, killed after 30 min. Excluded; the filter `--skip three_threads_pop_and_push_back` keeps the two fast central tests. |
| `pagepool --test loom_runs` (`cross_class_takes_and_frees`) | **Too slow**: still running after 120 s, killed. Excluded from gate. |

### `shuttle` gate — 5 passed, 0 failed; `shuttle-r1` known failure

```sh
RUSTFLAGS="--cfg shuttle" cargo test -p pagepool \
  --test shuttle_claim --test shuttle_dead --test shuttle_retag \
  --test shuttle_shed --test shuttle_shelf --release --locked --offline
```

| Target | Result | Test time | Notes |
|---|---|---|---|
| `shuttle_claim` | **1 passed** | 0.01 s | default `SHUTTLE_ITERS=2000` |
| `shuttle_dead` | **1 passed** | 1.86–1.92 s | check_random + check_pct |
| `shuttle_retag` | **1 passed** | 5.72–5.78 s | check_random + check_pct |
| `shuttle_shed` | **1 passed** | 2.33–2.35 s | check_pct |
| `shuttle_shelf` | **1 passed** | 1.73 s | check_random + check_pct |

Combined shuttle run (warm compile) took **13 s**, exit 0.

**Known failing finding: `shuttle_r1`** (not in the gate; runnable with
`--lane shuttle-r1`, expected non-zero):

```sh
RUSTFLAGS="--cfg shuttle" cargo test -p pagepool --test shuttle_r1 --release --locked --offline
```

Result: **FAILED, exit 101** in 0.00 s at default iterations with pinned
Rust 1.96.0 on this host:

```text
test r1_ask_races_the_purgers_pass ... FAILED
thread 'r1_ask_races_the_purgers_pass' panicked at crates/_support/pagepool/tests/shuttle_r1.rs:55:9:
R1's ask was served by a plain purge, not return_warm_now
```

Shuttle serializes a failing schedule and prints a replay string. This is a
deterministic failure of the model/implementation assertion at
`crates/_support/pagepool/tests/shuttle_r1.rs`, recorded as a finding; it is
not silently excluded from the inventory (the script exposes the `shuttle-r1`
reproducer lane and `--list` documents it).

### `miri` gate — 16 passed, 0 failed

Toolchain: `nightly-2026-12-21` with `miri` + `rust-src` (installed locally
only into a temporary `RUSTUP_HOME`; no host package installs).

```sh
cargo +nightly-2026-12-21 miri test -p types_error -p pg_errno --lib --locked --offline
```

| Package | Result | Test time |
|---|---|---|
| `types_error --lib` | **15 passed, 0 failed** | 5.30 s |
| `pg_errno --lib` | **1 passed, 0 failed** | 0.15 s |

Combined command elapsed **14 s** with warm Miri cache (including compile);
the full `loom,shuttle,miri` script run was 30 s.

Miri findings/blockers outside the passing set:

- **`pg_qsort --lib` fails Miri (exit 1)**: `tests::sorts_correctly` reports
  `Undefined Behavior: in-bounds pointer arithmetic failed: attempting to
  offset pointer by 8 bytes, but got 0x4[noalloc] which is a dangling pointer
  (it has no provenance)` at `crates/_support/pg_qsort/src/lib.rs:155:30`
  (`a.add(1)` in `qsort_rec` for an empty input). This is a tracked UB fix
  needed before `pg_qsort` can be added to Miri; the `asan` lane exercises
  its tests under ASan meanwhile.
- **`secure_zero --lib` fails Miri (exit 1)**: `tests::not_elided_when_result_unused`
  reports Stacked Borrows UB at `crates/_support/secure_zero/src/lib.rs:98:30`
  (reads through `secret.as_ptr()` after `secure_zero(&mut secret)`
  invalidated the pointer tag). Excluded from the passing lane.
- `mempolicy --lib` (186 unit tests) did not complete within a 120 s local
  probe cap; not wired in this pass.
- `stack_depth_core`'s tests are gated `not(miri)` in source
  (`crates/backend/utils/misc/stack_depth_core/src/lib.rs`), so it provides
  no Miri coverage.
- Larger FFI/allocator/mmap crates (`latch`, `mcx`, `pagepool`, backend
  static-heavy crates) were not added; direct loom probes already show the
  `memledger` static cone is incompatible with `--cfg loom`, and full
  workspace Miri remains a tracked gap.

### `asan` gate — 5 passed, 0 failed (Docker Linux arm64)

```sh
# via scripts/ci/concurrency-quality-gates.sh --lanes asan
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
| `pg_qsort --lib` under ASan | **5 passed, 0 failed** | 0.04 s | ~23 s (fresh container, includes rust-src/crate downloads + build-std) |
| `waiter --lib` under ASan (probe only) | **leak failure, exit 1**: `AddressSanitizer: 40 byte(s) leaked in 1 allocation(s)` in LeakSanitizer at process exit | tests themselves pass | ~25 s |

`waiter` under ASan is not wired because LeakSanitizer reports a 40-byte
one-allocation leak; it would need `ASAN_OPTIONS=detect_leaks=0` or a code
fix. `pg_qsort` passed with leak detection enabled.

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
| `waiter` (park/unpark, latch Dekker mirror, flushpipe, pg_sema, io tokens) | loom 25 + loom_litmus 1 | `loom`: 26 passed; `tsan`: 26 passed / 1 ignored | No Miri; no ASan (40-byte leak); no `latch` direct model |
| `latch` direct lost-wakeup model | `crates/backend/storage/ipc/latch/tests/loom.rs` | None (compile blocked by `memledger` E0015) | Fix `memledger` under `--cfg loom` or a pgsync static shim; waiter's latch-mirror models cover protocol shape |
| `pg_barrier` phase protocol | `crates/backend/storage/ipc/pg_barrier/tests/loom.rs` | None (compile blocked by `memledger` E0015) | Same static blocker |
| `fdnb` duplex protocol | `crates/backend/libpq/fdnb/tests/loom.rs` | `loom`: 2 passed | Mirror dialect; no real syscalls |
| `pgrc_marks` | `crates/backend/access/pgrcolumnar/pgrc_marks/tests/loom.rs` | `loom`: 7 passed | No sanitizer/Miri |
| `pgrc_read` | `crates/backend/access/pgrcolumnar/pgrc_read/tests/loom.rs` | None (compile blocked by `memledger` E0015) | Same static blocker |
| `pgrc_write` | `crates/backend/access/pgrcolumnar/pgrc_write/tests/loom.rs` | None (documented pgstat static block; local libre2 build-script panic) | Fix pgstat static cone + provide libre2 or `PGRUST_FORCE_NO_RE2=1` in CI |
| `runtime` scheduler/ledger models | `crates/backend/executor/runtime/tests/loom.rs` | None (compile blocked by `memledger` E0015 with `--cfg loom`) | Fix static cone; then select the fast preemption-bound models |
| `pagepool` loom | `loom_central`, `loom_abandoned`, `loom_small`, `loom_runs` | Fast subset: 6 passed (`loom_abandoned` 2, `loom_central` 2, `loom_small` 2) | `three_threads_pop_and_push_back` (>30 min locally) and `loom_runs` (>120 s) excluded; not wired to a timeout gate |
| `pagepool` shuttle | `shuttle_claim`, `shuttle_dead`, `shuttle_retag`, `shuttle_shed`, `shuttle_shelf`, `shuttle_r1` | 5 passing models | `shuttle_r1` deterministic failure finding; model needs owner triage |
| `types_error` | unit tests | `miri`: 15 passed | No loom/sanitizer needed; pure logic |
| `pg_errno` | unit test | `miri`: 1 passed (Miri covers the errno FFI shim) | No sanitizer lane |
| `pg_qsort` | unit tests | `asan`: 5 passed | Miri finds empty-slice pointer UB at `lib.rs:155`; fix before adding Miri |
| `secure_zero` | unit tests | None | Miri finds Stacked Borrows UB in test at `lib.rs:98`; test/fix needed |
| Page-pool TSan | `cfg(pagepool_tsan)` hooks exist in `crates/_support/pagepool` | None | `scripts/pagepool-tsan.sh` is still absent (documented in `verification-gaps.md`); a follow-up can wrap the validated TSan recipe with `--cfg pagepool_tsan` |
| Everything else (full workspace) | dozens of additional loom/shuttle/FFI paths | None | Full 943-crate workspace tests/sanitizers/Miri remain unwired |

## Known gaps / recommended follow-ups

1. **Fix or triage `shuttle_r1`** (`crates/_support/pagepool/tests/shuttle_r1.rs`):
   deterministic model failure at line 55; decide whether the assertion/model
   or `return_warm`/`serve_ask` implementation is wrong. Keep it out of the
   passing gate until then, but keep the reproducer lane.
2. **Unblock loom compilation for `memledger`/`pgstat` static `pgsync::Mutex`**:
   replace static `Mutex::new` sites with const/`process_global!`-style
   initialization so `latch`, `pg_barrier`, `pgrc_read`, `runtime`, and
   `pgrc_write` loom models can compile under `--cfg loom`. `pgrc_write` also
   needs libre2 (or `PGRUST_FORCE_NO_RE2=1`) on Linux/macOS CI hosts.
3. **Triage Miri findings:** `pg_qsort` `qsort_rec` empty-slice pointer
   arithmetic UB (`crates/_support/pg_qsort/src/lib.rs:155`) and
   `secure_zero` test Stacked Borrows UB (`crates/_support/secure_zero/src/lib.rs:98`).
   Once fixed, add both packages to the `miri` lane.
4. **Page-pool coverage:** gate the fast loom subset (done); decide on
   timeout/budget for `three_threads_pop_and_push_back` and `loom_runs`; add
   a TSan wrapper for pagepool (the missing `scripts/pagepool-tsan.sh` path is
   referenced by the crate); investigate the 40-byte LeakSanitizer report
   under `waiter` ASan.
5. **UBSan:** no Rust UBSan is available on pinned 1.96.0. If C/FFI sanitizer
   coverage is needed, add a separate C-instrumented build lane
   (`CC=clang CFLAGS=-fsanitize=undefined,address`) rather than claiming Rust
   UBSan.
6. **Hosted execution:** run `.github/workflows/quality-gates.yml` via
   `workflow_dispatch` on Ubuntu 24.04 x86_64 and record the run on the
   workflow/docs; local evidence is macOS arm64 host + Linux arm64 Docker only.
