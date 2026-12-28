# CI verification matrix and sanitizer/drill tooling (W204)

Status: **code-completed and locally validated only**. GitHub Actions execution
is still unavailable (hosted Actions disabled, HTTP 422; owner blocked), so no
hosted run pass/fail artifact exists for these lanes and none is claimed.
Every new script/workflow addition below was validated with offline tests,
dry-runs/plans, `bash -n`/`shellcheck`/`py_compile`, workflow YAML parsing,
and local `actionlint`; the new full-workspace cargo lane was **not** compiled
locally (the workspace is huge), and sanitizer/Miri live runs were not
re-executed as part of this wiring batch. See
`docs/production/verification-gaps.md` and the local evidence directory
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w204-ci-matrix/`.

## Entry point and lanes

`scripts/ci/verify-all.sh` gains two gated lanes (not executed by the quick
`script-dry-runs` lane):

| Lane | Command | Notes |
|---|---|---|
| `workspace-tests-full` | `scripts/ci/verify-all.sh --lane workspace-tests-full` | `workspace-tests-full.sh --check` then sharded cargo check/test; env `PGRUST_WORKSPACE_FULL_KIND=check\|test`, `PGRUST_WORKSPACE_FULL_SHARD=N/M`, `PGRUST_WORKSPACE_FULL_TIMEOUT=SECS` |
| `sanitizers` | `scripts/ci/verify-all.sh --lane sanitizers` | `sanitizers.sh --check` then lanes from `PGRUST_SANITIZER_LANES` (default `asan,tsan,pagepool-tsan`); Docker required; Miri available via `--lanes miri` |

`--lane crash-simulator` and `--lane fuzzgen` remain offline-only gates
(`crash-simulator` standalone tests + profile CLI; `fuzzgen` tests + offline
`sitediff smoke --dry-run`) and are also wired in `.github/workflows/nightly.yml`.
Live modes are explicit fail-closed GAPs (see below).

## Full-workspace lane

`scripts/ci/workspace-tests-full.sh`:

- Deterministic package enumeration from `cargo metadata --no-deps --offline
  --format-version 1` (or `--metadata-file` fixture for offline tests), sorted
  package names, round-robin assignment to shards (`--shard N/M`), and
  `fuzzgen` is always excluded (broad compile gate from `AGENTS.md`:
  `cargo check --workspace --exclude fuzzgen --all-targets --locked`).
- `--kind check` (default) runs `cargo check -p ... --all-targets --locked`;
  `--kind test` runs `cargo test -p ... --locked`; optional `--offline`,
  `--jobs N`, and per-invocation `--timeout SECONDS` (default 7200; portable
  timeout/gtimeout or bash watchdog; exit 124 on expiry).
- `--plan`/`--dry-run` print the resolved packages and exact cargo argv without
  compiling; `--check` validates metadata/shard bounds/driver files offline.
- Nightly workflow job `workspace-tests-full` uses an 8-shard matrix
  (`shard: [1..8]`, `fail-fast: false`), pinned Rust `1.96.0` via
  `dtolnay/rust-toolchain@1.96.0`, `Swatinem/rust-cache@v2`, system OpenSSL
  headers, and `--kind check --shard "${{ matrix.shard }}/8" --timeout 7200`.
- Offline tests: `scripts/ci/test_workspace_tests_full.sh` (fixture metadata,
  sharding union/order, argv, validation errors, fake-cargo success and timeout
  paths), wired into `verify-all.sh --lane script-dry-runs`.
- Not run locally: the real full-workspace compile/test (documented gap; the
  script's real metadata enumeration is exercised by `--check`/`--plan`).

## Sanitizer matrix

`scripts/ci/sanitizers.sh` wraps existing validated lanes with a single
`--lanes`/`--plan`/`--check` interface:

| Lane | Behavior | Status |
|---|---|---|
| `asan` | `concurrency-quality-gates.sh --lanes asan` in digest-pinned `rust@sha256:a339...` Docker container (pg_qsort 6 + waiter 26 pass/1 ignored) | executable; needs Docker |
| `tsan` | `concurrency-quality-gates.sh --lanes tsan` in digest-pinned Docker (waiter 26 pass/1 ignored) | executable; needs Docker |
| `pagepool-tsan` | `scripts/pagepool-tsan.sh --docker` (34 default pagepool targets, `cfg(pagepool_tsan)`, TSan) | executable; needs Docker |
| `miri` | `concurrency-quality-gates.sh --lanes miri` on pinned `nightly-2026-12-21` with `miri` + `rust-src` (27 tests) | executable; needs pinned nightly |
| `ubsan` | explicit GAP (exit 78): rustc 1.96.0 rejects `-Zsanitizer=undefined` | never PASS |
| full workspace sanitizers | not wired (FFI/mmap/page-pool/Miri blocked crates) | documented GAP |

`--plan` prints availability (`READY`/explicit `SKIP` reason) and delegates
dry-run commands without running Docker/cargo tests. `--check` validates script
files + image digest pinning and reports READY/SKIP annotations without
claiming a pass. Execution fails closed (exit 78) when Docker or the pinned
nightly is missing; unpinned Docker image tags are rejected (exit 2).
Offline tests: `scripts/ci/test_sanitizers.sh` (stub docker/cargo, ubsan GAP,
missing-Docker fail-closed, digest validation), wired into `script-dry-runs`.

Workflow wiring:

- `.github/workflows/quality-gates.yml`: `miri` job installs pinned
  `nightly-2026-12-21` (`miri`+`rust-src`) and runs `sanitizers.sh --lanes miri`
  (60 min timeout); `sanitizers` job runs `sanitizers.sh --lanes
  asan,tsan,pagepool-tsan` with digest-pinned `PGRUST_SANITIZER_DOCKER_IMAGE`
  (45 min timeout).
- `.github/workflows/nightly.yml`: `sanitizers` job (60 min timeout) runs the
  same offline `--check` then `asan,tsan,pagepool-tsan` in digest-pinned Docker;
  Miri remains in the weekly `quality-gates.yml` job.

## Crash-simulator / fuzzgen live modes

`scripts/ci/live-crash-fuzz-modes.sh` is an offline scaffold that maps the
offline gates and asserts explicit live-mode gaps:

- Offline gates (also in `.github/workflows/nightly.yml` jobs
  `crash-simulator` and `fuzzgen`): `verify-all.sh --lane crash-simulator`
  (`cargo test --locked` in `crash-simulator/` + `simharness validate-profile
  profiles/default.json`) and `--lane fuzzgen` (`cargo test -p fuzzgen --locked`
  + `sitediff smoke --dry-run` offline fixture).
- Live crash-simulator campaign needs a running pgrust DUT; no live
  orchestration script exists. Live fuzzgen sitediff needs two live servers and
  `scripts/sitediff-cell.sh` (absent). `--live crash-simulator` and `--live
  fuzzgen` exit 78 with explicit GAP messages; `--plan`/`--check` only report
  them, never fake PASS.
- Nightly job `crash-fuzz-live-gap` runs `--check`/`--plan`, asserts both live
  commands exit 78, and publishes a known-gap warning.
- Offline tests: `scripts/ci/test_live_crash_fuzz_wiring.sh` (scaffold behavior,
  verify-all lanes, nightly wiring, documented gaps), wired into
  `script-dry-runs`.

## Platform x mode drill matrix

`scripts/ci/live-drill-matrix.sh` defines a code-resident matrix over platforms
`linux/amd64` and `linux/arm64` and modes `build`, `smoke`, `sql`, `isolation`,
`upgrade`, `backup`, `benchmark`, `soak`, `observability`:

| Mode | Driver / status |
|---|---|
| `build`, `smoke`, `sql`, `isolation` | delegates `scripts/ci/linux-full-regress.sh --platform ...` (digest-pinned build/postgres images) |
| `benchmark` | delegates `scripts/bench/bench_gate.sh` (requires `--artifacts-dir`; platform via `DOCKER_DEFAULT_PLATFORM`) |
| `observability` | delegates `deploy/monitoring/live_observability_drill.sh` (requires `--artifacts-dir`; platform via `DOCKER_DEFAULT_PLATFORM`) |
| `upgrade` | explicit fail-closed GAP (exit 78): scripts exist (`scripts/ops/preflight_upgrade.sh`, `scripts/ops/logical_upgrade.sh`, `scripts/ops/native_pg_migrate.sh`) but need explicit prior/native artifacts and inputs |
| `backup` | explicit fail-closed GAP (exit 78): scripts exist (`scripts/ops/backup_logical.sh`, `scripts/ops/restore_drill.sh`, `scripts/ops/backup_cadence.sh`) but need PG18 tools/artifact/target inputs |
| `soak` | explicit fail-closed GAP (exit 78): `scripts/soak/linux_container_soak.sh` exists and `soak-ci.yml` runs a bounded Docker soak, but no matrix container wrapper here |

`--check` validates definitions/driver scripts and prints SUPPORTED/GAP status;
`--plan` prints the matrix and planned commands; `--dry-run` invokes each
mode's real offline dry-run (linux-full-regress/bench/soak/observability) and
prints explicit GAP lines for upgrade/backup, invoking no Docker. Live execution
of gap modes or benchmark/observability without `--artifacts-dir` exits 78
before Docker. Offline tests: `scripts/ci/test_live_drill_matrix.sh` (plan/argv
for both platforms, dry-run delegation, fake-Docker untouched, gap refusals),
wired into `script-dry-runs`.

Workflow wiring: `.github/workflows/nightly.yml` adds
`live-drill-matrix-plan` (offline check/plan/dry-run for both platforms) and
`.github/workflows/experimental-live-drills.yml` adds `full-matrix-plan`
(offline on schedule/dispatch) plus opt-in `full-matrix` (`workflow_dispatch`
input `full_matrix`, matrix `linux/amd64`+`linux/arm64`, build/smoke/sql/
isolation, 240 min timeout, digest-pinned images). Hosted dispatch is pending.

## Workflow drift/guard tests

`scripts/ci/test_workflow_matrix.py` (unittest, stdlib + ruby/PyYAML YAML parse;
run from `verify-all.sh --lane script-lint` and locally) verifies:

- all `.github/workflows/*.yml` parse and have jobs;
- pinned toolchains (`rust-toolchain.toml` 1.96.0; `dtolnay/rust-toolchain@1.96.0`
  except pinned wasm nightly; Miri `nightly-2026-12-21`; no floating
  `rustup install stable/beta/nightly`);
- digest-pinned image constants in `linux-full-regress.sh`, `sanitizers.sh`,
  `bench_gate.sh`; new W204 jobs use digest env values; new jobs contain no
  unpinned `postgres:18`/`rust:1.96-bookworm`; any bare `postgres:18` outside
  the explicit legacy workflow allowlist fails;
- required jobs/lanes exist (nightly sharded `workspace-tests-full`,
  `sanitizers`, `crash-fuzz-live-gap`, `live-drill-matrix-plan`; quality-gates
  miri/sanitizers; experimental `full-matrix`/`full-matrix-plan`; verify-all
  lanes and docs);
- actionlint is run when a local `actionlint` binary exists, otherwise the
  test skips with an explicit message (YAML parse still enforced).

## Local validation commands

```bash
scripts/ci/verify-all.sh --lane script-lint
scripts/ci/verify-all.sh --lane script-dry-runs
scripts/ci/verify-all.sh --lane doc-paths
scripts/ci/verify-all.sh --lane security-ratchet
bash scripts/ci/test_workspace_tests_full.sh
bash scripts/ci/test_sanitizers.sh
bash scripts/ci/test_live_drill_matrix.sh
bash scripts/ci/test_live_crash_fuzz_wiring.sh
python3 scripts/ci/test_workflow_matrix.py
actionlint .github/workflows/*.yml
```

Remaining gaps: hosted Actions execution (all new jobs pending, Actions
disabled HTTP 422); real full-workspace compile/test and sanitizer/Miri runs in
this batch; live drill matrix upgrade/backup/soak orchestration; live
crash-simulator/fuzzgen modes (DUT/`scripts/sitediff-cell.sh` missing); UBSan
(unsupported by pinned rustc 1.96.0); full workspace sanitizer/Miri coverage.
