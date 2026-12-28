# SQL regression divergence policy (W53)

Status: W53 deliverable (2026-12-22), updated by W208, W212, W216, W221 and W225 (2026-12-28).
This is the policy of record for the 13 remaining upstream PostgreSQL 18.6 SQL
regression failures on the Linux `fast-profile` + `main_main/full` build. It
formalizes the W41 triage and the W49 Linux result without changing any test
SQL, expected output, or Rust source. It is not a new live run and does not
claim production readiness. `v0.4-beta` remains not recommended for production
use. W208 records the owner dispositions in the machine-readable register
`scripts/regress/sql_divergence_register.json` and enforces the hunk-level
semantic gate by default in `scripts/ci/linux-full-regress.sh`.

Evidence base (all local Docker Linux aarch64 unless noted):

- [`sql-regression-triage.md`](sql-regression-triage.md) — W41 per-test triage
  and recommended dispositions.
- [`sql-regression-linux-full-results.md`](sql-regression-linux-full-results.md)
  — W49 live Linux full-feature run: **112 unique tests, 99 PASS / 13 FAIL, 0
  skipped**.
- [`sql-regression-expanded-results.md`](sql-regression-expanded-results.md) —
  W35 expanded 112-test selection and the macOS plain-build history (98 PASS /
  14 FAIL after W37–W40, including `euc_kr`).
- [`full-feature-build-results.md`](full-feature-build-results.md) — W48
  `main_main/full` build, feature/share comparison, and
  `PGRUST_TEST_MODULES=1` test-module check.
- [`isolation-linux-results.md`](isolation-linux-results.md) — W50 isolation
  results: 510/510 full schedule on the full + test-module build, 16/16
  explicit `pgrc-*` selection.
- [`linux-build-live-results.md`](linux-build-live-results.md) — W42 plain
  fast-profile Linux build and live smoke.
- [`../conformance/tie-ordering.md`](../conformance/tie-ordering.md) — ratified
  tie-ordering conformance baseline (within-tie-group order and results without
  `ORDER BY` are not guaranteed surfaces).
- [`../design/carve-ratifications.md`](../design/carve-ratifications.md) —
  ratified product carves; none of the 13 items is currently a ratified carve.
- [`json-sysviews-fixes.md`](json-sysviews-fixes.md) — W40 `sysviews`
  `Caller tuples` root-cause investigation.

No expected-output file or test SQL was modified to produce this policy, and
none may be modified to hide a diff under this policy.

## Decision-status legend

| Status | Meaning in this document |
|---|---|
| **Accepted baseline policy** | Supported by an already-ratified conformance rule (for example the tie-ordering baseline) and used as the CI baseline; the narrow per-test divergence-register/CI-allowlist row still needs maintainer countersign under the swarm operating rule "record accepted divergence with owner sign-off." |
| **Proposed — needs maintainer ratification** | Product/CI acceptance is recommended by W41/W53 but is **not** ratified yet. It must be countersigned by the maintainer, either as an entry in `docs/design/carve-ratifications.md` or in the accepted-divergence register referenced here, before it is treated as permanent product policy. |
| **Charter decision required — maintainer ruling** | An architectural choice that is not a small bug and is absent from `docs/design/carve-ratifications.md`. The owner must either ratify the architectural carve or charter a PostgreSQL-compatible implementation. |
| **Fix / follow-up** | A real planner/engine parity item that may be scheduled as follow-up work; it is not a SQL-result correctness bug where stated. |

The CI gate in `scripts/ci/linux-full-regress.sh` currently treats the 13 names
below as the **complete** known-divergence set. That test-level allowance is an
interim baseline under this policy, not authority to hide new failures; it
still fails on any unexpected failure, missing or conflicting test, timeout, or
new internal error marker. Tightening to tie-normalized/plan-aware comparison
requires the maintainer ratifications above.

## Baseline build profile and feature policy

### SQL regression reference profile: full features

The reference SQL regression profile on Linux is `fast-profile` with
`--features main_main/full` (built in `rust:1.96-bookworm`), run in
`postgres:18` with the official PostgreSQL 18.7 tools/headers pinned as
documented in [`sql-regression-linux-full-results.md`](sql-regression-linux-full-results.md).
It is **not** a `PGRUST_TEST_MODULES=1` product binary.

- `main_main/full` enables `cjk-encodings`, `pagepool-global`, `pgcrypto`,
  `parquet-codecs`, `snowball-languages`, `contrib` (46 seams features), and
  `vendored-openssl`; `native-code` remains on via defaults.
- `euc_kr` requires `main_main/full` (`cjk-encodings`). On the W49 full-feature
  Linux artifact it **PASSES** with the exact upstream `position = 5` result.
- Plain default builds lack `cjk-encodings` and are expected to fail `euc_kr`
  with `could not access file "utf8_and_euc_kr": No such file or directory`.
  That is a build-profile omission, not a product SQL bug. The plain-build
  failure stays visible in a plain-build run and must not be added as a
  permanent harness exclusion; if plain artifacts are ever shipped, the
  profile must be documented or `cjk-encodings` enabled in the shipped
  profile.
- Full vs plain Linux observations from W48/W49: `share/` file list is identical
  (876 files); the difference is compiled/registered behavior (`postgres`
  ~110 MB vs ~97 MB, static vendored OpenSSL dropping the dynamic `libssl`
  dependency, contrib/pgcrypto/Snowball/CJK working). Full-feature smoke also
  passes 11/11 on Linux (W48), and full-feature isolation is required so
  contrib `pgrowlocks` exists (plain builds fail 5 overlay setup tests).

### `injection_points` and test-module policy

- `injection_points` and `test_custom_types` are **test-only** extension/share
  modules gated at compile time by `PGRUST_TEST_MODULES=1`
  (`crates/backend/main/main_main/build.rs` stages the files;
  `crates/_support/seams_init/src/lib.rs` records `option_env!` at compile time
  and registers the seams). Setting the variable only at server runtime is
  insufficient.
- `main_main/full` does **not** enable or stage them. Shipped/release binaries
  must leave `PGRUST_TEST_MODULES` unset so test-only controls and seam
  registration are absent from product tarballs.
- The isolation full-schedule artifact therefore uses **both**
  `--features main_main/full` and `PGRUST_TEST_MODULES=1`. W50 verified that
  this build stages `injection_points.control`/`test_custom_types.control`
  (880 share files, 50 staged extension controls), passes live
  `CREATE EXTENSION injection_points`, and passes the 510/510 schedule (the
  plain test-module build failed 5 overlay tests because `pgrowlocks` was not
  compiled in).
- `injection_points` is **not** part of the 112-test SQL selection and is not
  one of the 13 divergences. It is needed for the six `pgrc-*` isolation specs
  that previously could not create the extension; 16/16 runnable `pgrc-*` specs
  pass on the test-module build (two variant-only specs are honestly skipped,
  see W50). Do not enable the test-module gate in release/product builds by
  default.

### Full-vs-plain expectations summary

| Surface | Plain default `fast-profile` | `main_main/full` `fast-profile` | Full + `PGRUST_TEST_MODULES=1` |
|---|---|---|---|
| `euc_kr` SQL test | Expected FAIL (`utf8_and_euc_kr` missing) | **PASS** (W49) | PASS |
| `pgcrypto`/contrib/Snowball | Missing compiled modules | **PASS** (W48) | PASS |
| Isolation 510 schedule | Not the reference; 5 `pgrowlocks` setup failures in overlay | Expected pass | **510/510 PASS** (W50) |
| `injection_points`/`test_custom_types` | Absent | Absent | Staged and registered (test only) |
| SQL regression reference | macOS plain baseline 98/14 (incl. `euc_kr`) | **Linux 99/13** (W49) | Not the SQL reference profile; same full features plus test modules |
| Shipped product binary | Acceptable only if documented (prefer full) | Preferred product profile | **No** — test-only modules must not ship |

## Per-test dispositions (the 13 known divergences)

All 13 are the same tests and categories on macOS plain (W41, minus
`euc_kr`) and Linux full-feature (W49). The Linux full baseline is 99 PASS /
13 FAIL of 112 with no new Linux-only failures.

No remaining item is an open value/SQL-result bug requiring an immediate engine
fix: the real internal bugs in this set were already fixed in W38 (`leader_tls`
in `subselect`/`aggregates`/`join`), W39 (`join` D1018 refusal), and W40
(`json`/stack-depth and the `sysviews` investigation). What remains is the
policy classification below: tie/unordered order (accepted baseline),
result-neutral planner/EXPLAIN shape (ratification pending; parity follow-ups),
the parallel/Gather architectural ruling (`aggregates`), and the `sysviews`
memory-context architectural divergence.

| Test | Observed divergence (evidence) | Policy disposition | Owner decision status |
|---|---|---|---|
| `inet` | Two `ORDER BY i` hunks swap rows with equal `i = '10.1.2.3/8'` (different `c`); multiset identical (W41; W49 2 hunks). | **Accepted tie-order divergence.** Tie-normalize rows within equal `i` key groups: compare key order across groups and row multiset within each group, not within-group row order. No engine change. | **Ratified/accepted 2026-12-28** (tie-ordering baseline; narrow register row countersigned). |
| `geometry` | Circle/point rows with equal distance/area/point key at `Infinity`/`NaN` swap; values/multiset identical (W41; W49 2 hunks). | **Accepted tie-order divergence.** Group by the full sort key (`distance`, `area(c1.f1)`, `p1.f1[0]`) and compare multiset per tie group; do not pin within-tie order or chase expected physical order. | **Ratified/accepted 2026-12-28** (tie-ordering baseline; narrow register row countersigned). |
| `create_index` | `ORDER BY f1 <-> '0,1'` infinite-distance tie swaps `(Infinity,1e+300)` and `(1e+300,Infinity)`; one hunk (W41; W49 D and F4). | **Accepted tie-order divergence.** Compare rows within the equal infinite-distance group as a multiset; keep `create_index` before `brin` prerequisite ordering. No engine change. | **Ratified/accepted 2026-12-28** (tie-ordering baseline; narrow register row countersigned). |
| `updatable_views` | `SELECT * FROM v1 WHERE b=8` has no `ORDER BY`; same four rows in a different order (W41; W49 1 hunk). | **Accepted unordered-output divergence.** Compare the entire result as a row multiset; callers may not rely on append-arm order. No engine change. | **Ratified/accepted 2026-12-28** (tie-ordering baseline; results without `ORDER BY` are not a surface; narrow register row countersigned). |
| `select_distinct` | `EXPLAIN` shape (Incremental Sort/index-only vs Sort/seq, LIMIT optimization, parallel `Gather Merge` vs serial) plus unordered `SELECT DISTINCT four FROM tenk1` rows; result sets match (W41; W49 6 hunks). | **Accepted result-neutral planner/EXPLAIN shape divergence** plus unordered-output subset. Schedule planner-parity follow-up (Incremental Sort/covering index/hash choice); EXPLAIN text must not be fabricated. Parallel subset also falls under the parallel/Gather ruling below. | **Accepted 2026-12-28** result-neutral plan-shape allowance (register entry; follow-up planner parity non-blocking); unordered subset is baseline tie-ordering. |
| `select_distinct_on` | `EXPLAIN` for `DISTINCT ON` expected `Limit -> Index Scan using tenk1_hundred`; pgrust `Limit -> Sort -> Seq Scan` with other pathkey/Incremental Sort shapes; results match (W41; W49 1 hunk). | **Accepted result-neutral planner/EXPLAIN shape divergence.** Schedule path selection/Incremental Sort parity follow-up; no result fix required. | **Accepted 2026-12-28** result-neutral plan-shape allowance (register entry; planner-parity follow-up non-blocking). |
| `subselect` | `EXPLAIN` scan/index/parallel/path choices and possible unordered rows; W38 fixed the real `leader_tls` error (lateral grouped query returns expected 10 rows) (W41; W49 14 hunks, no internal error). | **Accepted result-neutral planner/EXPLAIN shape divergence** (+ unordered subset if present). Keep W38 regression test; follow-up planner parity. | **Accepted 2026-12-28** result-neutral plan-shape allowance (register entry; planner-parity follow-up non-blocking). |
| `union` | `EXPLAIN (costs off)` index-only scans, MergeAppend, parallel Append/Gather, index joins expected vs other serial scan/join shapes; set values match (W41; W49 9 hunks). | **Accepted result-neutral planner/EXPLAIN shape divergence** (+ parallel subset). Follow-up planner parity; no set-operation value bug. | **Accepted 2026-12-28** result-neutral plan-shape allowance (register entry); parallel subset under §12 carve. |
| `join` | Many `EXPLAIN` shape hunks plus unordered full-join rows without `ORDER BY`; W38/W39 fixed real `leader_tls` and D1018 refusal bugs (W41; W49 53 hunks, no internal error/refusal). | **Accepted result-neutral planner/EXPLAIN shape divergence** + unordered-output subset. Keep W38/W39 regression tests; follow-up scan/join choice parity. | **Accepted 2026-12-28** result-neutral plan-shape allowance (register entry); unordered subset baseline tie-ordering. |
| `aggregates` | `EXPLAIN` shape: min/max InitPlan selection and parallel `Finalize Aggregate -> Gather -> Partial Aggregate` vs serial; `balk` expects NULL from PG parallel combine but pgrust serial returns `495000`; ordinary aggregate values match (W41; W49 19 hunks). | **Parallel/Gather architectural decision required; charter-needed parallel aggregation.** Normal aggregate results are correct; min/max InitPlan selection is a planner-parity follow-up. `balk` is a plan-dependent upstream test and must not be described as a serial aggregate bug. Do not fake `Gather` nodes. | **RATIFIED carve 2026-12-28 (`docs/design/carve-ratifications.md` §12):** pgrust deliberately plans serial; `max_parallel_workers_per_gather` is Gravity width, not a PG parallel-plan request; plan-dependent `balk` delta allowed. Re-open only by chartering PostgreSQL-compatible partial/final aggregate/Gather planning. |
| `portals` | `EXPLAIN (costs off) DECLARE ... CURSOR`: scan choice for `onek` cursor and scroll-cursor `Materialize -> ProjectSet/Result` expected vs pgrust omitting `Materialize`; fetch results match (W41; W49 3 hunks). | **Accepted result-neutral planner/EXPLAIN shape divergence.** Follow-up planner parity for scroll-cursor Materialize wrapper/scan choice; no cursor result bug. | **Accepted 2026-12-28** result-neutral plan-shape allowance (register entry; planner-parity follow-up non-blocking). |
| `btree_index` | `EXPLAIN (costs off)` scan-plan hunks plus unordered rows (`IN (182,183) AND tenthous > 7550`, `SELECT DISTINCT ... IN (...)`) without `ORDER BY`; values match. Upstream comments rely on physical 8K page/high-key layout (W41; W49 6 hunks). | **Accepted result-neutral planner/EXPLAIN shape divergence** + unordered-output subset. Do not chase page-layout-specific expected order; follow-up planner parity. | **Accepted 2026-12-28** result-neutral plan-shape allowance (register entry); unordered subset baseline tie-ordering. |
| `sysviews` | One hunk: `pg_backend_memory_contexts WHERE name='Caller tuples'` expected one `Bump` row (`total_nblocks=2`, etc.), pgrust returns 0 rows; rest of `sysviews` matches (W41; W49). Root cause: named cursor `ORDER BY` runs in Gravity sort slot/driver regions rather than the `tuplesort` path that creates the `Caller tuples` context (`json-sysviews-fixes.md`). | **Architectural divergence accepted for the analytical-replica wedge** (diagnostic memory-context view only; no user query results affected). Never fabricate a `Caller tuples` row; keep a narrow hunk allowance, not a blanket `sysviews` exclusion, because the rest of the test can regress. Alternate charter (only if exact view parity is demanded): move Gravity sort storage into a real named Bump context. | **RATIFIED carve 2026-12-28 (`docs/design/carve-ratifications.md` §13):** Gravity-runner cursor sort memory context; only the single `Caller tuples` row difference allowed, never fabricate it; re-open only by chartering exact PG memory-context diagnostics. |

### Owner ratification record (2026-12-28)

Owner directive 2026-12-28: implement the recommended dispositions below.
The machine-readable source of truth is
`scripts/regress/sql_divergence_register.json` (schema
`pgrust-sql-divergence-register/v1`; owner/date/basis/scope/reopen_trigger and
per-test status/labels/hunk budget are recorded there).

- **Countersigned accepted baseline policy (4):** `inet`, `geometry`,
  `create_index`, `updatable_views` — tie-ordering/unordered-output baseline
  (`docs/conformance/tie-ordering.md`); no engine change. The narrow register
  rows now record the previously pending countersign.
- **Ratified result-neutral plan-shape divergence (7):**
  `select_distinct`, `select_distinct_on`, `subselect`, `union`, `join`,
  `portals`, `btree_index` — accepted as result-neutral `EXPLAIN` shape
  differences with a narrow per-test hunk budget and re-open trigger; planner
  parity remains a non-blocking performance/cost follow-up and is **not** a
  permanent carve.
- **Ratified architectural carve — parallel/Gather (1):** `aggregates` —
  `docs/design/carve-ratifications.md` §12. Serial/Gravity-width planning is
  the design; `EXPLAIN` parallel shape and plan-dependent `balk` result
  (`NULL` vs serial `495000`) are allowed while ordinary aggregate values stay
  exact. Re-open only by chartering PostgreSQL-compatible parallel
  Gather/partial-aggregate planning.
- **Ratified architectural carve — Gravity memory contexts (1):** `sysviews` —
  `docs/design/carve-ratifications.md` §13. Only the single missing
  `Caller tuples` memory-context row is allowed; all other `sysviews` output
  stays strict. Never fabricate the row; re-open only by chartering exact
  PostgreSQL memory-context diagnostics for Gravity.

Ratification record fields: owner, date, decision, narrow test/hunk/query
scope, reopen trigger, plus machine-readable `max_hunks` and `allowed_labels`
per test. The 13-name raw policy allowance remains visible in the raw policy
summary; the semantic gate is also enforced by default (see below).

## How CI treats known divergences without hiding new failures

`scripts/ci/linux-full-regress.sh --modes sql` runs the exact W49 nine-batch
112-test selection inside `postgres:18` with the Debian PGDG dev headers/libs
and exact `libpq5`/`libpq-dev` `18.7-1.pgdg13+5` pin, then applies this policy
to the unmodified raw `pg_regress` output:

1. **Raw evidence is preserved.** Every batch's `pg_regress.log`,
   `regression.diffs`, `server.log`, `setup.log`, `run.out`, and Markdown report
   are saved under the host artifacts directory; expected outputs and SQL are
   never rewritten. Built-in harness exclusions remain limited to `test_setup`
   and the C `regress.so` tests; no whole test is excluded or normalized away.
2. **Exact allowlist, not a blanket pass.** The only allowed failures are the
   exact 13 names in this document. Every non-allowlisted test must PASS. If an
   allowlisted test passes, that is reported as an improvement (non-failing)
   and the baseline/policy should be tightened in a follow-up. If any known
   test is missing, a test has conflicting results across batches, the unique
   count is not 112, a batch is missing/errored unexpectedly, or a timeout
   occurred, the gate is **FAIL**.
3. **Unexpected error scan still applies to allowlisted tests.** Added diff
   lines and server/run logs are scanned for new `ERROR:`, `FATAL:` (excluding
   the harness's expected clean-shutdown `terminating connection due to
   administrator command` lines), `panic`, `leader_tls`, `gravity: refused`/
   D1018, missing conversion-module/file errors, and timeout/startup failures.
   Any hit fails the gate even if the test name is allowlisted; a known
   divergence may not conceal a new crash, refusal, or value error.
4. **Honest summary.** The policy summary reports policy-gate PASS/FAIL
   separately from raw `pg_regress` exit status (for example "99 PASS, 13 known
   divergences, 0 unexpected failures") so a policy allowance is not misread as
   an upstream-clean 112/112 pass. The raw `pg_regress` failures stay visible
   in the reports and artifacts.
5. **Hunk-level semantic gate (implemented by W208, always enforced).** The
   raw test-level policy summary (`DIR/reports/sql-summary.md`) remains
   separate and visible; `scripts/ci/linux-full-regress.sh` now always also runs
   `scripts/regress/analyze_sql_divergences.py` with
   `--register scripts/regress/sql_divergence_register.json` and
   `--expected-total 112`. The semantic gate compares non-`EXPLAIN` results
   semantically (tie-normalized/multiset where registered), allows only
   registered `EXPLAIN`-shape and documented `balk`/`Caller tuples` hunks,
   enforces `allowed_labels` and `max_hunks` per test, requires every declared
   divergence to have a register entry, and fails closed on any value change,
   added error/panic/refusal marker, unclassified hunk, hunk-budget overflow,
   missing known test, or non-equivalent unregistered failure. Exact matches
   are reported as improvements, not failures. Expected files/SQL are never
   edited. `--semantic-report` remains accepted as a legacy no-op because the
   semantic gate is always on.

### W175 machine-checked semantic classification (evidence, not ratification)

W175 adds `scripts/regress/analyze_sql_divergences.py` (Python 3 stdlib; no
expected-output/SQL edits) and 23 offline synthetic-fixture tests
`scripts/regress/test_analyze_sql_divergences.py` wired into
`scripts/ci/verify-all.sh --lane script-dry-runs`. The classifier reads raw
`results/*.out` plus `regression.diffs` from the 9 W49 batches and verifies:
tie/unordered tests by row multiset + `ORDER BY` key sequences (`inet`,
`geometry`, `create_index`, `updatable_views`); mixed planner tests by checking
all non-`EXPLAIN` results are expected-equivalent while reporting `EXPLAIN`
shape hunks separately (`select_distinct`, `select_distinct_on`, `subselect`,
`union`, `join`, `portals`, `btree_index`); `aggregates` ordinary results equal
with explicit `plan-dependent-balk` delta (expected NULL, actual `495000`); and
`sysviews` all other output exact with explicit `Caller tuples` row delta. It
fails closed (exit 1) on any value/missing-row mismatch, added
`ERROR`/`FATAL`/`PANIC` marker, missing known test, unexpected failing test, or
unclassified hunk.

Fresh W175 Linux Docker run on current main binary code (`c1b403aa53`; reused
W168 `main_main/full` aarch64 dist artifact from `f1f6ea6c2e`, binary SHA-256
recorded in
[`sql-regression-linux-full-results.md`](sql-regression-linux-full-results.md))
reconfirmed **112 unique: 99 PASS / 13 FAIL / 0 unexpected**, with all **118**
diff hunks classified and **0 real result mismatches / 0 unclassified hunks**:
99 `result-equivalent`, 4 `tie-order`, 7 `plan-shape`, 2
`plan-dependent-architectural`, 0 `mismatch`. `scripts/ci/linux-full-regress.sh
--semantic-report` optionally generates the semantic Markdown/JSON report after
the unchanged policy gate; default policy-gate exit/allowlist behavior and raw
evidence preservation are unchanged. W175 itself recorded evidence only; W208 (2026-12-28) subsequently recorded
the owner dispositions in the register and promoted this classifier into the
always-on hunk-level semantic gate. Expected outputs and SQL remain unmodified;
the raw policy summary still reports the 13 known failures separately from the
semantic gate result.

### Tie-normalized comparison guidance

Per `docs/conformance/tie-ordering.md`, the guaranteed surfaces are key order
across tie groups, the row multiset within equal-key groups, and LIMIT/OFFSET
boundaries. Order within an equal-key tie group and any result without
`ORDER BY` are explicitly **not** guaranteed surfaces. The corpus's expected
files encode one upstream execution's within-tie order, so raw byte comparison
can differ legally.

When a future ratified comparator adds tie normalization, it should:

- Normalize **only** annotated statements/queries on both expected and actual
  sides: sort rows within each equal-sort-key group (or compare as multisets)
  for the annotated `ORDER BY` key columns, while keeping key order across
  groups exact. For queries without `ORDER BY`, compare the full result as a
  row multiset.
- Keep `EXPLAIN` blocks out of tie normalization: plan-shape differences remain
  their own category and require the plan-shape ruling.
- Preserve LIMIT/OFFSET boundary checks and the complete raw `regression.diffs`
  artifact; never rewrite expected outputs in-tree, and never allow a whole test
  to disappear from comparison because it has a tie annotation.
- Apply known examples narrowly: `inet` within equal `i` groups; `geometry`
  within equal `(distance, area, point)` keys including `Infinity`/`NaN`;
  `create_index` within equal `f1 <-> '0,1'` distance groups; `updatable_views`
  as a no-`ORDER BY` row multiset; and the unordered rows embedded in `join`,
  `btree_index`, `select_distinct`, `union`, and `subselect` as multisets while
  their EXPLAIN hunks stay separately classified. The tie-ordering document's
  comparator convention (`-- pgrust:stable-tie key=<cols>`) is guidance; its
  named implementation script is not present in this checkout, so W53 adds no
  comparator and changes no expected file.

### `euc_kr` and plain-build handling in CI

The Linux SQL CI lane intentionally requires the full-feature artifact. If
`euc_kr` fails with `could not access file "utf8_and_euc_kr"`, the gate reports
an unexpected failure and the summary/marker scan flags it; the artifact is a
plain build or `cjk-encodings` is missing, not a legal baseline divergence.
Plain-profile runs remain documented as 98/14 (including `euc_kr`) and must
keep that failure visible.

### Related repeatable lane

`scripts/ci/linux-full-regress.sh` (`--modes build,smoke,sql,isolation`,
`--dry-run`) and `.github/workflows/linux-regress.yml` (weekly +
`workflow_dispatch`) wire the local W42/W48/W49/W50 commands into a repeatable
Docker job: full and full+test-module artifacts are built in
`rust:1.96-bookworm`; smoke runs `scripts/ci/live-pgrust-drills.sh --modes
core,columnar,health,supervisor`; SQL runs the 112-test policy gate above; and
isolation runs `scripts/regress/run-isolation-overlay.sh --schedule full` (the
510-test schedule) against the test-module artifact. The workflow has **not
yet been executed on GitHub Actions**; Linux x86_64, release/dist profile,
GitHub-hosted runner disk/time limits, and the exact PGDG pin staying current
under the moving `postgres:18` tag remain to be validated on the first run.
The full 510 schedule also does not cover the 16 runnable `pgrc-*` add-on specs
(only 2 are named in `regress/isolation-overlay/schedule.extra`); those remain
explicit `--tests` runs per W50.

### W212 extended non-gating coverage lane (112 policy baseline unchanged)

`scripts/regress/run-extended-sql-regression.sh` adds a deterministic
**non-gating** extended coverage lane for 35 additional upstream 18.6 SQL
tests outside the 112-test baseline (5 batches + baseline prerequisite
`create_index`; `--plan`/`--check`/`--dry-run`/live; reuse of
`run-sql-regression.sh` in a disposable digest-pinned `postgres:18`). It does
not alter this policy, the 112-test allowlist, `sql_divergence_register.json`,
expected outputs, or test SQL; extended failures are reported honestly and are
not added to any allowlist. Live arm64 result: extended 29 PASS / 6 FAIL (plus
known baseline `create_index` prerequisite tie-order failure); six extended
failures are result-neutral plan-shape/parallel carve (`generated_virtual`,
`limit`, `incremental_sort`, `groupingsets`) or unspecified-order fixtures
(`sqljson` window aggregate, `tsrf` `DISTINCT ON` without `ORDER BY`) — see
[`sql-regression-extended-results.md`](sql-regression-extended-results.md).
The 112-test baseline remains **99 PASS / 13 FAIL / 0 unexpected** (W175/W208).

### W216 extended batch2 addendum (112 policy baseline unchanged)

W216 adds a second curated non-gating selection to
`scripts/regress/run-extended-sql-regression.sh` (profiles `all`/`batch1`/
`batch2`): 5 batches / 32 additional upstream 18.6 tests disjoint from the
112-test baseline and W212's 35 (67 extended total; 12 baseline prerequisite
runs with `create_index` reused across fresh-cluster batches, 79 requested;
offline tests 130 passing). Live arm64 Docker profile all: extended 53 PASS /
14 FAIL (W212 29/6 + W216 24/8), prerequisite 9 PASS / 3 FAIL (accepted
baseline `create_index` x2 and `geometry` tie-order), total 62 PASS / 17 FAIL.
New batch2 failures are result-neutral plan/EXPLAIN shape
(`partition_aggregate`, `partition_join`, `partition_prune`, `explain`,
`memoize`, `rowtypes`), parallel/Gather carve + hash-batching statistic
difference with matching query results (`join_hash`), or unspecified-order
MERGE/rowtypes output + EXPLAIN ANALYZE instrumentation (`merge`); no new
value/error/unsupported failure, and no allowlist, register, expected-output,
or test-SQL change. See
[`sql-regression-extended-results.md`](sql-regression-extended-results.md) for
selection/triage; 39 of 233 upstream SQL tests remain unselected.

### W221 extended batch3 addendum (112 policy baseline unchanged)

W221 adds a third curated non-gating selection to
`scripts/regress/run-extended-sql-regression.sh` (`--profile batch3`; default
`all` now batch1+batch2+batch3): 6 batches / 20 additional upstream 18.6 tests
disjoint from the 112-test baseline and W212/W216's 67 (87 extended total; 16
baseline prerequisite runs, 103 requested; bounds 15..100 extended / 120
requested; offline tests 158 passing). Live arm64 Docker profile all: extended
69 PASS / 18 FAIL (W212 29/6 + W216 24/8 + W221 16/4), prerequisite 12 PASS /
4 FAIL (accepted baseline `create_index` x3 + `geometry` tie-order), total 81
PASS / 22 FAIL; profile batch3 alone: extended 16 PASS / 4 FAIL, prerequisite
3/1, total 19 PASS / 5 FAIL. New batch3 failures are result-neutral plan/EXPLAIN
shape (`with`, `write_parallel`), unordered/tie-order fixture output + 4
EXPLAIN hunks (`window`), or parallel/Gather carve + plan-shape + parallel
stats/context (`select_parallel`); no new `+ERROR:` lines, value/error/
unsupported failure, allowlist/register change, or expected-output/test-SQL
change. `opr_sanity` stays unselected because it requires the C `regress.so`
`binary_coercible` helper from `test_setup`. See
[`sql-regression-extended-results.md`](sql-regression-extended-results.md) for
selection/triage; **19 of 233** upstream SQL tests remain unselected.

### W225 extended batch4 addendum (112 policy baseline unchanged)

W225 adds the final curated non-gating selection to
`scripts/regress/run-extended-sql-regression.sh` (`--profile batch4`; default
`all` now batch1+batch2+batch3+batch4): 7 batches / 14 additional upstream 18.6
tests disjoint from the 112-test baseline and W212/W216/W221's 87 (101 extended
total; 20 baseline prerequisite runs, 121 requested; bounds 10..110 extended /
130 requested; offline tests 208 passing). Static `explicit_excluded_spec`
records the 5 remaining non-runnable tests with reasons (`collate.icu.utf8`,
`collate.linux.utf8`, `collate.windows.win1252`, `opr_sanity`, `select_views`);
`--plan`/`--check` enforce full corpus accounting: 112 baseline + 101 extended
+ 15 built-in harness exclusions + 5 explicit exclusions = 233/233. Live arm64
Docker profile all: extended 81 PASS / 20 FAIL (W212 29/6 + W216 24/8 + W221
16/4 + W225 12/2), prerequisite 14 PASS / 6 FAIL (accepted baseline
`create_index` x5 + `geometry` tie-order), total 95 PASS / 26 FAIL; profile
batch4 alone: extended 12 PASS / 2 FAIL, prerequisite 2/2, total 14 PASS / 4
FAIL. New batch4 failures are `copy2` (missing `widget` fixture from
harness-excluded C `create_type`) and `plpgsql` (1 EXPLAIN-only parallel/Gather
plan-shape hunk); `psql` passed in both final runs (one timing-sensitive
rows-before-error hunk observed only in recon with incomplete `create_am`
prerequisite). No new value/error bug, value/error/unsupported failure,
allowlist/register change, or expected-output/test-SQL change. See
[`sql-regression-extended-results.md`](sql-regression-extended-results.md) for
selection/triage; all 233 upstream SQL files are now accounted for (0
unselected; 5 explicit non-runnable exclusions + 15 built-in).

## Non-goals and open items

- No expected-output edits, test exclusions, or fabricated EXPLAIN/Gather/
  `Caller tuples` output.
- No claim that the 112-test subset is the complete upstream
  `parallel_schedule` corpus.
- Planner-parity follow-ups (`select_distinct`, `select_distinct_on`, `subselect`,
  `union`, `join`, `portals`, `btree_index`, `aggregates` min/max InitPlan) are
  performance/cost work and do not block the policy gate; they should not be
  treated as SQL-result bugs.
- Maintainer actions resolved 2026-12-28 for the 13 SQL divergences (register
  + §12/§13; see Owner ratification record). Still open separately from these
  13: planner-parity performance follow-ups (7 plan-shape tests), and whether
  to add canonical expected outputs or a variant-only policy for
  `pgrc-lock-multixact`/`pgrc-lock-traversal`.
