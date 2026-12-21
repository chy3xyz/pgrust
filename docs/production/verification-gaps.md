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
  are still not wired.
- W18 update: the conventional top-level `scripts/check.sh` entry point is
  restored as a thin bash 3.2-safe shim over `scripts/ci/verify-all.sh`
  (delegating `--help`, `--list`, and `--lane <name>`; no duplicate lane
  logic). A new `doc-paths` lane runs
  `python3 scripts/ci/check_doc_paths.py --root .` to gate repo-relative
  markdown path citations; intentional documented-absent and pre-existing
  stale references are tracked with reasons in
  `scripts/ci/doc_path_allowlist.txt`. See §(d).
- All counts below were collected from this checkout with read-only shell
  commands; no Rust workspace build or proof suite was run while writing this
  inventory.

## Quick status

| Asset | Runnable in this checkout? | Nightly status |
|---|---|---|
| `proofs/SUITE.tsv` structural lint | Yes — `python3 proofs/lint-suite-rows.py` passes (3,379 rows, 0 advisories/violations) | Gate: `proofs-manifest` |
| `proofs/check-ledger-completeness.py` | Yes, but **fails** (`rc=1`: 211 duplicate ledger oids, 44 unexplained extras) | Known-gap probe: reported as `::warning::`, not green |
| `proofs/utf8` Kani harness `islegal_len1` | Needs Kani 0.67.0 + C toolchain; documented in `proofs/README.md` | Gate: `proofs-smoke` (installs pinned Kani 0.67.0, one harness only) |
| Full `proofs/run-suite.sh` tiers | Needs Kani and the mandatory serial 6 GiB protocol; known solve time alone is hours | **Not wired** (see §c) |
| `crash-simulator/` standalone workspace | Yes — own Cargo workspace with `cargo test --locked` + `simharness` profile CLI; live-server modes need a DUT | Gate: `crash-simulator` (offline modes only) |
| `crates/bin/fuzzgen/` | Yes — `cargo test -p fuzzgen --locked` and offline `sitediff smoke --dry-run`; live modes need servers | Gate: `fuzzgen` (offline modes only) |
| `regress/isolation-overlay/` | **No** — specs/expected/schedule data only, no executable driver in this checkout | Explicit GAP: lane exits 78; workflow annotates a warning |
| Existing workspace PR lanes | `xtask` hygiene and the 8-crate `ci.yml` test subset | Re-run nightly; full workspace tests/sanitizers **not wired** |
| Operational scripts (`scripts/ops`, `scripts/replication`, `scripts/soak`, `scripts/bench`, `scripts/release`, `deploy/**`) | Static lint + offline help/dry-run/plan smoke only; live modes need PostgreSQL 18 / pgrust servers | Gate: `script-lint` + `script-dry-runs` in nightly `script-gates` (no server) |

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
| `scripts/pagepool-tsan.sh` | 2 occurrences in 2 files | `crates/_support/pagepool/Cargo.toml`; `crates/_support/pagepool/src/global.rs` |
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
| "3,189 rows = every SQL-callable internal builtin ... completeness-audited in `LEDGER-AUDIT-2026-07-28.md`" (line 19) | 3,400 data rows; **3,189 unique oids**; 211 duplicate oid rows. `LEDGER-AUDIT-2026-07-28.md` is absent. |
| "1,086 functions proved" (line 23) | **1,397** rows with status prefix `proved`. |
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

`python3 proofs/check-ledger-completeness.py` currently exits 1:

- catalog rows in `canonical.rs`: 3,058; ledger rows 3,400 (3,189 unique
  oids); fmgr-registered catalog oids: 217; catalog oids with no
  `FmgrBuiltin` registration: 2,841; ledger extras explained by the audit
  doc: 87;
- FAIL: 211 duplicate ledger oids (first: 3210, 3214, 3215, ...) and 44
  ledger oids not in the catalog and not explained (first: 2770, 2771, ...).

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
The full 943-member workspace test suite is not run (build cost/time);
`scripts/pagepool-tsan.sh` and other sanitizer wrappers referenced by code
are absent, so no sanitizer gate is wired.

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
  `scripts/replication/*.sh`; `scripts/soak/connection_soak.sh --dry-run`;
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

Remaining gaps (unchanged): the operational scripts' real execution paths are
not exercised in CI. In particular `scripts/ops` backup/restore/PITR/logical
upgrade `--dry-run` validates a live source connection and PostgreSQL 18
client tools, and the replication drills, soak/bench run modes, healthcheck,
and supervisor run mode need live PostgreSQL 18 or pgrust servers. A
`native-pg18-drills` job using a `postgres:18` service/container was
deliberately not added yet because it needs a matching PostgreSQL 18 client
toolchain on the runner or in-container orchestration and could not be
validated end-to-end in this branch. Live pgrust drills remain unwired.

## (e) Recommended next steps (ordered by production impact)

1. **P0 — repair the proof ledger/audit and make it gating.** Reconcile the
   211 duplicate ledger oids and 44 unexplained oids in
   `USER_FACING_FUNCTIONS.tsv` (or update the generated catalog/checker if it
   is stale), restore or remove `proofs/LEDGER-AUDIT-2026-07-28.md` and the
   other absent proof-audit docs, then promote `--lane proofs-ledger` to a
   blocking nightly gate. Decide and document the 18.3 vs 18.6 target.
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
   wrappers (`scripts/pagepool-tsan.sh`, etc.) with explicit timeouts.
6. **P2 — clean up documentation/reference drift.** `scripts/check.sh` is
   restored as a shim over `scripts/ci/verify-all.sh` and the `doc-paths` lane
   now gates markdown path citations against `scripts/ci/doc_path_allowlist.txt`;
   keep shrinking that allowlist by resolving the remaining references to
   `docs/verification/`, `notes/`, `crates/context/`, stale design/code paths,
   missing `scripts/gravity-*` and other verification helpers, and the stale
   `scripts/pg-reference/README.md` gitignore claim.
7. **P1 — wire live PostgreSQL 18 and live pgrust drills.** Add a scheduled
   `native-pg18-drills` job (official `postgres:18` service/container plus
   PostgreSQL 18 client tools) to exercise `scripts/ops` backup/restore/PITR
   and then wire live pgrust drills (replication, soak, bench, healthcheck,
   supervisor) against a built server. The W15 script gates only lint and
   dry-run smoke-test these tools today.
