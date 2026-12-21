# pgrust Production-Readiness Goals

Status: active planning document (2026-12-22). This translates the production-readiness
assessment into verifiable goals and a parallel workstream (swarm) backlog.

## Objective

Make pgrust trustworthy enough to carry real workloads in a deliberately narrow wedge:

1. **Wedge 1 (now → 3–6 months):** production-grade **read-only analytical replica / columnar
   query engine** fed from a native PostgreSQL 18 source of truth.
2. **Wedge 2 (6–12 months):** **single-node primary database** for bounded, non-critical
   workloads once data-safety gates are continuously green.
3. **Wedge 3 (12+ months):** general-purpose primary / HA database, only after ecosystem,
   upgrade, security-audit, and support gates are closed.

Non-negotiable priority order:

> **Data safety > Compatibility > Performance > Feature breadth**

And two operating rules:

- A verification asset that is not wired into an automated gate does not count as evidence.
- Every public claim (compatibility, performance, reliability) must be reproducible from the
  repository with a documented command and pinned environment.

## Baseline (at planning time)

- Version: `v0.4-beta`; README explicitly does not recommend production use.
- Scale: 943 workspace members, ~3.5M lines of Rust under `crates/` (excluding the C
  reference snapshot), ~18k `#[test]` annotations.
- Proofs: `proofs/USER_FACING_FUNCTIONS.tsv` — 1397 proved, 466 tested, 1352 excluded of 3400
  user-facing scalar functions; `proofs/EXCLUDED_COVERAGE.tsv` records zero coverage-guided
  fuzzing rows for excluded functions.
- CI (`.github/workflows/ci.yml`): 5 Ubuntu jobs (xtask checks, check-fast, lint-fast,
  check-dev, and a 7-crate lib test subset). No regression, isolation, crash-simulator,
  fuzz, proof, sanitizer, benchmark, or macOS job.
- Existing but unwired assets: `crash-simulator/`, `crates/bin/fuzzgen/`, `proofs/`,
  `regress/isolation-overlay/` (expected outputs only; no runner in this snapshot).
- Known blockers: no C extension ABI; server encodings limited to UTF8/SQL_ASCII;
  `io_method` sync/worker only; no native `pg_dump`/`pg_restore`/`pg_basebackup`/
  `pg_verifybackup`/`pg_upgrade`/`pg_ctl`/`pg_rewind`/`pg_checksums`; single-process
  thread model means a fatal signal/UB kills the whole server; ~3 MB per connection vs
  ≤1 MB target; 5k-connection Linux validation pending; unresolved soak RSS growth marker;
  no `SECURITY.md`, SBOM, signed/notarized release automation, or dependency-audit config.
- Documentation drift: references to missing `scripts/check.sh`, `docs/verification/`,
  `notes/`, `crates/context/`; `crates/README.md` and `proofs/README.md` stats are stale.

## Goals and exit gates

### G0 — Reproducible verification foundation (P0)

**Goal:** turn existing verification assets into executable, discoverable gates.

- Wire regression/isolation/differential suites, `crash-simulator`, `fuzzgen`, `proofs`,
  and sanitizer runs into layered CI (PR gate ≤30 min; nightly; weekly/release).
- Inventory and either restore or remove references to missing scripts/docs; make docs,
  scripts, and proof statistics internally consistent.
- One documented command reproduces every headline compatibility/performance claim.

**Exit gate:** clean checkout runs the documented verification lane; nightly publishes
pass/fail and coverage/proof deltas; no broken doc/script references in CI link check.

### G1 — Data safety and crash recovery (P0)

**Goal:** prove that committed data survives every supported failure mode.

- Automated backup / restore / PITR drills (import + export paths, checksum validation,
  restore to a disposable native PostgreSQL 18 instance).
- Crash/fault-injection matrix: `kill -9`, torn pages, power-loss simulation, WAL
  truncation/corruption, `ENOSPC`, `EIO`, fsync failure, checkpoint interruption.
- External supervisor/watchdog with crash artifacts and automatic restart; explicit
  panic/abort policy; lint ratchet on new `unwrap`/`expect`/`panic!` in user-input paths.
- Versioned on-disk/WAL/columnar formats with documented upgrade and rollback paths.

**Exit gate:** injected failures preserve "committed not lost, uncommitted not visible";
weekly restore drill passes with recorded RTO/RPO; a full process crash auto-recovers and
leaves diagnosable artifacts.

### G2 — Operations, security, and packaging baseline (P0)

**Goal:** a VPS operator can deploy, secure, observe, back up, and recover pgrust without
guesswork.

- systemd unit / container guidance with required stack and environment settings
  (`RUST_MIN_STACK`, `LimitSTACK`, `io_method`, `max_stack_depth`), non-root user, file
  permissions, log rotation, graceful shutdown.
- Security baseline: `SECURITY.md` and vulnerability-response process, threat model,
  TLS/SCRAM/hostssl templates, no-trust `pg_hba.conf` template, dependency audit config,
  release signing/notarization/SBOM plan, AGPL compliance note.
- Observability: health check, key metrics/log events, alert rules for crash restarts,
  disk, replication lag, backup failures, checksum errors, memory pressure/query cancel.

**Exit gate:** documented deployment passes a hardening checklist; restore drill and crash
restart are observable; security policy and audit config exist and are exercised in CI.

### G3 — Replication, connection scale, and columnar productionization (P1)

**Goal:** make the analytical-replica wedge robust and pave the way for a bounded primary.

- Physical/logical replication end-to-end: initial sync, streaming WAL, lag monitoring,
  slot management, resync/rebuild, controlled promotion/failover drills, data-loss
  boundary documented.
- Connection scale and memory: reach ≤1 MB per connection target (or document the revised
  target), validate 5k connections on Linux, resolve soak RSS creep, exercise admission
  gate + pooler interaction, 24–72h soak.
- `pgrcolumnar`: `ON CONFLICT`/`MERGE`, DML/DDL edge cases, compaction recovery/limits,
  backup/PITR/replication consistency, Parquet correctness.

**Exit gate:** 72h soak stable with documented memory/latency; replica failover drill
passes with bounded data loss; columnar DML/compaction differential tests green.

### G4 — Ecosystem, upgrades, and productization (P1/P2)

**Goal:** decide and execute the compatibility boundary and long-term lifecycle.

- Extension strategy ADR: thread-safe native Rust/WASM plugin ABI **or** explicitly
  in-tree-only with prioritized in-tree extensions and migration guidance.
- Native or officially supported tooling for backup/restore, base backup/verify, upgrade,
  control, checksums, and WAL inspection.
- Upgrade/format migration tooling and compatibility matrix (native PG 18 ↔ pgrust,
  pgrust version N → N+1).
- Reproducible performance harness and CI trend gate (ClickBench, pgbench, OLTP/analytical
  mix, high concurrency, connection scale).
- Release engineering: automated reproducible builds, SBOM, signed/notarized artifacts,
  dependency-audit/vet, changelog/SECURITY docs, support/LTS policy.

**Exit gate:** external security audit closed; at least one release upgrade drill from
prior version and one from native PG 18; performance claims reproducible on fixed hardware;
support/compliance materials published.

## Workstreams (swarm backlog)

Each workstream is a self-contained task with disjoint write scope; dependent tasks start
only after prerequisite gates are green.

| ID | Workstream | Priority | Depends on | Primary outputs |
|---|---|---|---|---|
| W1 | CI verification gates + asset/doc inventory | P0 | — | `.github/workflows/nightly.yml`, `scripts/ci/*`, gap report |
| W2 | Crash supervisor + systemd/ops packaging | P0 | — | `deploy/systemd/*`, `deploy/supervisor/*`, ops runbook |
| W3 | Backup/restore/PITR drills + runbooks | P0 | — | `scripts/ops/*`, `docs/runbooks/backup-restore-pitr.md` |
| W4 | Security baseline and threat model | P0 | — | `SECURITY.md`, `docs/security/*`, `deploy/security/*`, `deny.toml` |
| W5 | Observability and alert baseline | P1 | W2 | `deploy/monitoring/*`, health check, docs |
| W6 | Replication/failover validation harness | P1 | W3 | replication test drill + runbook |
| W7 | Upgrade/format policy and migration tooling | P1 | W3 | format/version policy, drill scripts |
| W8 | Connection/memory soak harness | P1 | W1 | soak scripts, RSS/latency report |
| W9 | Columnar correctness hardening | P1 | W1 | DML/compaction tests and fixes |
| W10 | Extension/compatibility strategy ADR | P1 | — | decision record + capability matrix |
| W11 | Reproducible benchmark gate | P1 | W1 | benchmark harness + CI trend gate |
| W12 | Release engineering/supply chain | P2 | W4 | build/sign/SBOM workflow + docs |

## Swarm operating rules

- Workers run in isolated git worktrees off `main`; each task owns a disjoint file set.
- Each worker must run lightweight validation available on the machine (e.g. `bash -n`,
  `python -m py_compile`, YAML/TOML parse, doc link checks) and report exactly what was
  run; do not attempt full Rust workspace builds unless the task explicitly requires it.
- Every worker ends with a `worker_done` report: outcome, files changed, checks run,
  blockers, and suggested next task.
- Coordinator reviews each completed branch, fixes gaps, and merges in dependency order.
