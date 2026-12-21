# Live pgrust verification harness

Status: W22 deliverable (2026-12-22). This document describes
`scripts/ci/live-pgrust-drills.sh`, the reusable live verification harness for
already-built pgrust binaries. The harness turns several previously
`NEEDS-VERIFICATION` runtime paths into executable PASS/FAIL/SKIP checks while
keeping the existing honesty rules: missing prerequisites are never reported as
PASS, gated experimental paths are SKIPped explicitly, and every run writes a
machine-readable JSON report plus a Markdown summary.

**This worktree contains no built pgrust binaries, so no live pgrust run was
performed while writing this document.** Only static validation, `--help`,
`--dry-run`, and the live missing-prerequisite failure path were exercised; see
[Current results](#current-results) for exact commands and outcomes. pgrust
remains `v0.4-beta` and is not recommended for production use.

## What the harness verifies

The script starts one disposable pgrust cluster under a fresh `mktemp -d` run
directory, using a private short unix-socket directory, a dynamically chosen
free port, `listen_addresses=''` (unix socket only), trust auth, and the
documented runtime baseline:

- `RUST_MIN_STACK=33554432`
- `ulimit -s 65520`
- `-c io_method=sync -c max_stack_depth=60000`
- `-c shared_buffers=16MB` (small disposable footprint)
- pgrust `initdb -D <data> --no-locale --encoding UTF8 -U postgres -A trust`

The harness checks that `<bin-dir>/postgres`, `<bin-dir>/initdb`, and
`<bin-dir>/psql` exist and are executable, that `postgres` and `initdb`
identify as pgrust, and that the share tree (`postgres.bki`, plus `timezone/`
when present) is staged beside the binaries or via `PGRUST_PGSHAREDIR`. It
exports `PGRUST_PGSHAREDIR` and `PGRUST_TZDIR` for child processes when the
share tree is found. It never builds anything and never touches existing data
directories or ports.

Modes are selected with `--modes` (comma-separated; default `all`):

| Mode | What runs | PASS / SKIP rules |
|---|---|---|
| `core` | `select version()`, `SHOW server_encoding`, create database/table, insert/select/update/delete, `BEGIN`/`UPDATE`/`ROLLBACK` rollback check, basic types (integer, numeric, boolean, timestamp, NULL), aggregates, join, sort, UTF-8 non-ASCII text, and the UTF-8-only `CREATE DATABASE ... ENCODING 'SQL_ASCII'` rejection gate | Fails if the server is not pgrust, encoding is not UTF8, SQL assertions fail, or `SQL_ASCII` creation unexpectedly succeeds. The UTF-8-only gate PASSes only when creation is rejected with an encoding/UTF8-related error. |
| `columnar` | `CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler`, `CREATE TABLE ... USING pgrcolumnar`, insert/select/update/delete | If `CREATE ACCESS METHOD` fails with an unavailable/not-supported error, SKIPs with the exact error. Once registration succeeds, any subsequent failure is FAIL (not masked). |
| `health` | `deploy/monitoring/healthcheck.sh --json` against the live cluster, asserting exit 0 and `"status": "healthy"` | FAILs on non-healthy exit/status; disk thresholds are relaxed to 99/100 to avoid disposable-host disk noise. |
| `backup-restore` | `scripts/ops/backup_logical.sh` against the pgrust server, then `scripts/ops/restore_drill.sh --mode local` into a disposable native PostgreSQL 18 cluster with row-count, UTF-8 value, marker, and checksum assertions | SKIPs with the exact reason when official PostgreSQL 18 tools (`pg_dump`, `pg_restore`, `initdb`, `postgres`, `psql`) are unavailable via `--pg-bin`, `PG_BIN`, or `initdb` on `PATH`. Fails if the tools are present and any step fails. |
| `pitr` | Default: invokes `scripts/ops/pitr_drill.sh --source-flavor pgrust` without the experimental flag, asserts the gate exits 3, then SKIPs the gated pgrust PITR path. With `--experimental-pgrust-pitr`: starts a second disposable pgrust cluster with `wal_level=logical` and local WAL archiving, then runs the gated `pitr_drill.sh --source-flavor pgrust --experimental-pgrust` cross-check into a native PG18 restore target. | Default SKIP is explicit and never reported as PASS. Experimental mode FAILs honestly if archiving, `pg_basebackup`, recovery, or verification fails; it is **not production evidence**. SKIPs if official PG18 tools are absent. |
| `supervisor` | `deploy/supervisor/pgrust-supervisor.sh --check` against the initialized disposable data directory | Cheap configuration/binary/share/stack check only; no server is started under the supervisor and no crash/restart drill is claimed. |
| `soak` | Nothing | Always SKIPped with a documented reason: a sustained connection/RSS soak is not a cheap smoke check. Use `scripts/soak/connection_soak.sh` and `docs/production/soak-and-connection-testing.md` separately. |

The core, columnar, health, backup/restore, and supervisor steps all run
against the same disposable cluster (with backup/restore and experimental PITR
using their own disposable native PG18 targets). Typical runtime for the
default live set is expected to be well under 90 seconds when binaries and
PG18 tools are available; the long soak, replication, and failover drills are
deliberately out of scope.

### PASS / FAIL / SKIP and reports

- Every step is recorded with status, duration, detail, and step log path.
- Any FAIL makes the live exit code nonzero (1).
- SKIP is honest and does not fail the run; the overall status is
  `PASS_WITH_SKIPS` when there are no FAILs and at least one SKIP.
- A Markdown report and JSON report are always written (including dry-run and
  failure paths). They include PASS/FAIL/SKIP counts, durations, resolved
  binary/share/PG18 paths, tool and server versions, and tailed logs for each
  failed step.
- `--dry-run` prints the resolved configuration and planned steps, records
  planned steps as SKIP, writes reports with overall status `DRY_RUN`, and
  exits 0. Missing prerequisites are reported as SKIP in dry-run (so an
  unbuilt checkout can still validate the harness); a live run treats missing
  prerequisites as FAIL and exits 1.
- Cleanup traps stop only the server process(es) started by the harness
  (SIGINT, then SIGTERM, then SIGKILL if needed) and remove only the harness's
  own temp/socket directories unless `--keep` is passed.

## Building pgrust binaries first

No Rust build was run while writing this harness. Build the server, `initdb`,
and pgrust's `psql` first, with the share tree staged beside the binaries:

```bash
# Faster local iteration profile (binary + share tree under target/fast-profile/)
cargo build --locked --profile fast-profile -p main_main -p initdb -p psql

# Shipped feature set / release profile (README.md "Building from source")
cargo build --release --locked -p main_main -p initdb -p psql --features main_main/full
```

`main_main/full` enables the shipped feature set (CJK encodings, `pgcrypto`,
Parquet codecs, Snowball stemmers, contrib extensions, pool allocator). A plain
build skips some of those modules. The staged share tree must be present beside
the binaries (for example `target/release/share/` or
`target/fast-profile/share/`); alternatively set `PGRUST_PGSHAREDIR`.

Then run the harness against that directory:

```bash
scripts/ci/live-pgrust-drills.sh --bin-dir target/fast-profile
```

The default `--bin-dir` is `$PGRUST_BIN_DIR` if set, otherwise
`target/release` under the repository root. Relative paths resolve from the
current directory.

## Exact usage

```bash
scripts/ci/live-pgrust-drills.sh --help

# Validate paths/tools and print the plan without starting a server (exit 0)
scripts/ci/live-pgrust-drills.sh --dry-run --bin-dir target/release

# Live smoke with reports
scripts/ci/live-pgrust-drills.sh \
  --bin-dir target/release \
  --report /tmp/pgrust-live-report.md \
  --json-report /tmp/pgrust-live-report.json

# Subset of modes, with official PostgreSQL 18 tools for backup/restore
scripts/ci/live-pgrust-drills.sh \
  --bin-dir target/release \
  --pg-bin /usr/lib/postgresql/18/bin \
  --modes core,columnar,health,backup-restore,supervisor

# Keep disposable logs/data/socket directory after shutdown
scripts/ci/live-pgrust-drills.sh --bin-dir target/release --keep

# Explicitly opt into the gated experimental pgrust PITR cross-check
scripts/ci/live-pgrust-drills.sh \
  --bin-dir target/release --modes pitr --experimental-pgrust-pitr
```

Options: `--bin-dir DIR`, `--pg-bin DIR`, `--modes LIST`, `--timeout SECONDS`
(default 60), `--keep`, `--experimental-pgrust-pitr`, `--report FILE`,
`--json-report FILE`, `--dry-run`/`--check`, and `-h`/`--help`. Without explicit
report paths, the Markdown report defaults to `$GITHUB_STEP_SUMMARY` in append
mode when set, else `/tmp/pgrust-live-drills-report.md`; the JSON report
defaults to the sibling `.json` (or `/tmp/pgrust-live-drills-report.json` when
appending to the Actions summary).

## Current results

Validation performed in the isolated worktree on 2026-12-22:

- `bash -n scripts/ci/live-pgrust-drills.sh` — **OK** (GNU bash 3.2.57, the
  macOS system bash).
- `shellcheck scripts/ci/live-pgrust-drills.sh` — **OK** (ShellCheck 0.12.0,
  exit 0).
- `scripts/ci/live-pgrust-drills.sh --help` — **OK** (exit 0).
- `scripts/ci/live-pgrust-drills.sh --dry-run --report ... --json-report ...`
  — **OK** (exit 0; overall `DRY_RUN`; 0 pass / 0 fail / 10 skip; resolved bin
  dir `target/release`; official PostgreSQL 18.7 tools detected on the host
  via `PATH`, but no pgrust binaries were present so prerequisites were SKIPped;
  JSON validated with `python3 -m json.tool`).
- `scripts/ci/live-pgrust-drills.sh --modes core,health --dry-run ...` —
  **OK** (exit 0; only planned core/health steps plus prerequisites/initdb/
  server start).
- `scripts/ci/live-pgrust-drills.sh --report ... --json-report ...` (live mode
  with missing pgrust binaries) — **expected FAIL**, exit 1; wrote both reports
  with `prerequisites` FAIL and failure log tail; JSON valid.
- Invalid option checks (`--modes bogus`, `--timeout 0`, identical report and
  JSON paths) — **expected usage errors**, exit 2.

**Not performed:** no pgrust binary existed in this worktree (or in the main
checkout's build directories at test time), so there was no live
`initdb`/server/core/columnar/health/backup-restore/PITR/supervisor execution.
The host's official PostgreSQL 18.7 tools were only used for tool resolution in
dry-run; they are not pgrust evidence.

## Integration path for nightly CI

This worktree intentionally does not modify `.github/workflows/**`,
`scripts/ci/verify-all.sh`, or other existing files. Once a nightly or release
artifact/binary build job exists, wire the harness in a follow-up change:

1. Add a build/artifact job that compiles pgrust (for example
   `cargo build --locked --profile fast-profile -p main_main -p initdb -p psql`
   or the release/full build) and uploads `postgres`, `initdb`, `psql`, and the
   staged `share/` tree (for example as a `pgrust-bin` artifact).
2. In the live job, download/extract that artifact into a bin directory and run
   `scripts/ci/live-pgrust-drills.sh --bin-dir <artifact-bin> --report ... --json-report ...`.
   When the runner has official PostgreSQL 18 tools, pass `--pg-bin <pg18-bin>`
   (or use a `postgres:18`-based container that retains the official client
   tools) so `backup-restore` runs instead of SKIPping.
3. Upload the Markdown/JSON reports as an Actions artifact and append the
   Markdown to `$GITHUB_STEP_SUMMARY` (the harness already supports
   `GITHUB_STEP_SUMMARY` append mode when `--report` is omitted).
4. Start with `--modes core,columnar,health,supervisor` as the first live gate,
   add `backup-restore` once PG18 tools are guaranteed, and keep `pitr` as an
   explicit default SKIP unless a separate opt-in experimental job is created.
5. Add a matching lane in `scripts/ci/verify-all.sh` and a job in
   `.github/workflows/nightly.yml` only after the build/artifact job exists;
   until then the harness remains runnable manually and by the dry-run checks
   above.

## Limitations and remaining NEEDS-VERIFICATION areas

The harness is a live smoke gate, not a production-readiness certification. It
does **not** close these gaps:

- **Replication/failover:** no pgrust logical subscriber, physical streaming
  replica, or promotion drill is run here. `scripts/replication/preflight.sh`,
  `scripts/replication/logical_drill.sh`, and
  `scripts/replication/physical_failover_drill.sh` remain the dedicated
  harnesses; pgrust-side replication/promotion paths remain
  NEEDS-VERIFICATION and promotion remains gated/experimental.
- **Backup/restore/PITR/upgrade:** backup/restore covers only one logical
  database via official PostgreSQL 18 `pg_dump`/`pg_restore` into a native PG18
  target. pgrust has no native `pg_dump`/`pg_restore`/`pg_basebackup`/
  `pg_verifybackup`/`pg_checksums`/`pg_upgrade`; pgrust PITR/basebackup is
  gated/experimental and the opt-in cross-check is not production evidence. No
  upgrade drill from a prior pgrust release or native PG18 is run.
- **Columnar depth:** only a small `pgrcolumnar` access-method and
  insert/select/update/delete smoke is covered. Compaction, concurrency,
  `ON CONFLICT`/`MERGE` refusal boundaries, Parquet codecs, columnar
  backup/PITR/replication consistency, and the `pgrc_qa` suites remain
  NEEDS-VERIFICATION.
- **Soak/connection scale:** `soak` is always SKIPped here; 5k-connection Linux
  validation, per-connection memory targets, and the 24–72h RSS-creep gate are
  still open.
- **Health/observability:** `healthcheck.sh` is exercised against one live
  disposable cluster, but the external Prometheus exporter/textfile/log watcher,
  alert rules, TLS/auth hardening, and clean-host deployment are not exercised.
- **Supervisor:** only `--check` configuration validation is run; no
  supervised server start, crash artifact, restart-backoff, or clean-host
  systemd drill is claimed.
- **Core SQL coverage:** the core mode is a small compatibility smoke (types,
  DML, transactions, aggregates/join/sort, UTF8, encoding gate), not the full
  regression/isolation/differential/fuzz/crash-simulator suites.
- **Performance/release:** no ClickBench/pgbench benchmark, PGO/tuned artifact,
  signing/notarization/SBOM/provenance, or Docker release image check is run.

See `docs/production/verification-gaps.md` and `docs/production/GOALS.md` for
the authoritative remaining gap inventory and status.
