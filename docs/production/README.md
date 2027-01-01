# pgrust Production-Readiness Index

Status: documentation index / reconciliation after W1–W12 landed (2026-12-22,
W14). This is a map of what exists in the repository and what remains
unverified, **not** a production-readiness certification or a verification pass.

pgrust is `v0.4-beta` and `README.md` "Status" explicitly does not recommend
production use yet. Keep native PostgreSQL 18 as the source of truth for data
you cannot afford to lose. In this checkout no Rust build/test, live server,
backup/restore/PITR/upgrade/replication/soak/benchmark/columnar run, or release
workflow run was performed while writing this index. "Delivered" below means
the named repository artifacts are present and were reviewed; it is **not**
evidence that a runtime path or CI lane passed.

## Wedge strategy (from `docs/production/GOALS.md`)

Priority order: **Data safety > Compatibility > Performance > Feature breadth**.
A verification asset that is not wired into an automated gate does not count
as evidence, and every public claim must be reproducible from the repository
with a documented command and pinned environment.

1. **Wedge 1 (now → 3–6 months):** production-grade **read-only analytical
   replica / columnar query engine** fed from a native PostgreSQL 18 source of
   truth.
2. **Wedge 2 (6–12 months):** **single-node primary database** for bounded,
   non-critical workloads once data-safety gates are continuously green.
3. **Wedge 3 (12+ months):** general-purpose primary / HA database, only after
   ecosystem, upgrade, security-audit, and support gates are closed.

## Goal status after W1–W12

| Goal | Exit-gate intent | Repo status after W1–W12 | Remaining exit-gate gaps |
|---|---|---|---|
| **G0 — Reproducible verification foundation** | Layered executable verification gates; consistent docs/scripts/proof stats; one command reproduces headline claims | **Scaffolding + static gates; exit gate not met.** `scripts/ci/verify-all.sh` / `scripts/check.sh` and `.github/workflows/nightly.yml` wire offline lanes (`proofs-manifest`, `proofs-ledger`, `doc-paths`, `security-ratchet`, workspace hygiene/tests subset, offline crash-simulator, offline fuzzgen/sitediff dry-run, one Kani smoke), script lint/dry-run gates (now including offline PITR/replication self-tests and W176 `test_linux_full_regress.sh` self-tests), and native `postgres:18` reference drills (`native-pg18-drills`); W134 adds experimental weekly `.github/workflows/experimental-live-drills.yml` for gated self-PITR/replication/HA drills (local validation only; hosted dispatch pending); W176 pins and validates the Linux full-regression Docker wiring (digest images, `--platform`, isolation libpq pin, rustup cache fix) locally; W204 adds `scripts/ci/workspace-tests-full.sh` (sharded, fuzzgen-excluded full-workspace check/test + nightly 8-shard job), `scripts/ci/sanitizers.sh` (ASan/TSan/pagepool TSan/Miri wrapper with explicit UBSan GAP + quality-gates/nightly jobs), `scripts/ci/live-drill-matrix.sh` (linux/amd64+linux/arm64 x modes with explicit upgrade/backup/soak live GAPs + nightly/experimental jobs), `scripts/ci/live-crash-fuzz-modes.sh` (explicit live crash/fuzz GAP scaffold), workflow drift guard `scripts/ci/test_workflow_matrix.py`, and `docs/ci-matrix.md` (all locally dry-run/unit/actionlint validated only). | Offline `verify-all --lane isolation-overlay` still exits 78 by design (live runner is `scripts/regress/run-isolation-overlay.sh` wired in `linux-regress.yml`); hosted Actions are disabled (HTTP 422), so W176 x86_64 validation and all W204 new jobs are local/dry-run only with no hosted run; full proof tiers and live crash/fuzz modes remain explicit GAPs (exit 78); live pgrust server backup/restore, logical subscriber, upgrade, soak, bench not wired (experimental self-PITR/replication/HA workflow has no hosted run yet); W204 full-workspace compile/test and sanitizer/Miri/live-matrix execution were not run locally; upgrade/backup/soak live matrix orchestration and full-workspace Miri/sanitizer coverage remain open; no GitHub Actions run evidence recorded in this checkout; headline perf claims remain unverified. |
| **G1 — Data safety and crash recovery** | Committed data survives injected failures; recorded restore drill RTO/RPO; crash auto-recovery with diagnosable artifacts | **Scaffolding only; exit gate not met.** W2 supervisor/systemd and crash artifacts; W3 `scripts/ops/` backup/restore/PITR drills + `docs/runbooks/backup-restore-pitr.md`; W7 format/upgrade policy + preflight/logical-upgrade tooling; W111 experimental gated pgrust-source -> pgrust-target self-restore drill; W116 gated `self-pitr` live-harness mode + 29 offline `test_pitr_drill.sh` cases + live missing-segment/archive-failure/early-target negatives; W119 concurrent-writer-during-basebackup and small `pgrcolumnar` DML/flush/compaction PITR scenarios (live PASS on W109; 38 offline cases); W126 experimental `--source-guc` plus extra-database/schema/sequence+DDL and `pgrcolumnar` by-reference `pgrc_archive_parts` PITR with missing-archive-part negative (live PASS on W109; 44 offline cases); W141 multi-promotion timeline history 1->2->3 + corrupted archive-part/truncated+garbage WAL-segment/missing-timeline-history negatives (live PASS on W109; 58 offline cases); W143 SQL-only extension/large-object/long-transaction/tablespace scenarios (71 offline cases); W146 library-backed extension PITR (`pgcrypto`/`hstore`/`uuid-ossp`, `--verify-extension`, `--require-library-extensions`) on a fresh `main_main/full` artifact (79 offline cases; WALGEN producer/loader wired and live-validated by W149); W153 reran full-feature extension PITR with `--require-library-extensions` on a fresh current W149+ (WALGEN) `main_main/full` artifact (PASS 4/0/0 53 s, gate `PASS_WITH_SKIPS`, dry-run, smoke 11/0/0, 79/79 offline, no Rust fix) and wired experimental workflow full-artifact/require + fail-closed report validation; W152 adds `scripts/replication/walgen_lifecycle_drill.sh` live-validating multi-table WALGEN DDL/TRUNCATE/rewrite/reclaim, SIGQUIT crash recovery, hot-standby streaming/failover and four typed recovery negatives on the W149 artifact (15 new offline cases in `scripts/replication/test_replication_drills.sh`, 49 total; no Rust change; fsync/power-loss fault injection remain open); W155 adds deterministic one-shot LD_PRELOAD WALGEN publish fault injection (`scripts/ops/walgen_fault_shim.c`, 5 EIO/ENOSPC/EACCES cases) + live fault/repair drill (`scripts/ops/walgen_fault_repair_drill.sh`, 19 offline cases) and explicit offline `pg_checksums --repair-walgen` (live 16 PASS stages, typed refusals, no-write negatives); W158 hardens repair write failures/stale-tmp refusal (`repair.rs`/`main.rs`: `create_new` tmp, old stamp preserved pre-rename, loud cleanup/fsync errors, refusal vs write-failure headline; `walgen.rs` canonical WAL chain ignores off-chain duplicates from aborted/retried publishes; Linux `LD_PRELOAD` repair-fault CLI tests, 56 CLI + 13 unit on Linux / 55 CLI + 13 unit on macOS), adds `write_tmp` partial-write shim injection, six live repair-fault/stale-tmp stages + JSON validation (`experimental_report.py walgen-fault-repair`), and wires WALGEN offline tests into `scripts/ci/verify-all.sh --lane script-dry-runs` plus a gated `walgen` job in experimental weekly `experimental-live-drills.yml` (offline shim/drill tests + live 22-stage drill + W152 lifecycle `--no-promote` regression; local Docker PASS, hosted Actions disabled); W161 adds a privileged-Docker real loop+dm-linear/dm-error ext4 fault lab (`scripts/ops/filesystem_fault_drill.sh`, 23 offline tests, 6 live PASS stages: real ENOSPC publish/repair, real block EIO publish/checkpoint, SIGKILL + detach/remount crash, with `dm-flakey` absent so no true power-loss/torn-write claim) and fixes recovery cleanup to normalize `WALGEN` past an aborted publish to the effective committed stamp; W165 adds offline `pg_checksums` publisher commit-status awareness (`xact.rs`: stopped-primary `pg_xact` + shutdown `pg_control` full-xid validation; provably aborted ahead `TABLE_DIR_GEN` records ignored/counted in check and repair while committed/in-progress/recovery/prepared/unknown/malformed/conflicting records stay refused; 60/61 CLI + 17 unit tests; live `postgres:18 --network none` crash-killed PGDATA check PASS/repair no-op/committed+prepared+unknown negatives exit 1); W134 wires offline `test_pitr_drill.sh` into `script-dry-runs` and gated `self-pitr` into experimental weekly `experimental-live-drills.yml` (local workflow-step validation PASS; hosted run blocked by Actions disabled); W112/W117/W124/W135/W144/W147 `pg_checksums` CLI (read-only `--check`, `--enable`/`--disable`, PG18 byte-compatible fixtures; packaged, validates pgrcolumnar format CRCs/structure and rejects v0.3 `V1_MAGIC` files, W144 adds read-only `--pgrc-archive`/`--pgrc-spool` archived-part/spool validation plus automatic `PGDATA/pg_pgrc_spool`, W147 adds optional read-only `--wal-dir=DIR` WAL-assisted `FILE_REF` binding of archived parts/spool entries by name/length/masked CRC with missing-reference detection, live Linux pass on fresh and heap+index+`pgrcolumnar` + sort_runs/stats/srun/runrev clusters with corrupt part/manifest/archive/spool and v0.3 negatives plus W147 7/7 live WAL/archive and spool binding/missing/swapped/corrupt negatives, W151 adds live manifest/generation binding of archive/spool/`FILE_REF` files to PGDATA CURRENT/manifest/part chain with live missing/corrupt/stale pointer, swapped manifest/part and unreferenced-extra-part negatives, W154 adds WAL `TABLE_DIR_GEN`/live `WALGEN` generation/chain binding with live 14-record clean binding and missing/stale/tampered/corrupt WALGEN + WAL ahead/behind negatives, columnar/archive/spool files untouched by enable/disable); W118/W120/W124 `pg_waldump` CLI (PG18-compatible WAL decode/display; packaged, live Linux bounded and clean zero-tail unbounded reads pass). | No scheduled/recorded restore/PITR drill RTO/RPO cadence in checkout; W179 adds optional streaming OpenSSL encrypted logical backups (`.dump.enc`, no plaintext written), verified `--offsite-dir` replication/manifest, local+offsite retention and encrypted restore validation (39 offline cases + one native PG18 live roundtrip/retention/8 negatives; external/immutable offsite transport, scheduled RTO/RPO cadence, HSM/KMS key rotation, and WAL archive encryption/offsite remain open); W43 cross-check, W111 pgrust self-restore (one Linux artifact/small table, time/LSN), W116 repeatable `self-pitr` harness mode (W109 Linux artifact; negatives), W119 concurrent/columnar scenarios, W126 extra-database/DDL/sequence + by-reference columnar scenarios, and W141 multi-promotion timeline-history + archive-corruption scenarios are experimental small-scale runs and not production evidence; larger scale/other extensions/tablespaces/large objects/long transactions/WALGEN hot-standby/DDL/soak/fsync/offsite/CI wiring remain **NEEDS-VERIFICATION**; W173 live-validated real v0.3.1 -> v0.4 cross-version logical upgrade/columnar/swap/rollback and W174 live-validated native PG18.7 -> pgrust 0.4 and pgrust 0.4 -> native PG18.7 logical migration on local Linux arm64 Docker (preflight native source online/offline read-only manifest, UTF8 multiple DBs/types/LOs/extensions/roles, non-UTF8 refusal, columnar fail-closed + explicit heap conversion); production cutover/globals/tablespaces/large-scale remain unrun; no native `pg_dump`/`pg_restore`/`pg_basebackup`/`pg_verifybackup`/`pg_upgrade` in release artifacts; `pg_checksums` validates heap/index pages plus pgrcolumnar format CRC/structure and explicit v0.3 refusal, and W144 adds standalone read-only archived-part/spool validation (`--pgrc-archive`/`--pgrc-spool`, auto `pg_pgrc_spool`) with live corrupt/truncated archive-part and corrupt spool negatives, W147 adds optional WAL-assisted `--wal-dir=DIR` `FILE_REF` binding (live 7/7 archive and 7/7 spool binding, missing/swapped/corrupt archive negatives; scans exact `<24-hex>` segments, decoding only `pgrc` `FILE_REF` records), and W151 adds live manifest/generation binding of archived/spooled files and `FILE_REF`s to PGDATA CURRENT/manifest/part chains when archive/WAL options are combined with a columnar table dir (live 7/7 archive+WAL and 7/7 spool binding plus missing/corrupt/stale CURRENT, missing/swapped manifest, swapped part and unreferenced extra archive part negatives) (still no repair, no full column decode, no streaming, no WAL replay, no `.partial` segment scan or inference from WAL segments not provided); `pg_waldump` has live listing/stats validation but no pgrust/native WAL cross-verification/replay drill; hosted release tag not run. |
| **G2 — Operations, security, and packaging baseline** | Hardening checklist passes; restore/crash restart observable; security policy and audit config exercised in CI | **Partial baseline; exit gate not met.** W2 systemd/supervisor/operations runbook; W4 `SECURITY.md`, `deny.toml`, threat model, hardening guide, `deploy/security/*`; W5 `deploy/monitoring/*` + `docs/runbooks/observability.md`; W12 release workflow scaffold and release docs. W180 adds the first recorded clean-host systemd/supervisor/hardening live drill on Ubuntu 24.04 arm64 with real systemd 255 PID 1 on the current 0.4-beta arm64 artifact (commit f1f6ea6c2e, tarball SHA-256 97b6218d...825ae): root-owned read-only release/docs, postgres-owned 0700 PGDATA, root execution refusal, deploy/security hardening templates live with TLSv1.3+SCRAM-SHA-256 and plaintext/wrong-password rejection, healthcheck healthy, 37/37 supervisor live checks (SIGKILL crash JSON/JSONL backoff 1/2/2, budget exit 1, data recovery, stale/duplicate PID handling, timeout subtree SIGKILL, no secret leak), real systemd reload/kill-9 restart/StartLimit/reset-failed/clean stop, plus fixed duplicate-PID clobber and stop-timeout orphan/timer-leak bugs. W184 adds cgroup-v2 OOM feasibility + live drill on the same arm64 container (48/48 checks: MemoryMax=384M/MemorySwapMax=0, default memory_cancel_threshold canceled a 512MB query in 0.67s without OOM; forced child-generation OOM recovered via postmaster reinit in 0.92s with OOM/oom_kill 0->1; unit OOMPolicy=continue fix avoided a 90s systemd stop-timeout outage; forced memory.oom.group=1 whole-unit OOM restarted bounded unit in 5.8s with WAL recovery; file core mode 0600 sparse 99GB/12MB captured/removed; kernel systemd-coredump pipe refused in container namespaces and sysctls restored; 55 offline tests wired into script-dry-runs). Still single local arm64 container: real host/VM boot, power loss/fsync, kernel pipe/systemd-coredump capture, multi-node HA/fencing, native extension isolation, x86_64 and hosted CI remain open. W178 live drill (`deploy/monitoring/live_observability_drill.sh`) passed on local Linux arm64 Docker: default `pgrust.instance_aux=off` (closed port), mTLS native `/metrics`/`/v1/status` (26 gauges) + auth/plaintext/POST rejections, live workload, `healthcheck.sh --json` healthy/unhealthy (0/2), watcher textfile, `postgres_exporter` + Prometheus 3.17.0 scrape/query (26 native + 10 SQL contract names, 0 alerts, 6 scrapes/10 s), 39 alert rules loaded + promtool unit tests (40 cases), and `up==0`/pending `PgrustInstanceDown` after stop; healthcheck wrapper-PID selection fixed with regression test. | Alerts still require operator-deployed external `postgres_exporter`/`node_exporter` textfile/log pipeline at runtime (no always-on built-in SQL exporter/`/metrics`; opt-in mTLS `instance_aux` only; watcher textfile not scraped through real `node_exporter` in the drill); lack additional host/VM/HA validation beyond W180 (single local container); replication alarm positive values/real standby, Alertmanager notifications, dashboards, x86_64/hosted CI unrun; network dependency audit/cargo-deny baseline not run; security intake placeholders remain; no external audit; release signing/notarization/SBOM/provenance/cargo-audit/Docker publish are TODO. |
| **G3 — Replication, connection scale, and columnar productionization** | 72h soak stable; failover drill with bounded loss; columnar DML/compaction differential green | **Harness/snapshot only; exit gate not met.** W6 `scripts/replication/*` + `docs/runbooks/replication-failover.md`; W25/W125/W127 `docs/production/replication-live-results.md`; W127 `scripts/replication/ha_splitbrain_drill.sh` + `scripts/replication/test_replication_drills.sh`; W8 `scripts/soak/*` + `docs/production/soak-and-connection-testing.md`; W9 `docs/production/columnar-readiness.md`, `docs/production/columnar-test-plan.md`, and new `pgrc_qa` test source. | W25/W125/W127/W140 live pgrust logical/physical streaming, experimental Linux promotion/timeline/checksum/reconnect/TLS/SCRAM, gated split-brain/fencing characterization (W127: unfenced old primary stays writable, timeline 1 vs 2 divergence, rebuild from promoted pgrust + native cascade, injected-gap RPO 20 rows/3048 B + RTO ~126 ms), and W140 synchronous replication (priority/quorum, on/remote_write/remote_apply with replay pause, SyncRep wait/cancel, dead standby blocking, acked-commit RPO=0 across promotion, native PG18 primary -> pgrust sync standby; `sync_replication_drill.sh` + 19 offline tests) recorded, but pgrust promotion/failover remains gated/experimental and not production-supported; pgrust-side monitoring/columnar/replication runtime paths still NEEDS-VERIFICATION in part; W167 adds gated real kernel network namespaces + veth + `tc netem` delay + `iptables` DROP sync-replication partition drill (`network_partition_drill.sh`, tools image Dockerfile, `experimental_report.py netns-partition`; live PASS single-host namespaces in privileged disposable container, 86 offline + 10 Python report tests; single-host namespaces only, not multi-host/auto-failover); W170 adds gated experimental automatic failover state machine characterization (`ha_auto_failover_drill.sh`, `experimental_report.py ha-auto-failover`, 17 Python report tests, 97 offline host/96 container; localhost witnesses + local process-stop fencing only, positive fence-confirmed-before-promote + NO_MAJORITY/STALE_EPOCH/FENCE_UNCONFIRMED refusals, live PASS; not production HA/consensus/STONITH); W181 adds gated experimental multi-container single-Docker-host HA/quorum/container-stop fencing drill (`ha_multicontainer_drill.sh` + helper, isolated bridge with separate pgrust primary/standby, 3 witness containers and coordinator, real container network disconnect, bounded probe, container_stop fence confirmed before pg_promote, timeline 1->2, client retry, rebuild/rejoin via pg_basebackup+pg_verifybackup, NO_MAJORITY/STALE_EPOCH/FENCE_UNCONFIRMED refusals; `experimental_report.py ha-multicontainer` + 15 Python tests + 107 offline tests; live PASS, single Docker host/local daemon only, not multi-host/STONITH/production consensus/HA); W193 adds strict `syncrep_timeout` stage/block (W186 C semantics: normal commit statement_timeout ignored, `COMMIT PREPARED` 500ms + 5x 8000-savepoint 1ms warning+local prompt no hang, cancel/terminate/disconnect, rows/checksums/no silent ack; 17 Python + 114 offline tests; live full drill PASS 32s on W186 arm64 artifact, evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w193-syncrep-timeout-drill/`); W206 adds operator-supplied external fencing hook (`--fencing-command`/`--fencing-timeout`, safe env, fail-closed FENCE_UNCONFIRMED, bounded redacted evidence), bounded failure detector (`--probe-interval-ms`/`--failure-threshold`/`--promote-timeout-ms`) and report-only/enforce-fail RTO/RPO SLA fields to the experimental multi-container drill (validator optional-schema backward compatibility; 24 Python + 122 offline tests; live external positive/exit-1/timeout negatives + default container_stop regression + enforce-SLA fail-closed on W186 arm64 artifact; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w206-ha-fencing-sla/`; still single-Docker-host experimental, no built-in IPMI/cloud STONITH provider/consensus/multi-host validation, production HA/SLA open); W220 adds the same optional external fencing hook (safe `PGRUST_FENCE_*` env, fail-closed FENCE_UNCONFIRMED, bounded redacted evidence) and failure-detector/RTO/RPO/SLA reporting (`--sla-rto-ms`/`--sla-rpo-rows`/`--enforce-sla`) to experimental `ha_auto_failover_drill.sh` and `ha_quorum_drill.sh` (quorum also adds negative fence-unconfirmed refusal; validators keep legacy reports valid; 20 quorum + 23 auto + 24 multicontainer Python report tests; 136 offline tests; live 8/8 external exit-1/timeout negatives + default local regressions + enforce-SLA fail-closed on W186 arm64 artifact; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w220-ha-fencing-parity/`; still single-host experimental/integration-seam only, no multi-host/STONITH/consensus/production SLA); production HA fencing/quorum manager/automatic failover, production sync HA, multi-host network/high-load RPO/RTO, 24–72h soak/5k Linux validation, x86_64/release, CI wiring, ≤1 MB/connection target, columnar `ON CONFLICT`/`MERGE` remain open. |
| **G4 — Ecosystem, upgrades, and productization** | External audit closed; upgrade drills from prior version and native PG18; reproducible performance claims; support/compliance published | **Partial scaffolding; exit gate not met.** W10 ADR (Proposed), compatibility matrix, ecosystem gap analysis; W7 format/upgrade policy + upgrade runbook/tooling; W11 reproducible benchmark driver, synthetic query suite, methodology; W189 bounded reproducible benchmark gate (`bench_gate.sh`/`bench_runner.sh`/`bench_gate_report.py`), golden query checksums/rows, local Observed arm64 smoke baseline (`benchmarks/baselines/linux-arm64-smoke.json`), 76 offline tests, and gated/manual `performance-bench.yml` config; W12 release engineering docs/scripts/workflow/checklist/changelog. | ADR awaiting ratification and per-extension catalog not built; W26 same-release pgrust 0.4 logical round-trip, W173 real v0.3.1→v0.4 logical upgrade/direct-start/columnar/swap/rollback drill (`docs/production/upgrade-live-results.md`), and W174 native PG18.7 <-> pgrust 0.4 logical migration live drills recorded (local macOS/Linux arm64 Docker; production cutover, globals/tablespaces/large scale and hosted CI still open); W189 locally live-validated synthetic smoke gate twice on W168 arm64 artifact `f1f6ea6c2e` (Run 1 pass; Run 2 shared-host noisy with 35 noisy skips + 8 report-only regressions; enforce replay exit 1; reports in `docs/production/benchmark-baseline-results.md`, external evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w189-bench/`), baseline labelled local Observed reference only, workflow not dispatched (Actions disabled); README ClickBench/ClickHouse/PGO claims remain **unverified**; dedicated runner/calibrated rolling baseline/x86_64 baseline/production SLA/full benchmark runtime **NEEDS-VERIFICATION**; columnar/replication/soak runtime paths **NEEDS-VERIFICATION**; no SBOM, signing/notarization, provenance attestations, pinned cargo-audit, Docker publish automation, or verified glibc floor; no support/LTS policy or external security audit; W12 workflow not run in this checkout. |

## Live verification update (W13–W28, 2026-12-22)

On macOS arm64, a dev-profile pgrust build (PostgreSQL 18.6-compatible,
`pgrust 0.4-beta`, build id `bd3510b`, built after the macOS portability fixes
in W24) was started and exercised for the first time. This evidence is a
macOS/dev-build smoke baseline, **not** production certification; Linux and
release/full-feature builds plus GitHub Actions execution remain
NEEDS-VERIFICATION.

| Area | Live/automated evidence | Status / remaining gaps |
|---|---|---|
| Build (macOS) | W24 portability fixes across 12 files; `cargo check`/dev `cargo build` pass; `scripts/ci/live-pgrust-drills.sh` PASS_WITH_SKIPS (11 PASS / 0 FAIL / 2 SKIP) | Release/full (`main_main/full`) needs `libre2`/`pkg-config` on host; Linux build/live smoke workflow added in W29 (not yet executed); no macOS release build evidence |
| Core / encoding | `core_version`, `core_dml`, `core_transaction`, `core_types`, `core_encoding_gate` PASS; SQL_ASCII rejected per UTF8-only ruling | Broader SQL regression/isolation corpus still not runnable (`regress/isolation-overlay/` runner absent) |
| Columnar | `pgrcolumnar` live access-method CRUD PASS; full `pgrc_qa` suite **43 passed / 0 failed** (including 3 new `t_dml_compaction` tests); W119 small `pgrcolumnar` DML/update/delete/`pgrc_flush`/`pgrc_compact('concat')` PITR self-restore PASS on W109 Linux artifact (5 rows recovered, post-target row excluded); W126 small `pgrcolumnar` by-reference `pgrc_archive_parts` PITR PASS on W109 (6 archived `.pgrc` parts, 3 rows/sum 6.0, missing-part negative exit 1) | Compaction under concurrency, larger columnar/Parquet/replication consistency/ON CONFLICT/MERGE and larger by-reference workloads still NEEDS-VERIFICATION |
| Fault injection | Native PG18 `postgres:18` drill 5 PASS / 3 explicit SKIP; experimental pgrust drill 4 PASS / 4 SKIP (`kill9`, `page_corruption`, `wal_truncate`, `wal_corruption` PASS) | pgrust `checkpoint_interrupt` (in-process checkpointer thread), ENOSPC/EIO/fsync/power-loss require privileged/VM fault lab; startup logs Rust panic/abort after PANIC on truncated WAL (data-safety outcome preserved) |
| Replication | Official PG18.7 publisher → pgrust logical subscription drill PASS (initial sync/DML/caveats), snapshot-fallback PASS, physical streaming standby + catch-up PASS with `--no-promote`; W125 fresh Linux artifact experimental pgrust `pg_promote` PASS with timeline bump 1→2, post-promote write/read, `data_checksums=on`, bounded sustained/reconnect/replica-SIGKILL stress, official `pg_checksums --check` clean, manual TLS verify-full+SCRAM streaming/promotion, and existing-primary passfile drill cleanup `0|0`; native reference promotion PASS; W127 added automated `--tls-scram` TLSv1.3 promotion PASS (client/replica/walsender/post-promote) and gated split-brain/fencing PASS (old primary writable/unfenced, timeline 1 vs 2 divergence, naive rejoin fails/rebuild from promoted pgrust + native cascade, injected-gap RPO 20 rows/3048 B + RTO ~126 ms); W134 wires offline replication tests (now 23 cases with W140/W142) into `script-dry-runs` and TLS/SCRAM promotion + split-brain + (W142) `sync-rep` trust/TLS sync drills into experimental weekly `experimental-live-drills.yml` (local validation PASS; hosted dispatch pending); W140 added `scripts/replication/sync_replication_drill.sh` and live-validated synchronous replication (FIRST/ANY, on/remote_write/remote_apply, replay pause, SyncRep cancel, dead standby blocking, acked RPO=0 across promotion, native PG18 primary -> pgrust sync standby); W142 added sync `--tls-scram`, 2PC SyncRep waits + dead-standby boundary, bounded 100-commit high-load sanity check (trust+TLS PASS on reused W140 artifact, not production HA/SLA); W163 added experimental single-host quorum+fencing coordinator characterization (`ha_quorum_drill.sh` + `quorum_witness.pl` localhost witness simulation, lease epochs 1->2, minority/stale refusals, fence-before-promote timeline 1->2, rebuild/rejoin; 75 offline tests + 13 Python report tests, live PASS in postgres:18; simulation only, production_supported=false, not production HA/consensus); W167 adds gated real kernel network namespaces/veth/`tc netem`/`iptables` DROP partition drill (`network_partition_drill.sh` + `network_partition_image.Dockerfile`; baseline/netem latency, SyncRep block/cancel, local-only commit, reconnect/catch-up, checksums; live PASS single-host namespaces in privileged disposable container, 86 offline + 10 Python report tests; single-host only, production_supported=false, no automatic failover/fencing); W170 adds gated experimental automatic failover state machine (`ha_auto_failover_drill.sh`; bounded STABLE->SUSPECT->FENCING->PROMOTING->REJOIN, localhost 3-witness lease/renewal, local process-stop fencing only, NO_MAJORITY/stale/FENCE_UNCONFIRMED refusals, fence-confirmed-before-promote timeline 1->2, acked/local-only checksums, rebuild/rejoin; 17 Python report tests, 97 offline host; live PASS in postgres:18; single-host only, not production HA/consensus/STONITH) | Promotion/failover remains **gated/experimental** (disposable characterization only, not production evidence); HA fencing/quorum manager/automatic failover, production sync HA, multi-host network/high-load RPO/RTO, long-duration/soak, x86_64/release, hosted CI evidence, advanced logical features unverified |
| Observability | W58/W101 live `healthcheck.sh --json`, watcher, bridge/exporter and native `GET /metrics`; W178 live disposable drill: default-off, mTLS `/metrics`/`/v1/status` + rejection paths, live workload/checkpoint/columnar, healthy+exit-2 healthcheck, watcher, `postgres_exporter`, Prometheus 3.17.0 scrape/query/stability (26 native + 10 SQL names, 0 alerts), 39 rules loaded and promtool unit-tested (39 firing cases + healthy baseline), `up==0`/pending alert; W195 live node_exporter textfile, Alertmanager firing/resolved, standby metrics; W217 statically validated Grafana dashboard (`deploy/monitoring/dashboards/pgrust-overview.json`) + provisioning example + stdlib validator/self-tests; existing monitoring unittests + shell offline tests wired into `script-dry-runs`; healthcheck wrapper-PID fix | Aux metrics still require opt-in `pgrust.instance_aux` + PKI + native `/metrics` scrape or bridge timer; live Grafana server/render/datasource provisioning, recording rules, multi-host/clean-host, x86_64/hosted CI remain open; pre-existing `_ms` metric naming lints remain |
| Connection/soak | Short macOS dev soak (100/300 idle, 100+16 active): 0 errors/timeouts, child ~1.82 MB/conn, ~107k tps mixed; harness child-flush bug fixed; W123 default-on/W128 contentions 1.08–1.21 MB/conn short Linux legs; W133 added 24–72h wrapper/checkpoint/status/collect + detached 24h 5k-idle Linux soak (gap-tainted: 960s host suspend gap, then ended early ~1h30m when OrbStack VM slept/restarted; archived under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/`); W139 hardened wrapper/self-tests (wired into `script-dry-runs`) and started 24h run `w139-soak-24h-clean` under host `caffeinate`, which `pmset -g log` showed was gap-tainted by Clamshell Sleep at 02:39:34Z–06:22:43Z (13,389s sleep episode, 2 clamshell events; `max_gap_s=13349 missed_intervals~453`) despite caffeinate; W169 adds `scripts/soak/host_wake_guard.sh` preflight/watch/verify-log and offline `scripts/soak/test_host_wake_guard.sh` wired into `script-dry-runs` (owner lid/AC or dedicated wake-safe host required before clean rerun); W171 adds fail-closed `sample_cadence` gating to `soak_report.py`/`soak_long.sh` (read-only W139 copy fails `sample_cadence` with `missed_intervals=681 max_gap_s=13349` while memory/slope/errors pass; thresholds unchanged); W145 added bounded weekly+manual `.github/workflows/soak-ci.yml` lane (10m default 1k idle + 64 active in disposable `postgres:18`, report-only thresholds by default, local Docker validation only, hosted dispatch pending; not 24h/72h) | W139/W133 not completed clean 24–72h; W246 later closed clean 24h idle only; 72h and 5k active/OLTP not run; release/Linux memory floor differs; short-run slope not extrapolated as leak; W133 and W139 runs are incomplete/gap-tainted, clean 24h/72h result pending owner wake-safe host (W139 old automation collect still needs manual caveat); bounded CI lane does not replace 24–72h | W139 final collect 2026-12-23: old-analyzer PASS (2089 rows, 0.9834 MB/conn, slope +0.0697 MB/h, 0 errors) but **gap-tainted** (Clamshell Sleep 02:39Z-06:22Z; cadence `max_gap_s=13349 missed_intervals=799 gaps=4`; W171 gated analyzer on read-only copy exits 1 `[FAIL] sample_cadence`), not a clean 24h PASS; thresholds unchanged, clean rerun requires wake-safe host + W169 guard. W246 clean 24h 3,000-idle x86_64 VPS PASS (0.7264 MB/conn, -3.428 MB/h, 0 missed intervals, 0 errors; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w246-vps-clean-soak/`) but 72h G3/5k/active/multi-run/hosted CI remain open. |
| Security / macOS CI | W20/W23/W24/W29 follow-ups; macOS nightly static gates workflow added; security ratchet baseline committed | GitHub Actions runs not observed here; external audit, signing/SBOM/provenance, online cargo-deny/audit baseline still TODO |

## SQL regression and isolation live results (W30–W37)

- **Upstream SQL regression** (`scripts/regress/run-sql-regression.sh`, PG18.7 `pg_regress` against pgrust):
  112 upstream tests attempted → **98 PASS / 14 FAIL** after W32 fixes (`atanh(NaN)`,
  `EXPLAIN ANALYZE never executed`), W37 `gin` retraction (host sleep false
  positive), W38 `leader_tls` fix, W39 D1018 join fix, and W40 `json`
  stack-depth fix. Remaining failures are aggregate parallel-combine semantics
  (`aggregates`), `sysviews` `Caller tuples` architectural divergence,
  `euc_kr` conversion module, and planner/EXPLAIN/order-output diffs (`inet`,
  `geometry`, `create_index`, `updatable_views`, `select_distinct*`, `subselect`,
  `union`, `join`, `portals`, `btree_index`); see
  `docs/production/sql-regression-expanded-results.md`. On the Linux arm64
  `fast-profile` + `main_main/full` artifact (W49) the same 112 tests are
  **99 PASS / 13 FAIL / 0 skipped** (`euc_kr` passes; no new Linux-only
  failures); see `docs/production/sql-regression-linux-full-results.md` and the
  W53 policy `docs/production/regression-divergence-policy.md`.
- **Isolation overlay** (`scripts/regress/run-isolation-overlay.sh`, vendored
  PG18.6 isolation harness): vendor 5/5 subset PASS, overlay 4/4 PASS with
  `pgrcolumnar` prelude; W50 Linux arm64 full + `PGRUST_TEST_MODULES=1` run
  passed 510/510. Apparent 10–17 minute W30 macOS tests were traced to host
  sleep, not pgrust. W176 adds local x86_64 validation, digest-pinned CI wiring
  (`linux-regress.yml`) and a bounded macOS guard-blocked rerun
  (`docs/production/isolation-linux-results.md`,
  `docs/production/isolation-live-results.md`,
  `docs/production/isolation-slow-tests.md`).
- **psql compatibility** (`crates/bin/psql`): `-a/--echo-all` and core `\pset`
  options implemented with 50+ unit/integration tests and byte-identical output
  vs official PG18 psql for supported options; `pg_regress` `boolean` passes using
  pgrust psql. W183 adds bundled psql client TLS/`sslmode` (disable/allow/prefer/
  require/verify-ca/verify-full), conninfo/URI/`PG*`/service-file options,
  CA/CRL/client-cert/key-permission checks, SCRAM-SHA-256-PLUS channel binding,
  and `sslnegotiation=direct`, validated 45/45 against both the W168 pgrust arm64
  TLS server and official PG18.7 in `postgres:18 --network none` containers.
  W187 adds `.pgpass`/`passfile`/`PGPASSFILE` lookup (wildcards/escapes/0600
  permission enforcement/precedence/`\c`), interactive `-W`/server-request
  prompts and `-w` fail-closed (pty echo-off verified), encrypted-key
  `sslpassword` prompting/fail-closed, CRL revocation live negative,
  `sslkeylogfile` 0600 NSS output, `\conninfo` TLS detail rows, multi-host
  comma lists, `connect_timeout`, keepalives and
  `target_session_attrs=any|read-write|read-only|primary|standby|prefer-standby`;
  validated **61/61** new checks + **4/4** pty checks + **45/45** W183 regression
  on both servers (127 unit + 116 integration psql tests). Remaining gaps
  (GSSAPI/SSPI/OAuth/pass-through SCRAM keys, real streaming-standby live
  fixture, x86_64/release artifact; W198 adds `require_auth`/`requirepeer`;
  W218 adds `load_balance_hosts=random`)
  and
  unsupported formats/meta-commands and remaining client gaps documented in
  `docs/production/psql-pset-compat.md`.

## Phase 2 Linux regression/isolation status (W41–W53)

- **Policy of record:** `docs/production/regression-divergence-policy.md`
  formalizes the 13 remaining SQL regression divergences (tie/unordered order,
  result-neutral planner/EXPLAIN shape, `aggregates` parallel/Gather charter
  decision, `sysviews` analytical-replica architectural divergence), owner
  decision statuses, `euc_kr`/`injection_points` feature policy
  (`main_main/full`, `PGRUST_TEST_MODULES=1`), and tie-normalized comparison
  guidance. No expected outputs or test SQL were modified.
- **Local Linux evidence:** W42 plain `fast-profile` build + live smoke
  11 PASS/0 FAIL; W48 `main_main/full` build + live smoke 11 PASS/0 FAIL; W49
  Linux full-feature SQL regression **99 PASS / 13 FAIL / 0 skipped** of 112
  (`euc_kr` passes; remaining 13 match the W41 categories; no new Linux-only
  failures); W50 full 510-test isolation schedule **510/510** with the full +
  `PGRUST_TEST_MODULES=1` artifact. All are local Docker Linux arm64 evidence,
  not GitHub Actions runs.
- **Repeatable CI wiring:** `scripts/ci/linux-full-regress.sh` (Docker
  orchestrator for `--modes build,smoke,sql,isolation`, `--dry-run`, SQL
  policy gate allowing only the 13 known divergences and failing on unexpected
  failures/error markers) and `.github/workflows/linux-regress.yml` (weekly
  Sunday 05:17 UTC + `workflow_dispatch`, split build/smoke, SQL, isolation
  jobs, reports uploaded `if: always()`). **Not yet executed on GitHub
  Actions**; Linux x86_64, runner disk/time limits, and the moving
  `postgres:18` tag vs the exact PGDG `libpq` pin remain unvalidated.

- **Operations/fault/scale evidence (local Linux arm64):** supervisor graceful
  stop, `kill -9` auto-restart + crash JSON/backoff, and
  `systemd-analyze verify` PASS; experimental pgrust PITR PASS; real ENOSPC
  and EIO drills PASS for native PG18 and experimental pgrust (fsync/power-loss
  still requires a dedicated Linux VM lab); 5k idle short soak passes with
  ~2.31 MB/conn and 5k+64 active 0 errors/timeouts (≤1 MB target and 24–72h
  remain open); benchmark baseline vs PG18 geomean 3.38× heap / 16.18×
  columnar with noisy OLTP ~0.81× median; W189 bounded benchmark gate +
  local Observed arm64 smoke baseline (two live Docker runs, Run 2 variance
  honest/report-only, 76 offline tests, gated/manual workflow config not
  dispatched; not a production SLA or ClickBench/TPC/ClickHouse/PGO proof).
- **Supply chain/security baseline:** online `cargo-deny 0.22.3` +
  `cargo-audit 0.23.0` now **all green** after W52 (53 advisories and yanked
  crates fixed by 37 targeted package bumps; 0 vulnerabilities/warnings/yanked,
  only 4 non-failing duplicate warnings); W54 wires weekly/release pinned
  audits; W76 validated source SBOM generation; W93 made source SBOM required
  and wired SBOM attachment + keyless provenance attestations/verification
  into `release.yml` config (locally validated only; hosted release workflow
  still unexecuted). W162 (2026-12-23) locally reran pinned `cargo-deny
  0.22.3` + `cargo-audit 0.23.0` in digest-pinned `rust@sha256:a339861...`
  (all green, 0 findings, 1,688 advisories loaded) and pinned `syft 1.58.0`
  repo inventory (17,234 components, 1,161/1,161 root lock packages covered;
  W157/W160 release tarballs yield 0 syft components — binary-only, no OS
  package DB); hosted Actions remains disabled (`HTTP 422`), container SBOM/
  Docker publish/provenance still open (`docs/release/supply-chain-baseline.md`
  §12, `docs/release/sbom-validation.md` §12).

## GitHub Actions execution evidence (2026-12-22)

After pushing the preserved commit history to `origin/main`, the GitHub-hosted
workflows were actually executed (not just linted locally):

| Workflow | Run | Result |
|---|---|---|
| `CI` (push, commit `3a5d8e8065`) | 51001524686 | **success** — xtask, lint-fast/clippy, check-fast, check-dev, core tests all green |
| `Linux full regression (SQL + isolation)` | 51001522995 | **success** — Docker build full + test-module artifacts + live smoke, 112-test SQL policy gate (99 PASS / 13 known divergences, 0 unexpected), full 510-test isolation schedule |
| `Linux live pgrust smoke` | 50993280544 | **success** — Linux fast-profile build + core/columnar/health/supervisor live smoke |
| `Supply chain audit` | 50993268673 | **success** — pinned `cargo-deny 0.22.3` + `cargo-audit 0.23.0` both green |
| `macOS nightly static gates` | 50996223753 | **success** on `macos-15` (macOS 14 retired by GitHub) |
| `Wasm gate` | 50997429387 | **success** — pinned `nightly-2026-07-17` + `wasm32-wasip1` check/link |

CI fixes included in that push: retired `macos-14` -> `macos-15`; wasm
toolchain action `@master` + `toolchain: nightly-2026-07-17`; Linux clippy /
`c"..."` / wasm32 `c_long` portability fixes; ShellCheck 0.9 compatibility
for `linux-full-regress.sh` and `verify-all.sh`; restoring executable bits on
downloaded Linux artifacts; ignoring the documented `test_setup.sql`
`no-extension/regress.so` fixture marker in the SQL policy gate. `nightly.yml`
and the release/signing workflow still have no executed-run evidence here.

## Phase 3 productization results (W57–W61, 2026-12-22)

- **Release artifacts/profiles (W57):** Debian 12 Linux aarch64 fast-profile
  full tarball (44.6 MB) validated byte-identically with 885-file SHA256SUMS;
  release profile (161 s) and dist/fat-LTO (358 s) builds validated; max
  GLIBC symbol version **2.34** across all; unpacked tarball fresh-container
  live smoke PASS (initdb/server/psql/SQL/columnar/pgcrypto/EUC_KR/hstore);
  real `docker build --profile release` PASS in 176 s with entrypoint/initdb/
  client-tools/restart checks (`docs/release/release-artifact-validation.md`).
- **Release CI hardening (W60):** `.github/workflows/release.yml` Linux builds
  moved into digest-pinned Debian 12 `rust@sha256:a339861...` container with
  fail-closed GLIBC<=2.34 check and unpacked tarball initdb/server/psql/SQL/
  columnar live smoke (unprivileged user); macOS stays `macos-15`; PGDATA docs
  corrected to pinned PG18 base (`/var/lib/postgresql/18/docker`, VOLUME
  `/var/lib/postgresql`); hosted release workflow still not executed.
- **Release dry-run workflow (W137):** `.github/workflows/release-dry-run.yml`
  adds an opt-in branch `workflow_dispatch` validation path that runs the
  release dist build/package (six binaries), Linux x86_64 glibc `<= GLIBC_2.34`
  check, an optional ad-hoc-only macOS arm64 build, the pinned cargo-deny/
  cargo-audit/source-SBOM path, unpacked-tarball smoke via new
  `scripts/release/smoke_release_tarball.sh`, and deterministic
  `assemble_release_assets.sh` + `--verify-only` bundle assembly. It requires no
  tag, has `contents: read` only, creates no GitHub Release, references no
  secrets, and performs no signing/notarization or provenance attestation;
  output is dry-run evidence only and does not replace tag-triggered
  `release.yml`/attestation verification. Locally validated (YAML/actionlint,
  extracted `bash -n`, shellcheck, offline tests, fixture packaging/assembly);
  hosted dry-run dispatch pending.
- **Live observability (W58):** live pgrust healthcheck healthy; PromQL rules
  `promtool 3.17.0` 39 rules valid; postgres_exporter 0.21.1 exposes
  `pgrust_*` metrics with `pg_up 1` and zero user-query load errors; Prometheus
  3.17 scrapes target and loads rules; watcher + aux bridge live mTLS validated
  (`docs/production/observability-live-results.md`).
- **W178 observability live metrics/alerts (2026-12-23):** reusable
  `deploy/monitoring/live_observability_drill.sh` passed end-to-end in
  disposable Docker on the W168 pgrust 0.4-beta arm64 artifact (`f1f6ea6c2e`,
  sha256 `97b6218d…825ae`): default `pgrust.instance_aux=off` with closed aux
  port; opt-in mTLS native `/metrics`/`/v1/status` (26 gauges, rejection paths,
  POST 405); live SQL/error/rollback/checkpoint/`pgrcolumnar` workload;
  healthy and stopped `healthcheck.sh --json` (exit 0/2); watcher live output;
  exporter + Prometheus 3.17.0 live scrapes/queries and 10 s stability (6+6
  scrapes, 0 alerts); window 39 rules loaded, `promtool test rules` 40 cases
  (all 39 alerts firing + healthy baseline), `up==0`/pending
  `PgrustInstanceDown`; healthcheck wrapper-PID bug fixed with test. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w178-observability/`; details
  in `docs/production/observability-live-results.md` W178.
- **psql compatibility (W59):** `-P/--pset`, `-F/-R/-z/-0`, `--csv`/CSV output,
  `-w/--no-password` implemented; 68 unit + 25 integration tests pass;
  21 output scenarios + 6 invalid-option scenarios byte-identical to official
  PG18 psql (`docs/production/psql-pset-compat.md`).
- **GitHub Actions:** Nightly run 51011190408 **all 8 jobs success** including
  `proofs smoke` (`proofs::islegal_len1`), fuzzgen, crash-simulator, native
  PG18 drills, workspace tests; all configured workflows now have green
  hosted-run evidence except the tag-triggered `release.yml` and the new
  branch-dispatched `release-dry-run.yml` (locally validated only; first hosted
  dry-run pending).

- **Systemd/core dumps (W63):** real Ubuntu 24.04 + systemd 255 container
  boot validated unit start/reload/restart/stop, journald logging, hardening
  limits (`LimitSTACK`, `LimitNOFILE`, `ProtectSystem=strict`, caps 0,
  `systemd-analyze security` 4.1 OK), SIGKILL restart/start-limit recovery,
  and core dump capture after fixing unit `WorkingDirectory=/var/lib/pgrust`
  (`docs/production/systemd-live-results.md`).
- **Memory reduction (W64/W66/W123/W128):** Linux 5k connections with
  `PGRUST_POOL_IDLE_TAIL` reduced steady memory from 2.31 to **1.238
  MB/conn** (5k+64 active 1.246 MB/conn, 0 errors, reactivation latency
  unchanged within noise); **W123 made it default ON for Linux Hearth**
  (explicit `=0`/`false`/`off` opt-out; non-Linux defaults off; mimalloc
  ignores it) and revalidated default-on **1.150 / 1.246 / 1.264 MB/conn** at
  1k / 5k / 5k+64 vs explicit opt-out **1.961 / 2.507 / 2.334 MB/conn** with
  0 errors and no consistent latency regression within shared-VM noise.
  **W128** trimmed MessageContext 64→16 KiB,
  SysCacheShapeMemos/OpClassCache preallocations 64→8, and added a Linux
  zero-page stack/TLS trim at spawn: final **1.0826 / 1.2031 / 1.2088
  MB/conn** at 1k / 5k / 5k+64 vs same-base HEAD **1.1571 / 1.2821 / 1.2750**
  (−0.075 / −0.079 / −0.066; 5k opt-out 2.0530; 0 errors/timeouts, no
  consistent latency regression in interleaved 200/5k probes; context forest
  413,704 → 330,624 B/conn).
  `PGRUST_ALLOCATOR=mimalloc` reproduced **1.128–1.130 MB/conn** (5k idle);
  ≤1 MB/conn target still not met (+0.083 at 1k, +0.203/+0.209 MB/conn at
  5k/5k+64 over) and 24–72h soak open.
  **W133** added the 24–72h orchestration (`soak_long.sh` checkpoints/status/
  collect + `linux_container_soak.sh`) and started a detached 24h 5k-idle
  Linux soak (`w133-soak-24h`; 5-minute checkpoint 1.015 MB/conn then
  post-burst plateau settled to 0.9819 MB/conn at the 15-minute checkpoint
  and 0.9807 at 2101s with a thin ~0.018 MB/conn margin, 0 errors/timeouts;
  a 960s host/VM suspend gap was detected and the run then ended early at
  ~1h30m when the OrbStack VM slept/restarted, so it is incomplete and
  gap-tainted, **not** a clean 24h result; preserved under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/out-24h/` and
  `out-24h-gap-tainted/`). **W139** hardened `soak_long.sh`/
  `linux_container_soak.sh` (`--dry-run`/`--status`/`--collect`, `--force`
  validation, metadata fallback, launcher delegation), added offline
  `scripts/soak/test_soak_long.sh` wired with `soak_report.py --self-test`
  into `script-dry-runs`, and started a clean wake-locked 24h 5k-idle Linux
  run (`w139-soak-24h-clean`) on current-main artifact base `b3fefa20a3`
  under host `caffeinate` (in progress; not a 24h PASS). **W145** adds a
  bounded weekly+manual `.github/workflows/soak-ci.yml` lane (default 10m
  1k idle + 64 active in a disposable `postgres:18` container with
  `soak_ci_report.py` report-only thresholds by default and `soak-report`
  artifacts; local Docker validation only, hosted dispatch pending; explicitly
  not a 24h/72h replacement). Evidence:
  `deploy/systemd/pgrust.env.example`,
  `docs/production/connection-memory-analysis.md`,
  `docs/production/idletail-5k-results.md`,
  `docs/production/soak-linux-results.md`.
- **psql format parity (W62/W65):** HTML, asciidoc, latex, latex-longtable,
  troff-ms formats plus `\H`/`\html`, `\T`, `\C`, `\f` implemented;
  84 unit + 46 integration tests pass and **313/313** comparison scripts are
  byte-identical to PG18.7 psql; remaining gaps are meta-commands/`-W`/pager.
- **Runtime matrix note:** GitHub-hosted `linux-regress` run 51001522995 built
  and tested on x86_64 Ubuntu runners via Docker (in addition to local arm64
  evidence), so Linux x86_64 build/live/SQL/isolation are validated in CI;
  hosted `release.yml` tag flow remains unexecuted (the W137
  `release-dry-run.yml` branch dispatch path is also locally validated only
  until first hosted run).
- **Concurrency quality gates (W69/W72/W73/W79/W83/W84):** `scripts/ci/concurrency-quality-gates.sh`,
  `scripts/pagepool-tsan.sh`, and weekly `.github/workflows/quality-gates.yml`
  wire 104 passing loom tests (W79 unblocked the `memledger`/`pgstat` static
  cone and promoted `latch`, `pg_barrier`, `pgrc_read`, the 43-model fast
  `runtime` subset, and `pgrc_write`) + 6 passing shuttle models (W73 fixed
  and promoted `shuttle_r1`), 27 passing Miri tests (`types_error` +
  `pg_errno` + `pg_qsort` + `secure_zero`, ~402 s dominated by `pg_qsort`),
  Docker ASan (`pg_qsort` 6 tests + `waiter` 26 pass / 1 ignored), TSan
  (`waiter`, 26 pass / 1 ignored), and W84 Docker pagepool TSan
  (`pagepool-tsan`, all 34 default targets / 109 test executions passing in
  126 s fresh container, no TSan reports; W84 fixed W83-F1/F2 and promoted
  `pagepool_suite_a` and `global_alloc`); local evidence is macOS arm64 host
  + Linux arm64 Docker, and hosted quality-gates run **51198760908** is green (later runs recorded in GOALS)
  with all extended lanes (104-test loom, 6-model shuttle, 27-test Miri,
  Docker ASan `pg_qsort`+`waiter`, TSan `waiter`+34-target pagepool; W89
  fixed the Linux x86_64 TSan TLS teardown failure after run 51079563893).
  Remaining exclusions (10 slow `runtime` loom models, slow pagepool loom
  tests, no Rust UBSan on 1.96.0, and pagepool TSan `realloc_guard`/ignored
  fault tests/mimalloc benchmarks) are recorded in
  `docs/production/concurrency-quality-gates.md`.

- **Code-level test health (W130/W132/W136/W138):** W136 resolved the documented
  pre-existing failures across `gravity_lowerv4` (641/641),
  `gravity_exec` (299 lib + 3 standalone + 150 suite), `gravity_hosts`
  (141 lib + all suites, including macOS physical-RAM caps and pool/reuse
  checks), `gravity_expr` (30 lib + 1 alloc + 76 suite) and
  `gravity_driver` (142 lib, 355/355 suite, listed standalone tests; macOS
  `mincore` resident checks and Linux-only reservation/`/proc`/std-Mutex
  gates). W138 then fixed the two remaining root causes: `gravity_abi`
  `HashBuild::max_cap()` now returns a dense `BUILD_PARTITION`'s own `cap`
  instead of the power-of-two table ceiling, making `gravity_driver --test
  spill` 14/14 green; `types_nodes` registers all 41 plan variants including
  omitted `WindowAgg`, `TidScan` and `TidRangeScan` with `as_plan()`/
  `with_plan_mut()` regression coverage, and W136's `raw::plan_of` helper and
  HashJoin cost mirror are removed from `gravity_exec` (exec 299 lib + 3
  standalone + 150 suite, `gravity_abi` 5 lib + 54 breaker + 65 suite + 3
  unwind, `types_nodes` 84, `gravity_lowerv4` 641, `gravity_hosts` 141 lib +
  suites, `gravity_decompose` 81 lib + 2 census + 7 histogram + 9 zero-alloc
  green). One unrelated pre-existing failure remains in
  `gravity_decompose_suite` (`procfacts_is_the_generators_output`: stale
  rustfmt-expanded generated `src/effects/procfacts.rs` vs generator chunking;
  fixed immediately by formatting `gen/procfacts.py` output through `rustfmt`,
  test passes); ratchet baseline unchanged and green.

## Follow-up workstreams (W13–W37)

| ID | Deliverable |
|---|---|
| W13 | Observability exporter/watcher layer (`postgres_exporter.yml`, `pgrust_metrics_watcher.py/.sh`) |
| W14 | Production docs index + freshness reconciliation (this index, GOALS, matrix, gap analysis, README pointer) |
| W15 | Nightly `script-gates` job; `script-lint`/`script-dry-runs` lanes |
| W16 | Proof ledger repair (211 duplicates removed, 44 PG18.6 catalog extras classified; `proofs-ledger` gate) |
| W17 | Security/panic static ratchet + baseline + `security-ratchet` lane |
| W18 | Documentation path gate `scripts/ci/check_doc_paths.py`, allowlist, restored `scripts/check.sh` shim |
| W19 | Nightly native PostgreSQL 18 reference drills (`scripts/ci/native-pg18-drills.sh`, `postgres:18`) |
| W20 | `pgrust.instance_aux` mTLS JSON→Prometheus bridge; admission-stats log metrics; alerts gap closure |
| W100 | Native read-only Prometheus text `GET /metrics` on the opt-in `pgrust.instance_aux` mTLS listener (`pgrust_instance_aux_*` gauges; local unit/compiled-e2e tests; no live Prometheus scrape yet) |
| W21 | Native PG18 fault-injection drill (`scripts/ops/fault_injection_drill.sh`) wired into nightly native drills |
| W22 | Reusable live pgrust harness (`scripts/ci/live-pgrust-drills.sh`) + `docs/production/live-verification.md` |
| W23 | macOS arm64 nightly static-gates workflow (`.github/workflows/macos.yml`) |
| W24 | macOS libc/portability fixes (12 Rust files) + `docs/production/macos-build-notes.md` |
| W25 | Live pgrust replication validation results (`docs/production/replication-live-results.md`) |
| W26 | Live pgrust upgrade/preflight validation results + logical-upgrade log-scan fix |
| W174 | Native PG18 <-> pgrust logical migration drill (`logical_upgrade.sh` native source + non-UTF8 early refusal; new `native_pg_migrate.sh` pgrust->native with `--globals`, columnar fail-closed default/`--convert-columnar-to-heap`, 26 offline tests wired into `script-dry-runs`) |
| W179 | Optional streaming OpenSSL AES-256-CBC encrypted logical backups (`.dump.enc` + ciphertext `.sha256`/`.meta`, no plaintext dump/temp, `--passphrase-file`/env never in argv/logs/meta), verified `--offsite-dir` copy + `offsite-manifest.tsv` + `--offsite-keep`, mixed plain/encrypted sidecar retention, and encrypted `.dump.enc` restore validation (checksum before decrypt, private temp cleanup, fail-closed negatives); 39 offline `test_backup_encryption.sh` cases wired into `script-dry-runs`; one native PG18 live roundtrip/offsite/retention/restore + 8 negatives (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w179-backup/`); scripts/docs only |
| W180 | Clean-host/systemd/supervisor containment live drill on 0.4-beta arm64 artifact: hardening templates live TLSv1.3+SCRAM/root refusal/permissions; 37/37 supervisor checks (SIGHUP, SIGTERM/SIGINT, SIGKILL crash JSON/JSONL backoff 1/2/2 + budget exit 1 + data recovery, stale/duplicate PID, timeout descendant SIGKILL, secret scan); real systemd 255 verify/security 4.1 OK/reload/kill-9 restart/StartLimit reset/clean stop; fixed duplicate-PID clobber and stop-timeout descendant/timer-sleep leaks; new `supervisor_live_drill.sh` + 20 offline tests wired into `script-dry-runs`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w180-supervisor/`; local single-container arm64 only (no real host/VM/OOM/power-loss/HA/fencing/extension isolation/x86_64/hosted CI) |
| W183 | Bundled psql client TLS/sslmode/conninfo/URI support: new `secure.rs` (safe rust-openssl `SslStream`, SSLRequest/direct ALPN, CA/CRL/cert/key/SNI, verify-full host/hostaddr name checks), `conninfo.rs` (libpq keyword/URI/service/env defaults + validation), SCRAM-SHA-256-PLUS/channel binding and sslcertmode=require; 4 new TLS integration tests + 123 unit/109 integration psql tests; Linux arm64 fast-profile psql validated **45/45** against W168 pgrust arm64 TLS server and **45/45** against official PG18.7 in `postgres:18 --network none` (COPY/pipeline/\dt/\d/\c reconnect, negatives); security ratchet clean; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w183-psql-tls/`; gaps `.pgpass`, GSSAPI/require_auth/multi-host, x86_64/release |
| W187 | Bundled psql client completeness: `.pgpass`/`passfile`/`PGPASSFILE` lookup with escapes/wildcards/0600 perms/precedence/`\c`; `-W`/server-request/`-w` prompting (pty echo-off), encrypted-key `sslpassword` prompt/fail-closed; CRL revocation live negative; `sslkeylogfile` 0600 NSS output; `\conninfo` TLS detail rows; multi-host lists/`connect_timeout`/keepalives/`target_session_attrs`; 127 unit + 116 integration psql tests; Linux arm64 fast-profile psql validated **61/61** new checks + **4/4** pty checks + W183 **45/45** against W168 pgrust arm64 TLS server and official PG18.7 in `postgres:18 --network none`; security ratchet clean; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w187-psql-client/`; gaps require_auth/requirepeer/GSSAPI/OAuth, load_balance_hosts=random, real standby live fixture, x86_64/release |
| W198 | Bundled psql `require_auth`/`requirepeer` (libpq-compatible `AuthPolicy` parsing/validation/enforcement, Unix-socket peer uid check, URI/env support): 135 unit + 117 integration tests; live Linux arm64 bundled psql **37/37 cases identical** to official PG18.7 psql on both official PG18.7 and W168 pgrust 0.4-beta servers; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w198-psql-auth/`; gaps GSSAPI/SSPI/OAuth/pass-through SCRAM keys, x86_64/hosted |
| W218 | Bundled psql `load_balance_hosts=random` (libpq-compatible conninfo/URI/service/`PGLOADBALANCEHOSTS` validation `disable`/`random`, per-attempt Fisher-Yates host/hostaddr/port tuple shuffle seeded from `pg_strong_random` via `pg_prng`, same order reused by `prefer-standby` pass2 and password retries, DNS address list shuffle, active host/port reporting): 137 unit + 118 integration tests, fmt clean, clippy no new warnings, security ratchet clean; Linux arm64 fast-profile psql live **24/24 PASS** vs official PG18.7 on two real PG18.7 clusters in `postgres:18 --network none`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w218-psql-load-random/`; remaining gaps GSSAPI/SSPI/OAuth/SCRAM pass-through keys, real streaming-standby/multi-A DNS live fixtures, x86_64/hosted |
| W184 | Systemd cgroup-v2 OOM memory-pressure + core-capture live drill on 0.4-beta arm64 artifact: private cgroupns writable delegated memory controller; MemoryMax=384M/MemorySwapMax=0 (MemoryHigh<max rejected after observing kernel throttling + pgrust warning); default 90% cancel guard rejected 512MB query in 0.67s with no OOM; forced child-generation kernel OOM (oom/oom_kill 0->1, peak 402,644,992/402,653,184) recovered via postmaster reinit in 0.92s with committed rows and no uncommitted row; fixed unit OOMPolicy=continue (default stop caused 90s TimeoutStopSec outage); forced memory.oom.group=1 whole-unit OOM restarted via systemd in 5.8s/NRestarts 0->1 with bounded cgroup + WAL recovery; file core `core.8413` mode 0600 sparse 99,483,385,856/12,120 KiB ELF removed after metadata, secret sentinel absent, pg_checksums 0 bad, healthcheck healthy, baseline restored; kernel `systemd-coredump` pipe blocked by container namespace (`core_pattern handlers not supported in namespaces`; sysctls restored/proved); new `oom_coredump_drill.sh` + 55 offline tests wired into `script-dry-runs`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w184-oom-coredump/`; remaining real host/VM/non-privileged systemd/AppArmor/SELinux, pipe systemd-coredump, x86_64/hosted CI, HA/fencing/extension isolation/power-loss/long soak |
| W192 | Userspace-NBD volatile-cache power-cut drill (`powerloss_nbd_drill.sh` + `nbd_powerloss_server.py`): real kernel NBD + ext4 + pgrust (W168 arm64) with FLUSH/FUA-honouring volatile cache; drop/tear/reorder single-scenario PASS (214 acked commits survived reorder), committed survive/uncommitted absent/WALGEN==CURRENT/offline pg_checksums 0 bad/e2fsck clean; modelled cache only, not physical/VM power loss; no KVM/qemu/dm-flakey, crashed-NBD-pid-not-freed and pg_checksums zero-segment gaps recorded; offline `test_powerloss_nbd_drill.sh` wired into `script-dry-runs`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w192-powerloss/` |
| W194 | `pg_checksums` all-zero future WAL segment discovery fix (W192 gap): trailing all-zero segments per timeline skipped/counted with diagnostic in FILE_REF/XACT/WALGEN scan and `--repair-walgen`; zero segment before initialized same-timeline segment = fatal `missing_records` gap; partially zero/nonzero bad-magic/wrong-length segments keep typed failures; W154 recycled stale-page resume unchanged; 72 CLI + 25 unit tests, fmt/clippy `-D warnings` clean; live Docker `postgres:18 --network none` native checksummed cluster normal `--wal-dir` PASS + synthetic trailing zero segment skipped rc=0; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w194-zero-wal/`; W192 NBD rerun with fixed binary/x86_64/hosted open |
| W199 | NBD power-cut drill rerun with W194-fixed `pg_checksums` on the W168 arm64 artifact: zero-WAL-segment delete workaround removed (retained all-zero trailing segment skipped/counted), corrupt-WAL copy negative, 18 offline tests; live drop/tear/reorder PASS (141 acked commits survived); `true_power_loss=false`/`production_supported=false`; docs `fault-injection-lab.md` §9 | run-drop/run-tear/run-reorder console logs, per-scenario `report.json`/`summary.txt`, `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w199-nbd-fixed/` |
| W219 | pgrust 0.4 source encrypted WAL + encrypted basebackup + PITR live validation on W199 arm64 artifact (`postgres:18 --network none`): extended `wal_archive_crypt.sh` to accept pgrust by-reference `.pgrc` archive parts, 134 WAL + 254 basebackup offline cases, 27 encrypted WAL/offsite entries (4 segments + `.backup` + 22 `.pgrc`), encrypted 24.85 MB basebackup + 0444 immutable offsite + verify PASS, local/offsite-fallback restore explicit `pg_verifybackup`, PITR T1/T2 pgrust targets (markers/4000-5000 columnar rows/MD5/timeline 2/pg_checksums), 18 fail-closed negatives, secret sweep; small-scale arm64 experimental only (`production_supported=false`, pgrust self-PITR gating unchanged, no AEAD/KMS/rotation/cloud WORM/x86_64/hosted CI); evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w219-pgrust-encrypted-pitr/` |
| W186 | SyncRep wait timeout/interrupt lost-wakeup fix: `WaitLatch`/`WaitLatchOrSocket` drain pending timeout handlers at entry before parking (old artifact 1/8 hang on 8000-savepoint `COMMIT PREPARED` `statement_timeout=1ms` with sync standby down; fixed 8/8 ~5-10ms), `SyncRepWaitForLSN` cancel cleanup on error; native PG18.7 vs pgrust matrix (normal commit statement_timeout ignored; cancel/terminate/disconnect/2PC timeout WARNING+local commit; timeout=0 blocks; checksum `7:c7c1a24dd67927e4f4d201563fad0fb4`); 27 latch + 10 syncrep tests, fresh arm64 dist artifact `c574af7f...d99e7`, main_main check/security-ratchet/doc-paths/script gates; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w186-syncrep-timeout/`; single-host arm64 only, no x86_64/hosted CI/production HA |
| W193 | SyncRep timeout/cancel C semantics wired into repeatable multi-container HA drill gate: `ha_multicontainer_drill.sh` `syncrep_timeout_semantics` stage (standby container network disconnect; normal sync commit `statement_timeout=500ms` ignored/blocked 1366ms then `pg_cancel_backend` local 53ms; `COMMIT PREPARED` 500ms warning+local 571ms; `5x` 8000-savepoint `COMMIT PREPARED` `statement_timeout=1ms` all warning+local 51..58ms no hang, waiters/prepared 0; cancel/terminate/client-disconnect; pre-resume primary 9/standby 0 rows, post-resume sync+row 930, rows checksum `10:fe4fcb72...` full `18:79782577...` matched, no silent ack); strict `experimental_report.py ha-multicontainer` `syncrep_timeout` block validation (old reports rejected); `test_ha_multicontainer_report.py` 17 tests (+2), `test_replication_drills.sh` 114 (+7); full live drill PASS 32s on W186 arm64 artifact tar `b12554f3...e97662` + validator PASS + cleanup 0/0/0; no Rust/workflow change; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w193-syncrep-timeout-drill/`; single Docker host/arm64 only, no x86_64/hosted CI/production HA |
| W206 | External fencing provider hook (`--fencing-command`/`--fencing-timeout`, safe env identifiers, fail-closed FENCE_UNCONFIRMED, bounded redacted evidence) + bounded failure detector (`--probe-interval-ms`/`--failure-threshold`/`--promote-timeout-ms`) + report-only/enforce-fail RTO/RPO SLA fields on the experimental single-Docker-host multi-container HA drill; validator validates optional new fields while keeping legacy reports valid; 24 Python + 122 offline tests; live external exit-1/timeout negatives + default container_stop regression + enforce-SLA fail-closed on W186 arm64 artifact, cleanup 0/0/0; still single Docker host/arm64, no built-in IPMI/cloud STONITH provider/consensus/multi-host validation/production SLA; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w206-ha-fencing-sla/` |
| W220 | External fencing hook (`--fencing-command`/`--fencing-timeout`, safe env, fail-closed FENCE_UNCONFIRMED, bounded redacted evidence, negative fence refusal) + failure-detector/RTO/RPO/SLA fields (`--sla-rto-ms`/`--sla-rpo-rows`/`--enforce-sla`, report-only default, fail-closed enforce) on experimental `ha_auto_failover_drill.sh` and `ha_quorum_drill.sh`; defaults preserve local process-stop/manual SIGSTOP; `experimental_report.py` validates optional W220 fields while keeping legacy reports valid; Python report tests quorum 20 (+7)/auto 23 (+6)/multicontainer 24, offline 136 (+14); live 8/8 on W186 arm64 artifact (external exit-1/timeout negatives, default local regressions with report-only SLA FAIL accepted, enforce-SLA exit 1/validator refuse, redaction clean); still single-host experimental, no multi-host/STONITH/consensus/production HA/SLA; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w220-ha-fencing-parity/` |
| W222 | Automated encrypted PITR cadence verification: `scripts/ops/pitr_encrypted_cadence.sh` wraps `basebackup_crypt.sh verify/restore` and `wal_archive_crypt.sh verify/fetch`, checks manifest age/RPO (`--max-age-seconds`/`--max-rpo-seconds`), supports separate local immutable-style basebackup/WAL offsites (`--offsite-dir`/`--wal-offsite-dir`, `--offsite-immutable`), runs a disposable native PG18 encrypted PITR drill with marker/row/checksum/SQL/timeline assertions and wall-clock RTO, writes atomic mode-0600 JSON/Markdown reports (`pgrust-encrypted-pitr-cadence-report-v1`) and append-only JSONL history (`pgrust-encrypted-pitr-cadence-history-v1`), and supports `--check`/`--dry-run`/`--verify-only`; `--verify-only` accepts W219 `.pgrc` entries (`wal_archive.pgrc_part_count`). Offline `scripts/ops/test_pitr_encrypted_cadence.sh` **209/209**; `deploy/backup/pgrust-pitr-encrypted-verify.service` and `deploy/backup/pgrust-pitr-encrypted-verify.timer` + `PITR_ENCRYPTED_*` env knobs; native PG18.7 `postgres:18 --network none` arm64 live: encrypted 24.66 MB basebackup + 0444 immutable offsites, 5 encrypted WAL entries (4 segments + `.backup`), verify-only PASS (age 8s/RPO 3s), full T1/T2 PITR PASS (timeline 2, RTO 2s each, recovery 1s each), 6 history lines (3 PASS/3 FAIL), 10 fail-closed negatives, secret sweep PASS, `systemd-analyze verify` PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w222-encrypted-pitr-cadence/`); native PG18 encrypted path only (`production_supported=true` scoped, pgrust-source encrypted PITR cadence remains gated/experimental), passphrase-only AES-CBC/PBKDF2 no AEAD/KMS/rotation, local 0444/append-only not cloud WORM/remote transport, timer not installed/fired, existing `pitr_drill.sh`/`pitr_cadence.sh` unchanged |
| W230 | Optional independent MAC key separation + operator KMS/HSM MAC-key unwrap hook for W226 encrypt-then-MAC paths (`mac_key_lib.sh`; `--mac-key-file` raw >=32 owner-only non-symlink or `--mac-kms-unwrap-command` + optional envelope file; `--mac-key-id`/fingerprint; key never argv/logs/meta/report) threaded through logical/WAL/basebackup/rekey/cadence/PITR scripts; derived W226 v2 unchanged, independent v3 domain-separated construction + authenticated `mac_key_source`/`mac_key_id` logical meta and v3 WAL/basebackup/immutable manifests; fail-closed on missing/wrong key, tampered source/id/ciphertext/metadata/MAC, v2/v3 mismatch; rekey preserves/recomputes and supports independent MAC key rotation (derived->independent refused); cadence reports/history `mac_key_source`/`mac_key_id`/`authenticated`/`mac_alg`; offline suites 70/89/175/308/323/61 PASS; arm64 `postgres:18 --network none` live independent-MAC logical/WAL/basebackup + cadence verify-only report/history + KMS MAC hook PASS, 20 fail-closed negatives, secret sweep; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w230-separate-mac-key/`; limits: still AES-256-CBC/PBKDF2 (no AEAD/GCM), operator-supplied key/hook (no built-in external KMS/HSM client), no automatic rotation, local 0444 not cloud WORM, prior gaps unchanged |
| W227 | Gated experimental pgrust-source encrypted PITR cadence in `scripts/ops/pitr_encrypted_cadence.sh` (`--mode pgrust --experimental-pgrust-pitr --pgrust-bin DIR`, exit 3 without gate; native default unchanged): pgrust artifact/share/`pg_checksums` validation, W219 `.pgrc` structural counts/bytes/files + `--expect-pgrc-archive-parts`, encrypted restore/`wal_archive_crypt.sh fetch` recovery into disposable pgrust target with pgrust identity/`pgrcolumnar`/markers/rows/checksum/SQL/timeline + stopped `pg_checksums --check`; reports/history `experimental=true`/`production_supported=false`/gate/`source_flavor=pgrust` (native fields preserved); 300/300 merged offline cases + arm64 `postgres:18 --network none` W199 pgrust-source live (merged W226 MAC rerun at `.../w227-pgrust-encrypted-cadence/merged-w226-mac/`) (27 encrypted WAL entries incl. 22 `.pgrc`, 24.85 MB encrypted basebackup + immutable 0444 offsites, verify-only PASS age 12s/RPO 4s, T1/T2 PASS RTO 2s/2s timeline 2/pgrust checksums, history 10 lines 3 PASS/7 FAIL, no-gate rc3 + 7 fail-closed negatives, secret sweep); evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w227-pgrust-encrypted-cadence/`; small-scale arm64 experimental only `production_supported=false`, native PG18 remains production, passphrase-only AES-CBC/PBKDF2 with W226 encrypt-then-MAC HMAC-SHA256 (no AEAD/GCM, no separate KMS/HSM MAC key/rotation), local 0444 not cloud WORM, timer not fired, no x86_64/hosted/scale SLA |
| W241 | Independent MAC key/KMS hook + pgrust 0.4 TLS/SCRAM + gated PITR integration: offline regression tests `test_basebackup_crypt.sh` 317 / `test_wal_archive_crypt.sh` 182 / `test_pitr_encrypted_cadence.sh` 341 (no script bug exposed); arm64 `postgres:18 --network none` live pgrust 0.4 TLS/SCRAM source with random 64-byte independent MAC key (v3 manifests) + KMS MAC unwrap hook (envelope/`MAC_KEY_ID`, key never argv/logs/reports): encrypted 32,778,272 B basebackup + 27 WAL entries at quiescence / 30 final (6 segments + 2 `.backup` + 22 `.pgrc` after KMS basebackup leg), verify/restore/fetch via CLI and `BASEBACKUP_MAC_*`/`PITR_ENCRYPTED_MAC_*` env, cadence no-gate rc3 + verify-only + T1/T2 PASS (`mac_key_source=independent`, `authenticated=true`, `mac_alg=hmac-sha256`, reports/history 0600, timeline 2, pgrust `pg_checksums --check`, RTO 3s/4s), 58 fail-closed negatives no target publish, secret sweep; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w241-independent-mac-tls-pgrust/`; limits: small arm64 single-container experimental gated pgrust `production_supported=false` (native PG18 production PITR path), passphrase-only AES-256-CBC/PBKDF2 + W230 independent MAC/KMS hook (no AEAD/GCM/built-in external KMS/HSM/cloud WORM/automatic rotation), temporary restore target Unix-socket trust, independent-MAC verify-only does not decrypt (wrong passphrase fails at restore/fetch/full drill), no multi-host/DNS/x86_64/hosted CI/scale SLA |
| W243 | Offsite/WORM provider contract + manager/local reference provider/fake WORM fixture: `docs/production/offsite-worm-provider-contract.md`, `scripts/ops/offsite_worm.sh`, `scripts/ops/offsite_worm_local_provider.sh`, `scripts/ops/test_offsite_worm_fixture_provider.sh`, `scripts/ops/offsite_worm_lib.sh`, `scripts/ops/offsite_worm_json.pl`, `scripts/ops/test_offsite_worm.sh`, docs (`backup-restore-pitr.md`, `{GOALS,README,verification-gaps}.md`, root `README.md`) | Offline `test_offsite_worm.sh` **300 passed** host + container; disposable arm64 `postgres:18 --network none --user postgres` (PG18.7/OpenSSL 3.5.10/Perl 5.40.1) generated real W203/W210/W214/W230 encrypted immutable offsite artifacts (basebackup v3 24,606,752 B, WAL 5 objects incl `.backup`, logical 1,616 B, independent MAC key id `w243-live-mac-1`), native offsite verify PASS, dry-run no writes, shipped/verified to local reference provider (worm_proven=false/NOT WORM warning PASS) and local fake/stub WORM fixture (COMPLIANCE + 30d retention + version_id/worm_proven true `--require-worm` PASS); negatives: local --require-worm rejected, tampered/missing remote, mode_none/expired/short/false_proof/malformed fail closed, overwrite conflict no overwrite/no journal success, partial failure stored=3/failed=1/skipped=1 run FAIL, journal/report/config modes 0600, secret sweep clean; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w243-offsite-worm-contract/`; limits: contract + local reference + local fake/stub WORM only (NOT cloud WORM; real AWS S3 Object Lock adapter/W244/owner credentials/live cloud/cloud certification not run), no remote transport in backup scripts, no deletes/retention expiry/automatic re-upload rotation, no verify-all edit, prior gaps unchanged |
| W248 | etcd-backed HA supervisor (`pgrust-ha`): new workspace crate `crates/bin/ha_supervisor`, strict owner-only 0600 JSON config, bounded etcd v3 HTTP/JSON client over std TcpStream+OpenSSL mTLS (CA/client cert/key, hostname/IP verification, TLS1.2+, failover, chunked/content-length parsing, auth password file/token re-auth, linearizable range/CAS txn, string/number int64 tolerance), lease term/leader/last_leader key model with monotonic terms and ambiguous-txn fail-closed, external fence direct-argv safe-env timeout with `FENCE_UNCONFIRMED`/`last_leader` restore, aux mTLS status/role/fence/promote flow, atomic mode-0600 `pgrust-ha-lease-v1` state writer, systemd watchdog READY/WATCHDOG/STOPPING (filesystem + Linux abstract), SIGTERM/SIGINT revoke/fence/standby exit 0, structured JSON logs no secrets; `docs/production/etcd-ha-supervisor.md`; 27 offline integration tests (fake etcd/mTLS aux/fence scripts/watchdog); real etcd v3.5.17 JSON/auth shapes probed; tests/clippy/fmt/workspace-deps/security-ratchet pass; **not production_supported**: no real hardware/cloud/SI fence validation, no live multi-node pgrust+real etcd failover/partition/soak/hosted CI, fencing provider correctness operator-owned |
| W245 | Real 3-VPS multi-host HA/fencing/rejoin lab (fresh x86_64 artifact from main `2e28f540c6`, TLSv1.3/SCRAM; VPS1 primary+witness1, VPS2 sync standby+witness2, VPS3 coordinator/client+witness3): baseline sync `vps2|streaming|quorum|1` + epoch1 3/3; real iptables high-port partition -> SQL timeout, W2+W3 epoch2 2/3, local-only 902 committed/sync 903 timed out no silent ack; negative fence FENCE_UNCONFIRMED no promote; real remote SSH process fence then promote VPS2 timeline 2 + acked rows preserved/RPO 0 + client retry 904 (57.23 s operator observation); witness reconcile 3/3/stale 0/3/NO_MAJORITY 1/3; VPS1 rebuild via official PG18 `pg_basebackup` TLS/SCRAM standby timeline 2, sync `ANY 1 (vps1)`, rows 905/906 both checksum `b1c06468...`; offline `pg_checksums` 954 files/2882 blocks/0 bad; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w245-vps-multihost/`; **still experimental** simplified Perl witness quorum (not Raft/Paxos/Byzantine), SSH process-kill fence (not STONITH/hardware/cloud fence), management SSH unpartitioned, small fixture, no HA soak/high-load/multi-region/power-loss/hosted CI, `production_supported=false` |
| W249 | Real 3-node etcd v3.5.37 HA coordination lab on VPS1/VPS2/VPS3 (VPS4 untouched): official release tarball/checksum verified + identical `etcd`/`etcdctl` SHA-256 installed under `/opt/pgrust-lab/etcd` as `pgrustlab`; TLS/mTLS CA + per-node server/peer certs (all 3 public IPs + localhost/127.0.0.1 SANs), auth/RBAC (root, pgrust `pgrust-ha` rw `/pgrust/`, CN `pgrust-controller`), passwords only remote secrets 0600; peer-restricted firewall (VPS1/2 iptables guard, VPS3 ufw allow peer IPs only; non-peer probes dropped, SSH unaffected); JSON gateway from VPS3 24/24 PASS (token, put/range, txn CAS success/failure, lease grant/keepalive/expiry/revoke, watch, permission/unauth negatives, root admin) + documented v3.5.37 auth+mTLS gateway quirks (empty-CN gateway cert + token; server cert clientAuth EKU) and simple-token re-auth caveat; gRPC/etcdctl auth matrix + TLSv1.3 verify PASS; quorum: vps3 etcd stopped -> 2/3 cluster linearizable put/read + lease keepalive/revoke OK, restart catch-up + 3/3 healthy; scripts `scripts/ha/etcd_lab_setup.sh`, `scripts/ha/etcd_lab_validate.sh`, doc `docs/production/etcd-ha-lab.md`, remote README; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w249-etcd-lab/`; cluster left running, test keys cleaned; gaps: lab only/no systemd persistence, one-node stop only (no 2-node no-quorum/firewall partition), simple unsigned tokens/no JWT, no cert rotation/CRL/HSM/KMS, no multi-region/soak, supervisor integration not yet run |
| W250 | Live pgrust HA gate + etcd supervisor integration on real 3-node etcd (W249 cluster; VPS1/VPS2 data nodes + VPS3 client; VPS4 soak untouched): fresh x86_64 `dist`+`main_main/full` artifact built locally from `main = 770d52d88d` in cached builder (`postgres` SHA-256 `08a2f2ad...`, `pgrust-ha` `4272101f...`); TLSv1.3+SCRAM pgrust + mTLS `pgrust.instance_aux` + `pgrust.ha_lease_file` (500 ms margin) + `pgrust-ha` (etcd JSON gateway empty-CN gateway cert + `pgrust` token, TTL 8 s/renew 2 s, ssh-pkill fence) live PASS: vps2 bootstrap term 1 epoch 1 no_previous_leader -> 0600 primary lease state -> aux promote expected_term=1 timeline 2, row 902; vps1 `pg_basebackup` TLS/SCRAM standby term 1 leader vps2; `SIGKILL` vps2 supervisor -> local lease gate fenced vps2 new writes at +5.79 s (probe last write +5.54 s, `FATAL: the database system is fenced`, no stale writes) before remote fence, vps1 acquired term 2 (+6.60 s), fence confirmed (+8.30 s), aux unfence/promote timeline 3 leader_ready (+8.83 s), etcd term=2 leader vps1 last_leader vps2 term1, row 903 and rows 900–903 intact RPO 0; vps2 rebuilt via `pg_basebackup` timeline 3 rejoin as standby with supervisor observed term 2 leader vps1, lease standby remaining 0, reads 4 rows, write rejected read-only, negative `POST /v1/promote expected_term=2` HTTP 409 `term_mismatch`; docs `docs/production/etcd-ha-live.md`, evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w250-ha-etcd-live/`; **not production_supported**: lab SSH pkill fencing (not STONITH/IPMI/cloud/hardware watchdog), no live fence-failure run, data nodes share the 3 etcd VPS (no separate witness/AZ/region), no network partition/clock skew/2-node etcd loss, no systemd/reboot/cert rotation/CRL/HA load soak/hosted CI; standby aux term null by design |
| W251 | Production-oriented HA deployment artifacts for the W247/W248/W250 stack: `deploy/ha/pgrust-ha.service` (Type=notify, NotifyAccess=main, WatchdogSec=45s justified against 500 ms poll/2 s renew/2500 ms request/3 s fence/3 endpoints; Restart=on-failure/RestartSec=5s/StartLimit 10 per 300 s, TimeoutStart/StopSec=30s, User/Group=postgres, ProtectSystem=strict/ProtectHome/PrivateTmp/PrivateDevices, NoNewPrivileges, empty CapabilityBoundingSet/AmbientCapabilities, RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6, MemoryDenyWriteExecute, ReadOnlyPaths=/etc/pgrust /opt/pgrust, ReadWritePaths=/var/lib/pgrust-ha only, StateDirectory=pgrust-ha 0700, ExecStart=/opt/pgrust/bin/pgrust-ha run --config /etc/pgrust/ha-supervisor.json, no inline secrets) + `deploy/ha/pgrust-ha-supervisor.json.example` (exact `pgrust-ha-supervisor-config-v1` fields, placeholder hosts/paths only, auth password file path only) + `deploy/ha/pgrust.ha.conf.example` (instance_aux=on mTLS, cluster/instance/incarnation, ha_lease_file `/var/lib/pgrust-ha/lease.state`, safety margin 500 ms, 0600/0700 ownership + include_if_exists notes) + `deploy/ha/README.md` (fencing command contract/examples, hardware RuntimeWatchdogSec/RebootWatchdogSec guidance, lab SSH pkill is NOT production fencing) + `scripts/ha/check_ha_units.sh` (static schema/unit/GUC checks, installed-state unit/config 0600 owner/state dir 0700/lease+auth 0600/TLS key/fence executable/placeholder checks, dry-run install helper that never creates active config) + `scripts/ha/test_ha_systemd_units.sh` (offline + optional disposable live systemd container drill) + `docs/runbooks/ha-production-deployment.md` | Offline tests **145 passed** host (**152** with real `pgrust-ha check` schema validation against generated fixtures; 0 failed), bash -n/shellcheck clean; live disposable privileged arm64 Docker `w238-systemd-prune:local` real systemd 257 with current-worktree arm64 `pgrust-ha` (endpoint loopback port 1, no etcd/aux): `systemd-analyze verify` PASS, `systemd-analyze security --offline=yes` PASS, enable/start active `READY=1`/`WATCHDOG=1` stable 3 s `NRestarts=0`, lease state `postgres:postgres 600` `pgrust-ha-lease-v1` role standby, `/proc` `NoNewPrivs=1` `CapEff/CapBnd=0`, graceful stop `STOPPING=1` exit 0 `shutdown_complete`, SIGKILL `Restart=on-failure` restart `NRestarts=1` ~5 s, journal secret sweep clean; `git diff --check`, doc-paths, script-lint, security-ratchet pass. **Still `production_supported=false`**: disposable container/loopback only, no real host/VM boot or live etcd/aux/failover in this drill, no real BMC/IPMI/cloud STONITH provider or destructive fence/hardware-watchdog power-cycle validation (W252 external provider work), no multi-fault-domain etcd placement, cert rotation/CRL, HA soak, SI certification or hosted CI; native PG18 remains source of truth |
| W252 | External fencing provider contract + hardened adapters for `pgrust-ha`: `docs/production/ha-fencing-providers.md`, `scripts/ha/fence_provider_lib.sh`, `scripts/ha/fence_provider_redfish.sh`, `scripts/ha/fence_provider_ipmi.sh`, `scripts/ha/fence_provider_ssh.sh`, `scripts/ha/fence-providers.example.json`, `scripts/ha/fence-providers.example.conf`, fixtures `scripts/ha/fixtures/fake_{curl,ipmitool,ssh}.sh`, `scripts/ha/test_fence_providers.sh` | Contract v1: supervisor direct-argv/no-shell/env_clear hook with exactly `PGRUST_FENCE_{CLUSTER,NODE,TERM,NEW_TERM,REASON}`; strict owner-only 0600 non-symlink JSON/key=value config (`pgrust-ha-fencing-providers-v1`, max 64KiB, owned by current user, credential/trust file refs only, unknown/duplicate/raw-secret fields rejected), node/cluster mapping, bounded timeouts, exit 0 only on confirmed fencing, idempotent already-off, fail-closed unknown node/missing config/tool/malformed/indeterminate state; TLS verification by default (`ca_file` or system trust, `--proto =https`, TLS1.2+, `insecure_tls` explicit lab-only opt-in default false); Redfish adapter uses curl `-K -` stdin basic-auth config (never argv), GET PowerState Off idempotent, POST `ResetType=ForceOff|PowerOff`, GET poll confirms Off; IPMI adapter uses `ipmitool -I lanplus -C N -E` with `IPMI_PASSWORD` only in child env, status/power off/verify `Chassis Power is off`; SSH adapter replaces lab ssh-pkill with `-F /dev/null`, `StrictHostKeyChecking=yes`, required non-symlink `known_hosts_file`, `IdentityFile` 0600, `BatchMode=yes`, `IdentitiesOnly=yes`, `ConnectTimeout`/`ServerAliveInterval`, allowlist-validated `pkill -KILL -u USER -x PROCESS` + `pgrep` absent verify; no secrets in argv/stdout/stderr/temp/logs. Offline `scripts/ha/test_fence_providers.sh` **188 passed / 0 failed** host and `postgres:18` container (fake `curl`/`ipmitool`/`ssh` stubs + temp dirs; env-clear contract, config/perm/symlink/unknown-node injection negatives, success/failure/timeout/indeterminate/idempotent paths, TLS options, auth stdin/env hash checks, canary sweep); `bash -n`/`shellcheck` clean; no `verify-all.sh`/workflow edits. **Not production_supported**: no real Redfish/BMC/IPMI/cloud/hardware fencing validation (fake stubs only), no cloud provider adapters, SSH adapter is process fencing not STONITH; provider correctness/dual control/audit/STONITH/SI certification operator-owned |
| W254 | Live HA fault injection on real 3-node etcd v3.5.37 (VPS1/VPS2 data + VPS3 etcd/client; VPS4 soak untouched; fresh W254 etcd CA/auth/token + peer firewall, `scripts/ha/etcd_lab_setup.sh` install EXIT-trap `tmpdir` bug fixed) using W250 x86_64 postgres + W252 hardened `fence_provider_ssh.sh` (strict known_hosts/dedicated key): (A) stop 2/3 etcd -> VPS2 `leader_verify_failed`/`leadership_lost`/`fence_local confirmed`, aux fenced, write `FATAL: the database system is fenced` (row 911 absent), VPS1 `fail_closed etcd_unavailable` no promote; restart quorum -> VPS2 term2 self reacquire `leader_ready`, row 912 OK; (C) firewall-blocked SSH fence + SIGKILL supervisor **exposed real safety bug**: acquire txn wrote `last_leader=self`, fence took ~13s > 8s lease TTL, restore CAS failed, next term4 skipped remote fence and promoted (VPS2 locally fenced, no dual write); fixed engine ordering (`last_leader` only CAS-updated after confirmed fence + lease/term/aux verification; acquire writes only term/leader; `FENCE_UNCONFIRMED` preserves old leader), regression test with lease-expiry-during-fence hook, fixed x86_64 `pgrust-ha` SHA-256 `504c783c...`; rerun: terms 2–8 all `fence_unconfirmed old_leader=vps2`, no promote; unblock SSH -> term9 fence confirmed, `leader_ready epoch9 term9 timeline3`, sync-acked rows 920/921 preserved + row 922 (RPO 0 small fixture), VPS2 postgres killed, etcd term9 leader vps1; (B) isolate VPS1 from etcd (stop local member + OUTPUT drop 2379/2380, 2/3 quorum VPS2+VPS3): VPS1 probe fenced +5.18s/21 fenced results/Connection refused after remote fence, supervisor `keepalive_failed`/`leadership_lost`/`fence_local`; VPS2 acquired term10 old_leader=vps1, fence confirmed, `leader_ready epoch10 term10 timeline4`, row 923 + rows 900–923 intact; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w254-ha-fault-injection/`, doc `docs/production/ha-fault-injection-live.md`; **not production_supported**: lab SSH process fence (not BMC/IPMI/Redfish/cloud STONITH), shared 3-VPS/no separate witness/AZ, no hardware watchdog/power-loss/disk-loss/restore/cert rotation/CRL/latency/clock skew/HA load soak/hosted CI; TTL 8s < blocked fence ~13s gives repeated fail-closed retries |
| W255 | Real macOS hardware power-loss HA lab (target Apple Mac mini Mac16,10 M4 10c/16GB macOS 27.2.1 no battery; controller MacBook Pro arm64; 3 arm64 etcd v3.5.37 Docker containers on controller TLS/mTLS+auth/RBAC; pgrust macOS arm64 debug from `main=3bb81cf` with Homebrew OpenSSL4 dylibs copied/patched to `@loader_path/lib` + ad-hoc re-sign; Mac mini ad-hoc outbound LAN EHOSTUNREACH worked around with controller→Mac mini SSH loopback tunnels; no smart plug → lab-only operator-attested manual marker fence provider, 30s TTL/90s fence timeout): user physically unplugged/hard-powered-off Mac mini primary (term23 timeline2, sync standby `controller|streaming|quorum`, writer acked seq 2..1091) → post-cut writes failed; marker @`1798601895586`; controller acquired term24 old_leader=mac-mini old_term23 @`1798601900809`, fence confirmed @`1798601901112`, leader_ready epoch24 term24 @`1798601901387`, promoted timeline3 (11:38:21.427 CST); rows count=1107 min1 max1107, missing 1..1091=0, writer2 acked 1092..1107 0 fail, RPO 0 for all 1091 acked rows (small sync fixture); etcd term=24 leader controller. Reboot/recovery: no pgrust auto-start, stale postmaster.pid (dead PID) + pg_control in production → old pgrust crash WAL recovery + clean stop → offline `pg_checksums --check` 955 files/2844 blocks/0 bad; old data 1091 rows max1091 timeline2 no 1092..1107. **Found & fixed real stale-lease restart safety bug**: pre-fix pgrust started alone with stale lease (`term=23 remaining=30000 updated_unix_ms` old) accepted connection/read + BEGIN INSERT ROLLBACK write probe while controller term24 primary (split-brain window); fixed W247 tracker to validate wall-clock freshness (`updated_unix_ms` future>1s invalid, age>=remaining Expired, subtract age before monotonic deadline, wall deadline on unchanged polls) + unit test `ha_tracker_wall_clock_rejects_stale_future_and_suspend_leases` (instaux lib 26 passed; init_small 22); fixed macOS postgres with same stale lease immediately fenced `HA lease expired (term=0 epoch=0)`, rejected read+write `FATAL: database system is fenced`, persisted aux fenced=1, checksums still 0 bad. Rejoin: old PGDATA preserved `pgdata-powerloss-old`; fresh `pg_basebackup` timeline3 to Mac mini; fixed pgrust standby streaming controller rows1107, write rejected read-only, aux standby fenced=false timeline3, supervisor lease standby term24 leader controller, negative promote expected_term24 HTTP409 term_mismatch; controller primary term24 stable. Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w255-macos-powerloss/`, doc `docs/production/ha-macos-powerloss-live.md`; **not production_supported**: one manual power-cut cycle only, no smart plug/PDU/BMC/IPMI/Redfish/cloud STONITH or hardware watchdog, operator-attested marker fence, macOS/APFS not Linux production FS, debug build+manual dylib patch, etcd all on one host, no checkpoint/large-DB/stress matrix, packet loss/clock skew/cert rotation/CRL/HA soak/hosted CI/external audit; native PG18 source of truth |
| W256 | HA data-plane + supervisor hardening: `init_small::instaux` publishes monotonic+wall lease deadlines and connection admission/statement/commit/prepare gates check both (`pg_clock::mono_ms`/`wall_us`) so clock jump/frozen monotonic clock cannot leave writes open before next aux tick; `instaux/src/ha.rs` parser bounds (`lease_ttl_ms <= 3_600_000`, `updated_unix_ms >= 0`) and stale primary lease adopts parsed term/epoch for fence reason (`HA lease expired (term=3 epoch=2)`) while standby remaining=0 keeps term null; new e2e `ha_primary_starting_with_stale_lease_is_immediately_fenced`; `pgrust-ha` check reports `fencing_timeout_may_outlive_lease_ttl` + plan warning for fence timeout >= lease TTL, and pre-`record_last_leader` failure paths skip redundant restore CAS (`restore=false`); validation instaux lib 26, init_small lib 22, ha_supervisor 28 integration, instaux e2e **14/14 PASS** (macOS arm64 debug binary + Homebrew PG18.7), clippy/fmt/doc-paths/script-lint/security-ratchet; code/e2e only, no new hardware run; runtime keepalive during long fence still open; pgrust HA remains `production_supported=false` |
| W257 | HA observability: `instaux/src/ha.rs` exposes `LeaseStatus` snapshot (`valid/block/role/term/epoch/remaining_ms/wall_remaining_ms`) to `/v1/status` `ext.ha_lease_*` (only when `pgrust.ha_lease_file` configured) and native `/metrics` 7 optional `pgrust_instance_aux_ha_lease_*` gauges; aux bridge parses the same ext fields; alerts `PgrustHALeaseInvalid` (valid=0 for 1m) and `PgrustHALeaseExpiring` (valid=1 remaining_ms<2000 for 30s) added (41 rules, 7 groups); dashboard row/panels 65-67 (67 panels, 112 targets, 36 native aux contract); `status_at` surfaces wall-deadline expiry; validation instaux lib **27**, monitoring unittest 17, dashboard validator/self-test, `test_observability_live_drill.sh` 13, promtool 3.17.0 check rules 41 + test rules SUCCESS, clippy/fmt/doc-paths/script-lint/security-ratchet; code/fixture/promtool only, no new live drill/hardware; supervisor/etcd metrics + long-fence keepalive + `pgrust-ha status` still open; pgrust HA remains `production_supported=false` |
| W258 | HA acquisition lease keepalive + pre-`leader_ready` re-verify: `crates/bin/ha_supervisor/src/engine.rs` starts an Engine-owned `LeaseKeepalive` background thread right after the acquisition CAS and runs it across external fencing, aux status/unfence, `POST /v1/promote`, and the promotion poll wait; dedicated `EtcdClient`, candidate-only `/v3/lease/keepalive` every `renew_interval_ms`, never writes lease state/etcd keys or calls aux; stop+join before failure cleanup/final checks/shutdown (RAII Drop), `acquire_keepalive` bounded stats log, spawn/client-init failure logs `acquire_keepalive_unavailable` and keeps fail-closed checks; before final primary state/`leader_ready`, after stopping the thread, synchronous final `lease_keepalive` (TTL > 0) + linearizable `verify_leader_and_term`, failure (`lease_expired_before_leader_ready`/`lease_lost_before_leader_ready`/`leader_key_lost_before_leader_ready`/`leader_verify_failed`) goes through `fail_acquired` (standby, local fence, revoke lease, no `leader_ready`); `tests/common/mod.rs` `MockAux::with_promote_hook`, `tests/leadership.rs` `Node::new_with_lease_ttl` + 5 new regressions (fence keepalive/no publish, fence timeout stops keepalive/fail-closed, promotion-wait keepalive, lease loss during promote, leader-key loss before `leader_ready`); validation **33 integration tests** (config/lease 5, etcd 4, fencing 4, leadership **16**, tls/aux/cli 4), fmt `--check`, clippy `--all-targets -D warnings`, doc-paths, script-lint, workspace-deps, security-ratchet, `git diff --check`; offline fake-etcd/mock-aux only, no new live slow-fence/promote/etcd-partition/hardware run; steady-state leader keepalive, supervisor/etcd metrics, `pgrust-ha status`, etcd ops remain open; pgrust HA remains `production_supported=false` |
| W259 | Single-node support matrix + read-only preflight: `docs/production/single-node-support-matrix.md` freezes the v0.4-beta single-node deployment shape and non-scope (PG18.6 compat/`PGRUST_FORMAT` v1, UTF8-only, systemd/supervisor baseline, `io_method=sync`/`max_stack_depth=60000`, bundled extensions/no C ABI, pgrcolumnar limits, native PG18 backup/PITR path, HA/standby excluded, release-tarball W260 gap); new `scripts/ops/single_node_preflight.sh` checks six pgrust binaries/share + exact `postgres --version`, official PG18 tools major 18/no pgrust, systemd + five backup service/timer/env baselines (rejects `WatchdogSec`, non-false `MemoryDenyWriteExecute`, inline secret `Environment=`, experimental pgrust PITR flags), optional `--backup-env` line parser without source/exec (file/secret owner+mode metadata, active secret-value keys rejected, no secret values/contents printed) and read-only `--data-dir` metadata (`PG_VERSION=18.6`, `PGRUST_FORMAT` fields, `global/pg_control` non-empty, `base/`/`pg_wal/`/`global/`, `standby.signal`/HA lease FAIL, `recovery.signal`/`postmaster.pid` WARN; never reads table/WAL/catalog data contents); `--strict`/`--json`/`--help`, exit 0/1/2; offline `scripts/ops/test_single_node_preflight.sh` **238 passed / 0 failed** wired into `scripts/ci/verify-all.sh --lane script-dry-runs`; `bash -n`, `shellcheck -S warning`, doc-paths, script-lint, `git diff --check`; backup/PITR runbook reconciled with shipped pgrust `pg_checksums`; preflight does not prove online encoding (UTF8 via `psql`/`preflight_upgrade.sh`), backup/RTO/PITR, fsync/power-loss, soak, audit/signing, or HA; release tarball still lacks `scripts/ops`/`deploy`/`docs/runbooks` and official PG18 tools (W260); pgrust stays `v0.4-beta` not production recommended, G0/G1/G2/G4 gates open; W265 correction: pgrust initdb writes PG_VERSION=18 (major marker), not 18.6 (`pg_compat_version=18.6` lives in PGRUST_FORMAT); W259 preflight/docs expectation corrected in W265 |
| W260 | Release tarball operator payload: `scripts/release/build_release.sh` now stages `scripts/ops/` (74 files), `deploy/` (43 files), and `docs/runbooks/` (7 files) beside the six binaries, `bin/share/`, and top-level docs; rejects payload symlinks and missing required preflight/systemd/backup/runbook files; normalizes dirs 0755, executables 0755, other files 0644; writes `BUILD_INFO.json` `payload_dirs: ["deploy", "docs/runbooks", "scripts/ops"]` and layout `bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}, deploy/, docs/runbooks/, scripts/ops/`; in-tarball `SHA256SUMS` covers payload. `scripts/release/smoke_release_tarball.sh` + both inline `.github/workflows/release.yml` smoke steps verify payload dirs/key files, `BUILD_INFO` layout/payload_dirs, payload checksum entries, absence of official PG18 tools, packaged `scripts/ops/single_node_preflight.sh --help`, and `--json --pgrust-dir <missing>` exit 1 with `tool: single_node_preflight.sh` and default `metadata.deploy_dir` resolving `<root>/deploy`. `scripts/release/assemble_release_assets.sh` validates `payload_dirs`/new layout and `MANIFEST.txt` notes operator payload + no official PG18 tools; `test_assemble_release_assets.sh`/`test_build_container_image.sh` fixtures updated (container runtime image still does not copy payload dirs); new `scripts/release/test_build_release.sh` **87 passed / 0 failed** (fixture git repo from real payload dirs + synthetic binaries/share: layout/modes/file counts/bytes, SHA256SUMS, BUILD_INFO, packaged preflight default deploy resolution, byte-identical rerun, missing/symlink payload negatives) wired into `scripts/ci/verify-all.sh --lane script-dry-runs`, `release.yml`, and `release-dry-run.yml`; docs updated (`README.md`, `RELEASE_CHECKLIST.md`, `docs/release/{process,release-artifact-validation,supply-chain-baseline,container-signing}.md`, `docs/runbooks/operations.md`, `docs/production/{single-node-support-matrix,README,GOALS,verification-gaps}.md`); `bash -n`/`shellcheck`/workflow/contract tests/verify-all lint/doc-paths/security-ratchet/`git diff --check` pass. **Limits:** offline fixture-only evidence — no real full dist tarball rebuild/upload/live tarball smoke and no hosted workflow run; historical W57/W157/W160/W166 tarballs are pre-W260 six-binary artifacts and not reused; official PostgreSQL 18 tools, `docs/production/`, and repo-only trees (`scripts/replication`, `scripts/ci`, `crates/`) remain unpackaged (some `scripts/ops` helpers still expect repo paths); pgrust stays `v0.4-beta`, `production_supported=false`, not production recommended; G0/G1/G2/G4 gates open |
| W261 | Real W260-payload tarball rebuild + packaged live smoke on macOS arm64: on clean `32d7a0a702ba4290cd8087e6a1041d3947812057` (docs-only commit on branch) ran native `dist` `main_main/full` build of all six binaries (`cargo build --profile dist --locked --offline --target aarch64-apple-darwin ... --features main_main/full`, `PGRUST_BUILD_ID=32d7a0a`, isolated `CARGO_TARGET_DIR` seeded by CoW clone of W166 `target/` cache — not cold — static RE2 2021-11-01 prefix + local `pkg-config` shim, `CARGO_INCREMENTAL=0`, rc 0 in 6m 46s / `real 406.52 s`); `scripts/release/build_release.sh` (no `--allow-dirty`, `dirty: false`, `source_date_epoch` 1798692037) packaged `pgrust-0.4-beta-macos-arm64.tar.gz` **35,358,482 B**, SHA-256 `b21b44effc6c5dcead761f4ea8672defc6ae4dc374ffd8086edd36f33f8c8e94` with **byte-identical rerun** (`cmp` OK), 748 B `BUILD_INFO.json` (SHA-256 `b54db98a6b82e9f09b46856e26abef38fdc7e9a7ebd7707e5e52a1a44674a936`) carrying `payload_dirs` + W260 layout; tar 1,056 members / 1,013 extracted files / 1,012 `SHA256SUMS` OK / payload 124 files (`scripts/ops` 74, `deploy` 43, `docs/runbooks` 7) / 79 executables / 0755 dirs / 0644 other files / 0 symlinks / 0 official PG18 tools; six Mach-O arm64 linking only system dylibs, linker ad-hoc signed; packaged `smoke_release_tarball.sh --version 0.4-beta --platform macos-arm64 --build-id 32d7a0a` PASS (`SMOKE_OK`: layout/payload/checksums/preflight default-deploy/official-tool absence, six `--version`/`--help`, `initdb`, `pg_controldata` 1800, `pg_checksums` 0 bad/version 1, live SQL/columnar `PostgreSQL 18.6 (pgrust 0.4-beta, build 32d7a0a) on aarch64-apple-darwin, 64-bit`, bounded `pg_waldump`, clean SIGINT); extracted `scripts/ops/single_node_preflight.sh --json --pgrust-dir <root> --pg-bin /Users/nx3/hb/bin` (official PG 18.7 on host, default `deploy` resolution, no `--deploy-dir`) exit 0: 22 PASS / 2 WARN (`backup_env`/`data_dir` omitted) / 0 FAIL, `tool: single_node_preflight.sh`; docs updated (`docs/release/{process,release-artifact-validation,supply-chain-baseline}.md`, `docs/runbooks/operations.md`, `README.md`, `RELEASE_CHECKLIST.md`, `docs/production/{single-node-support-matrix,README,GOALS,verification-gaps}.md`); evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w261-macos-w260-tarball/` and `docs/release/release-artifact-validation.md` §13. **Limits:** local macOS arm64 only, W166 target seed not cold, linker ad-hoc not Developer ID/notarized, no upload/tag/release, no Linux real W260-layout rebuild/smoke, no hosted Actions; official PG18 tools, `docs/production/`, and repo-only trees still unpackaged (some `scripts/ops` helpers still need repo paths); preflight/smoke do not prove online encoding via preflight alone, backup/PITR RTO/RPO, power-loss/fsync, active/72h soak, external audit, or HA; pgrust stays `v0.4-beta`, `production_supported=false`, not production recommended; G0/G1/G2/G4 gates open |
| W262 | Real W260-payload tarball rebuild + packaged live smoke on Linux aarch64/x86_64: from clean `cacf4547c72a2b7fe1dbb030bc2f513878c7d838` (docs-only branch) in digest-pinned Debian 12 builders (`rustc/cargo 1.96.0`) with `--network none`, read-only `/repo` checkout and isolated `CARGO_HOME`/`target` dirs (target seeded by CoW clone from W157/W160 caches — not cold; host `~/.cargo` untouched; disposable `w262-*` containers `--rm`, 0 left) built all six ELF64 binaries with `dist` `main_main/full` (`PGRUST_BUILD_ID=cacf454`, `real` 552.84 s aarch64 native / 803.84 s x86_64 under `linux/amd64` emulation, parallel wall 862 s, all 12 max `GLIBC_2.34`); `scripts/release/build_release.sh` (no `--allow-dirty`, `dirty: false`, `source_date_epoch` 1798694776) produced **byte-identical** reruns: `pgrust-0.4-beta-linux-aarch64.tar.gz` **36,739,563 B** SHA-256 `24cb35ca7f46d4b63ef4684fa054bba3547f255689d256000da1ce0e0b19c131` (`BUILD_INFO.json` 755 B SHA `d368e1e437861eeeaa6d0e85df4756d45f0013428a0c436c868fe7ef8ee9c770`) and `pgrust-0.4-beta-linux-x86_64.tar.gz` **39,590,690 B** SHA-256 `4ceead49ded71b13d98e1a1081b95a981ab0e4fb36b4f0aa5cc74bb2f480048b` (`BUILD_INFO.json` 753 B SHA `6c65bfa3cd2e5f62c57edbec41e3083c015f4012030be9a65dadc88fff65057e`); fresh source SBOM `cargo-cyclonedx 0.5.10` (1,942,179 B SHA-256 `0359c053d0b6ab6e740fa052431fb81de7b3f78e6b960d96606158f0e0249b1f`, CycloneDX 1.5, 1,046 components all in 1,162-package `Cargo.lock`) and `assemble_release_assets.sh --platform linux-aarch64 --platform linux-x86_64` + `--verify-only` + `SHA256SUMS` check PASS; per-tar 1,056 members / 1,013 files / 1,012 checksums OK / 124 payload files / 79 executables / 0 symlinks / modes 0755+0644 / 0 official PG18 tools; packaged `smoke_release_tarball.sh` `SMOKE_OK` in both `postgres` digest-pinned containers (`--network none --user postgres`, live SQL/columnar `build cacf454` on `aarch64-unknown-linux-gnu` / `x86_64-unknown-linux-gnu`) and root→`runuser` builder runs; extracted `scripts/ops/single_node_preflight.sh --json --pgrust-dir <root> --pg-bin /usr/lib/postgresql/18/bin` inside `postgres` (official PG 18.7 tools, default `deploy`) exit 0 on both: 22 PASS / 2 WARN (`backup_env`/`data_dir` omitted) / 0 FAIL, all 9 `tools.pg.*` + all 8 unit/env checks PASS; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w262-linux-w260-tarball/` and `docs/release/release-artifact-validation.md` §14. **Limits:** local Docker on arm64 host (x86_64 emulated, seeded caches), local `dist/` only 2 Linux platforms, no upload/tag/release/hosted Actions, no signing/notarization/provenance attestation, official PG18 tools and `docs/production/` still unpackaged (some `scripts/ops` helpers still need repo paths); preflight/smoke do not prove online encoding via preflight alone, backup/PITR RTO/RPO, power-loss/fsync, active/72h soak, audit, or HA; pgrust stays `v0.4-beta`, `production_supported=false`, G0/G1/G2/G4 gates open |
| W263 | Packaged operator-payload standalone audit + minimal fixes (on extracted W262 `linux-aarch64` tarball, `--network none` arm64 Debian 12 builder as non-root): pre-fix 28/30 `scripts/ops/test_*.sh` suites passed; fixed `scripts/ops/preflight_upgrade.sh` default share fallback to try `<root>/bin/share` before repo `crates/bin/initdb/share` (new `share-fallback` test case, `test_preflight_upgrade.sh` PASS), `scripts/ops/test_wal_archive_crypt.sh` 64-hex check made `mawk`-compatible (182 passed/0 failed), `deploy/ha/pgrust-ha.service` `Documentation=` trimmed to packaged runbook only (HA unit `check_ha_units.sh`/`test_ha_systemd_units.sh` + README/runbook updated to mark repo-only docs), repo-only Python contract tests (`scripts/ops/test_memory_views.py`, `scripts/ops/test_monitoring_dashboards.py`, one `deploy/monitoring/tests/test_dashboards.py` case) now emit explicit SKIP (exit 77 / JSON `status: SKIP` / unittest skip) when run from packaged layout lacking source inputs while repository checkouts keep full checks, and `deploy/monitoring/live_observability_drill.sh` drops host-specific artifact default (requires `--artifact-dir`/`PGRUST_ARTIFACT_DIR` for `--check`/`run`; docs/example neutralized, `test_observability_live_drill.sh` 13/0 asserts no `/Users/` in help). Re-run on overlaid unpacked tree: 29/29 packaged shell suites PASS (`test_single_node_preflight.sh` 238/0; `test_observability_live_drill.sh` 13/0), packaged Python SKIP semantics + `test_monitoring_dashboards.py --self-test` 10/0 + monitoring unittest `OK (skipped=1)`; `scripts/release/test_build_release.sh` extended **87→93 passed / 0 failed** with packaged standalone assertions; payload file counts unchanged (124: 74/43/7); local `verify-all.sh` script-lint/doc-paths/security-ratchet and `git diff --check` pass. **Limits:** audit/fixture-only — no tarball rebuild (W261/W262 artifacts retain pre-W263 payload), no shared CI/hosted run, no new signing/production/HA/data-safety claims; official PG18 tools, `docs/production/`, `scripts/replication/`, `scripts/ci/`, `crates/` still unpackaged and some helpers remain repo-only; `v0.4-beta`, `production_supported=false`, G0/G1/G2/G4 open |
| W264 | Rebuilt W260/W263/W264 payload tarballs + repo-only `scripts/release/check_packaged_payload.sh` (+ `test_check_packaged_payload.sh` 6/0, `test_build_release.sh` 94/0, `verify-all --lane script-dry-runs` PASS) from clean `755441d3c78d09b5de9d281e3933e45911cb5582` on 2027-01-01: fixed repo-only markdown links in packaged runbooks; no Rust/`Cargo.lock` change; `PGRUST_BUILD_ID=755441d`, `source_date_epoch` 1798777314, `dirty: false`, byte-identical reruns, CoW-seeded W262/W261 target caches (not cold). macOS arm64 native `real 710.22 s`: `pgrust-0.4-beta-macos-arm64.tar.gz` **35,361,001 B** SHA-256 `9630049794d1bfc094eab7e15ee452b9bf9f04f8ccfecbdd762d79611b48668d`; Linux Debian 12 builders `--network none` (aarch64 native `real 758.20 s`, x86_64 emulated `real 1171.72 s`, wall 1238 s, all 12 max `GLIBC_2.34`): aarch64 **36,740,222 B** SHA-256 `46c968b9873dfc7a6fb9e48febe4d5498c7d91b52bb01482d142bac5e8dc2ac0`, x86_64 **39,596,524 B** SHA-256 `272aae36809d89626528de43dcdb24b95c01f229ac1086dd0532084cee344788`. Each: 1,056 members, 1,013 files, 1,012 checksums OK, 124 payload files (74/43/7), 876 `bin/share`, 79 executables, 0 symlinks/mode errors/official PG18 tools; fresh `cargo-cyclonedx 0.5.10` source SBOM 1,942,179 B SHA-256 `fc9c00e80da8a1a9de689de2742014305e8ab9dd4b78fc05bda8a7d1d469d95e` (1,046 components); Linux `assemble_release_assets.sh`/`--verify-only`/`SHA256SUMS` PASS (`SHA256SUMS` SHA-256 `506953e55cbb99e8686f46946cc020accc914f5f3bbace4a7a4abc80a3bf141c`). Packaged smoke `SMOKE_OK` all three (macOS host; Linux `postgres` non-root `--network none` and root→`runuser` builders); extracted preflight 22 PASS/2 WARN/0 FAIL all three (Linux official PG18.7 nine `tools.pg.*` PASS, default `/opt/pgrust-extract/deploy`; macOS host PG18.7). New repo-only audit helper full Linux aarch64 41/0 and x86_64 41 passed / 0 failed (all 29 packaged shell suites + Python repo-only SKIP), macOS static 12/0. Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w264-rebuild-payload/`, `docs/release/release-artifact-validation.md` §16. **Limits:** local host/Docker only (x86_64 emulated, seeded caches, macOS linker ad-hoc not Developer ID/notarized), no upload/tag/release/hosted/signing/provenance, official PG18 tools/`docs/production/`/repo-only trees unpackaged (root README still references repo-only docs), some helpers repo-only; no production/HA/data-safety proof; `v0.4-beta`, `production_supported=false`, G0/G1/G2/G4 open |
| W265 | Online single-node preflight + real systemd PID1 single-node deployment/acceptance/backup/restart live drill: `scripts/ops/single_node_preflight.sh` adds opt-in `--online` read-only check (one `SELECT` batch via official PG18 `psql -X -w -A -t -F '\|' -v ON_ERROR_STOP=1`; 9 `online.*` checks: connection, version banner PostgreSQL 18.6/pgrust 0.4-beta, server_version 18.6/180006, UTF8 + zero non-UTF8 DBs, data_checksums=on, not in recovery, io_method=sync, max_stack_depth 60000/60000kB, pgrust.ha_lease_file unset; default host /run/pgrust:5432 user/db postgres, env/flag overrides; no password on argv, no credential output; JSON metadata `online`/`online_host`/`online_port`/`online_user`/`online_db`); fixes W259 `data_dir.pg_version` expectation from 18.6 to major marker `18` (18.6 compat lives in `PGRUST_FORMAT` `pg_compat_version=18.6`, matching `preflight_upgrade.sh`); `test_single_node_preflight.sh` **317 passed / 0 failed**. New repo-only `scripts/ci/single_node_systemd_drill.sh` + `test_single_node_systemd_drill.sh` (**74 passed / 0 failed**; wired into `verify-all.sh --lane script-dry-runs`, help updated to 317+74): root Linux systemd-PID1 container/VM drill installs tarball to /opt/pgrust (`--replace-install` required for existing tree), creates postgres user/0700 PGDATA, initdb, installs service/env + ephemeral 0600 secret metadata (contents never logged), offline strict preflight, systemd start + unit properties, online preflight, heap+pgrcolumnar tables, official PG18 `backup_logical.sh --encrypt none` + `restore_drill.sh --mode local`, SIGHUP, kill -9 crash-restart RTO, stop/start RTO, final `pg_checksums --check`, JSON report; `--preflight-script` overlay recorded in report metadata. Live disposable privileged arm64 Debian 13 container (systemd 257.13 PID1, `--network none`, official PG18.7, image `db1798deaaef...`) with W264 Linux aarch64 tarball (36,740,222 B, SHA-256 `46c968b9...dc2ac0`, `build 755441d`, pre-W265 payload) + W265 preflight overlay: **18 PASS / 0 FAIL** (`SINGLE_NODE_SYSTEMD_DRILL_RESULT=PASS`), offline preflight strict 37/0/0, start 222 ms (MainPID 1009), online preflight 45 PASS/1 expected WARN (`data_dir.running`)/0 FAIL with 9/9 online checks, version `PostgreSQL 18.6 (pgrust 0.4-beta, build 755441d) ... aarch64-unknown-linux-gnu`, heap 42/903 + pgrcolumnar 1000/1001000, backup 6,179 B/139 ms/mode 0600, native PG18 restore `RESTORE_DRILL_OK` 3,871 ms tables=2, SIGHUP same MainPID, kill -9 restart 5,709 ms `NRestarts=1` (post-backup row persisted 43/946), stop 39 ms + start 224 ms, pg_checksums 1,257 files/3,838 blocks/5 columnar/0 bad/version 1; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w265-single-node-live/`; disposable container removed. **Limits:** local privileged arm64 container only (not real host/VM/x86_64/hosted CI); W264 tarball is pre-W265 payload and the drill overlaid W265 preflight (W264 tarballs do not contain W265 changes); repo-only drill not packaged; restore is native PG18 logical restore (not pgrust, no PITR/WAL archive/encryption/offsite/production RPO/RTO claim); small fixture, no power-loss/fsync, workload/soak, HA/fencing, signing/audit/production proof; `v0.4-beta`, `production_supported=false`, G0/G1/G2/G4 open |
| W266 | Rebuilt W265-payload release tarballs + overlay-free systemd single-node drill: built macOS arm64 / Linux aarch64 / Linux x86_64 tarballs from clean commit `ebf0b68864` (`dirty: false`, `PGRUST_BUILD_ID=ebf0b68`, `source_date_epoch=1798786486`, isolated `CARGO_HOME`, seeded target caches, `--network none` Linux builders): macOS 35,367,295 B SHA-256 `b0158325...499df1`, aarch64 36,748,607 B `bbe24693...2cea2d6`, x86_64 39,598,129 B `1cec903c...de8cd65`; all 1,056 members, 1,013 files + 43 dirs, 1,012 in-tarball SHA256SUMS, 124 payload (74/43/7), 876 bin/share, 79 executables, 0 symlinks/0 wrong mode/0 official PG18 tools; byte-identical rerun `cmp` OK; `SMOKE_OK` all three (`build ebf0b68`), extracted preflight 22 PASS/2 WARN/0 FAIL against official PG18.7; W265 payload files blob-identical to build commit in every tarball (`single_node_preflight.sh` `7d5738e7...b71412`, `test_single_node_preflight.sh` `5733c1a8...4ccc4cde`, runbooks); source SBOM 1,942,179 B SHA-256 `f2f1e9af...a9979` (CycloneDX 1.5, 1,046 components; `Cargo.lock` unchanged 1,162 pkgs); assemble + `--verify-only` + `sha256sum -c` PASS (`SHA256SUMS` `86ceb0b9...14a4cf5`, `MANIFEST.txt` `af6f9620...ca695d`); `check_packaged_payload.sh` Linux aarch64 **41 passed / 0 failed**, Linux x86_64 **41 passed / 0 failed** (all 29 packaged shell suites incl. 317-case `test_single_node_preflight.sh` as non-root `tester`), macOS static **12 passed / 0 failed**. Repo-only `scripts/ci/single_node_systemd_drill.sh` reran in disposable privileged arm64 Debian 13 container (systemd 257.13 PID1, `--network none`, official PG18.7, `--replace-install`) against the W266 aarch64 tarball with **no `--preflight-script`** (`preflight_script_overlay: ""`, `preflight=bundled`, installed preflight SHA == repo `7d5738e7...`): **18 PASS / 0 FAIL** (`SINGLE_NODE_SYSTEMD_DRILL_RESULT=PASS`, `08:32:44Z`–`08:32:58Z`), offline preflight strict 37/0/0, start 221 ms (`MainPID=1008`), online preflight 45 PASS/1 expected WARN (`data_dir.running`)/0 FAIL with 9/9 online checks, version `PostgreSQL 18.6 (pgrust 0.4-beta, build ebf0b68) on aarch64-unknown-linux-gnu, 64-bit`, heap 42/903 + pgrcolumnar 1000/1001000, backup 6,179 B/180 ms/mode 0600 SHA-256 `3de5e9e0...f91644`, native PG18 restore `RESTORE_DRILL_OK` 3,289 ms tables=2, SIGHUP same MainPID, kill -9 crash restart 1008→2465 in 5,671 ms `NRestarts=1` (backup age 4,364 ms; post-backup row `43|946`), stop 117 ms + start 228 ms (`MainPID=2569`), `pg_checksums --check` 1,257 files/3,838 blocks/5 columnar/0 bad/version 1; bundled 317-case suite as `postgres` **317 passed / 0 failed** (suite must run non-root: preflight rejects root-owned fixtures). Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w266-rebuild-payload/` and `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w266-single-node-live/`; disposable container removed; repo W266 commit touches only repo-only docs so repository payload stays byte-identical to W266 tarballs. **Limits:** local host/Docker evidence only (x86_64 emulated, seeded caches, macOS linker ad-hoc), no upload/tag/release/registry/signing/notarization/provenance/hosted CI; official PG18 tools and repo-only trees unpackaged; drill is one local container small fixture (no real host/VM, power-loss/fsync, workload/soak, HA/fencing, or production proof); restore is native PG18 logical restore only; `v0.4-beta`, `production_supported=false`, G0/G1/G2/G4 plus 72h G3 soak gates remain open |
| W246 | Clean 24 h 3,000-idle Linux x86_64 VPS soak: local `dist`/`main_main/full` artifact from `2e28f540c6` (`postgres` SHA-256 `826de9ed...`), Ubuntu 24.04.3 VPS (2 vCPU ~3.8 GiB, unprivileged `pgrustlab`), default `soak_long.sh` (3,000 idle / 0 active / 10×30s ramp / 24h / 30s samples / 300s checkpoints, unchanged thresholds); **PASS** all 7 checks: 2,892 rows / 86,676 s, cadence `max_gap_s=31` / `missed_intervals=0` / `gaps=0`, 289 checkpoints, 0 errors/timeouts/cancels/sampler/server, RSS baseline 387.121 / peak 3,154.344 / steady 2,566.438 / end 2,187.988 MB, **0.7264 MB/conn** (limit 1.0; peak-delta 0.9224), slope **−3.428 MB/h** (R² 0.0860, 2,881 hold points), PSS peak 3,145.363 MB, clean shutdown; local `soak_report.py` re-analysis matches `summary.json`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w246-vps-clean-soak/`, doc `docs/production/soak-linux-results.md`; limits: 24h only (not 72h G3/5k/active/multi-run/hosted CI/signed release/native PG18 comparison), single VPS loopback; VPS4 temp resources/key cleaned |

| W242 | KMS/HSM keyring/key-rotation lifecycle: `scripts/ops/backup_keyring.sh` + `scripts/ops/test_backup_keyring.sh` (145 offline cases PASS), `docs/production/kms-hsm-key-rotation.md`, runbook/GOALS/README/verification-gaps/root README updates; non-secret owner-only `pgrust-backup-keyring-v1` TSV keyring (roles encryption-passphrase/kms-envelope/mac-key/mac-kms, active/retiring/retired, file/command refs, no secrets/commands in check/status/dry-run), read-only status, fail-closed verify-all mixed epochs (21/21 live artifacts PASS), batch local logical kms-envelope rekey-logical with optional MAC rotation (ciphertext/.sha256 unchanged, immutable refused, idempotent, rollback), safe retire guard/atomic keyring rewrite (refused while refs remain; safe fixture PASS; key material retained), 7 live negatives + secret sweep; arm64 `postgres:18 --network none --user postgres` real logical/WAL archive_command/basebackup epoch1->epoch2 (v3 manifests, immutable offsites, KMS/MAC hooks), reports JSON mode 0600 validated; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w242-keyring-rotation/`; limits: manual keyring/rotation no scheduler/expiry enforcement, no built-in external KMS/HSM/cloud client, AES-CBC/PBKDF2+W226/W230 MAC no AEAD/GCM, immutable/WORM not rekeyable in place, no cloud WORM/real HSM validation, single arm64 small container, prior gaps unchanged |
| W235 | Fixed a noexec-`/tmp` `restore_command` bug and live-fired the repo encrypted PITR service/timer under real systemd PID1: fixed a noexec-`/tmp` `restore_command` bug (`pitr_encrypted_cadence.sh` now invokes `restore_wal.sh` via `/bin/sh`; `test_pitr_encrypted_cadence.sh` 325/325) and fired the installed repo service/timer under real systemd 257 PID1 in a disposable privileged arm64 `postgres:18` container (native PG18.7 fixture with encrypted WAL/basebackup + local immutable 0444 offsites, ephemeral passphrase never logged; container-only rapid-fire timer drop-in, static `OnCalendar=*-*-* 04:10:00`/`Persistent=true` unchanged): timer-triggered PASS #1 (report/history 0600, full drill, timeline 2, RTO 1s/recovery 1s, age 11s/RPO 3s) + auto rerun PASS #2 + manual start PASS #3; wrong-passphrase and corrupt-basebackup timer runs failed closed exit 1 with FAIL report/history, timer stayed active/rescheduled (auto retry #5), no fixture mutation/secret leak; gated pgrust-source env (`--mode pgrust --experimental-pgrust-pitr --pgrust-bin ...`, W199 pgrust 0.4, 22 `.pgrc` parts, events=4000) also fired PASS #1/#2 (`experimental=true`, `production_supported=false`, RTO 4s/recovery 2s); evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w235-systemd-pitr-timer/`; limits: disposable privileged container/systemd not real host/VM, rapid-fire drop-in only in container, single-host arm64, no x86_64/hosted CI; passphrase-only AES-CBC/PBKDF2+W226 MAC no AEAD/KMS/cloud WORM; pgrust beta/gated experimental `production_supported=false`, native PG18 remains production. |
| W177 | Migration metadata closure: `logical_upgrade.sh`/`native_pg_migrate.sh` `--globals`/`--metadata` roles + DB/object owners/ACLs/comments/settings/publications live-validated both directions, secret-safe globals mode `0600`, fail-closed tablespace/slot/subscription guards; 38 offline tests; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w177-migration-metadata/` (`docs/production/upgrade-live-results.md` W177) |
| W197 | Migration fidelity tail: both scripts gain `--test-role-login USER:PASSFILE` (requires `--globals`; preserved-hash equality + live SCRAM login/wrong-password rejection, temporary `pg_hba` restored), `--update-extensions` + preflight extension `default_version` mismatch WARN, and `--pre-dump-check`/`--require-quiesced` per-DB snapshot recording/quiescence gate (not atomic); live-validated both directions native PG18.7 <-> pgrust 0.4 on W168 arm64 artifact (pgcrypto 1.3->1.4, hstore 1.4->1.8, data intact; quiesced/wrong-password negatives fail closed); 86 offline tests; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w197-migration-extupdate/` (`docs/production/upgrade-live-results.md` W197) |
| W191 | Migration tablespace mapping + replication plans: both scripts gain `--tablespace-map OLD=NEW --tablespace-dir NEW=ABS_DIR` (explicit placement/owner migration, fail-closed defaults) and `--slot-mode/--subscription-mode manifest --replication-plan FILE` (0600, conninfo redacted, never auto-copied); live-validated both directions native PG18.7 <-> pgrust 0.4 on W168 arm64 artifact incl. active-slot/extension-upgrade/SCRAM drills and negatives; 68 offline tests; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w191-migration-tablespaces/` (`docs/production/upgrade-live-results.md` W191) |
| W173 | Real v0.3.1 → v0.4 cross-version upgrade drill: built v0.3.1 `1bc8065fa9` `postgres` (SHA-256 `ca214f2a...fad1334`), live `postgres:18 --network none` preflight positive V1_MAGIC scan + read-only proof, direct v0.4 startup (legacy absent `PGRUST_FORMAT` accepted on ordinary data; v0.3 columnar refused `0A000`; pg_checksums refuses V1_MAGIC), `logical_upgrade.sh --all-databases` restored 3 DBs incl. v0.3 `pgrcolumnar` into fresh v0.4 (identical snapshots/sequences/views, new `pgrc_*` layout), failed partial-restore safety, v0.3.1 snapshot rollback, and same-format swap f1f6ea6 ↔ 43a5936 preserving marker/data; preflight legacy current-initdb WARN fix + offline tests wired into `script-dry-runs`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w173-upgrade/` (`docs/production/upgrade-live-results.md`) |
| W27 | Live short connection soak validation + child log-flush fix (`docs/production/soak-live-results.md`) |
| W28 | Experimental pgrust fault-injection results (`docs/production/fault-injection-pgrust-results.md`) |
| W29 | Linux live-smoke workflow (`.github/workflows/live-smoke.yml`) pending merge/execution |
| W30 | Isolation overlay runner (`scripts/regress/run-isolation-overlay.sh`) + live results (`docs/production/isolation-live-results.md`) |
| W31 | Live upstream SQL regression runner (`scripts/regress/run-sql-regression.sh`) + baseline (`docs/production/sql-regression-live-results.md`) |
| W32 | Fix `atanh(NaN)` and `EXPLAIN ANALYZE (never executed)`; live SQL subset 24/24 PASS |
| W33 | Retracted slow-isolation hypothesis (macOS host sleep, `docs/production/isolation-slow-tests.md`) |
| W34 | pgrust `psql -a/--echo-all` compatibility (`docs/production/sql-regression-live-results.md`) |
| W35 | Expanded SQL regression 112 tests: 97 PASS / 15 FAIL after `gin` retraction (`docs/production/sql-regression-expanded-results.md`) |
| W36 | pgrust `psql` core `\pset` support (null/format/border/expanded/tuples_only/separators; `boolean` passes with pgrust psql) |
| W37 | GIN "hang" confirmed host-maintenance-sleep false positive; `gin` passes ~9s with 0 diffs |
| W38 | `leader_tls` FREE-touch false positive fixed; `gravity_deps` debug regression test (`docs/production/leader-tls-investigation.md`) |
| W39 | D1018 join lowerer refusal fixed for volatile builtin kept-hash-build feeder; regression fixture/test (`docs/production/join-d1018-investigation.md`) |
| W40 | JSON stack-depth guard fixed (`json` regression PASS); `sysviews` `Caller tuples` divergence documented (`docs/production/json-sysviews-fixes.md`) |
| W41 | SQL regression triage + divergence policy input (`docs/production/sql-regression-triage.md`) |
| W42 | Linux clean-container fast-profile build + live smoke + saved artifact (`docs/production/linux-build-live-results.md`) |
| W48 | Linux `main_main/full` + `injection_points` feature policy and build evidence (`docs/production/full-feature-build-results.md`) |
| W49 | Linux full-feature 112-test SQL regression: 99 PASS / 13 FAIL (`docs/production/sql-regression-linux-full-results.md`) |
| W50 | Linux full 510-test isolation schedule: 510/510 on full + `PGRUST_TEST_MODULES=1` (`docs/production/isolation-linux-results.md`) |
| W53 | `docs/production/regression-divergence-policy.md`, `scripts/ci/linux-full-regress.sh`, `.github/workflows/linux-regress.yml` (hosted Actions disabled HTTP 422; W176 pins digest images, adds `--platform`, isolation libpq pin/rustup-cache fix, offline tests and local x86_64 evidence) |
| W43 | Linux supervisor kill-9/backoff/graceful drills + systemd-analyze verify; experimental pgrust PITR PASS after recovery-GUC fix (`docs/production/supervisor-live-results.md`, `pitr-pgrust-live-results.md`) |
| W111 | Explicit gated pgrust restore target in `pitr_drill.sh` (`--target-flavor pgrust --target-pg-bin DIR`), offline `test_pitr_drill.sh` (12 cases); live Linux arm64 pgrust self-restore PASS for `--target-time now` and `--target-lsn` + native default regression; corrupted-WAL/early-target negatives (`docs/production/pitr-pgrust-live-results.md`, `docs/runbooks/backup-restore-pitr.md`) |
| W116 | Gated `self-pitr` mode in `scripts/ci/live-pgrust-drills.sh` (default gate SKIP, `--experimental-pgrust-pitr` opt-in, narrow PG18 basebackup/verify/psql tool check); `test_pitr_drill.sh` extended to 29 cases; live Linux arm64 W109 artifact run PASS for fresh time-now, reused-basebackup LSN, and missing-segment/archive-failure/early-target negatives; gate/missing-tools runs `PASS_WITH_SKIPS`; not wired into live-smoke/PR gates (`docs/production/pitr-pgrust-live-results.md`, `docs/production/live-verification.md`, `docs/runbooks/backup-restore-pitr.md`) |
| W119 | Experimental `--concurrent-writer-sql`/`--after-target-sql` options in `pitr_drill.sh` (bounded writer loop during fresh `pg_basebackup`, fails without committed progress); `self-pitr` mode adds concurrent-writer-during-basebackup and small `pgrcolumnar` DML/flush/concat-compaction PITR scenarios; `test_pitr_drill.sh` 38 cases; live Linux arm64 W109 artifact run PASS (35 writer commits during basebackup, 39 pre-target rows recovered/post-target excluded; columnar 5 rows/sum 42.0, deleted/post-target absent, AM present); no pgrust Rust fix needed; not production evidence, not CI-wired (`docs/production/pitr-pgrust-live-results.md`, `docs/production/live-verification.md`, `docs/runbooks/backup-restore-pitr.md`) |
| W126 | Experimental `--source-guc NAME=VALUE` in `pitr_drill.sh` (gated/validated, source psql sessions only via PGOPTIONS; `source_gucs=N`); `self-pitr` mode adds extra-database/schema/sequence + concurrent DDL during basebackup/post-backup DDL and `pgrcolumnar` by-reference `pgrc_archive_parts` PITR with missing-archive-part negative; `test_pitr_drill.sh` 44 cases; live Linux arm64 W109 artifact run PASS (88 concurrent DDL/insert iterations, 92 pre-target rows recovered with post-target excluded, both added columns + sequence safety; 6 archived `.pgrc` parts fetched for 3-row/sum 6.0 recovery; missing `.pgrc` exit 1 with fail-loud `FILE_REF ... is not available`); no pgrust Rust fix needed; not production evidence, not CI-wired (`docs/production/pitr-pgrust-live-results.md`, `docs/production/live-verification.md`, `docs/runbooks/backup-restore-pitr.md`) |
| W142 | Sync replication hardening: `sync_replication_drill.sh` gains `--tls-scram` (disposable self-signed TLS/SCRAM, verify-full, pg_stat_ssl clients/walsenders/post-promote, no secret leak), `twophase_sync` (`PREPARE TRANSACTION`/`COMMIT PREPARED` SyncRep waits, dead-standby boundary), bounded `high_load_sync` (4x25=100 concurrent commits, latency/throughput/acked-row checksum); 23 offline tests; `experimental-live-drills.yml` `sync-rep` job + `workflow_dispatch` input `sync_rep`; `experimental_report.py` `sync-rep`/`sync-rep-tls` validators; live PASS on reused W140 Linux artifact (trust 10 steps + TLS 11 steps, TLSv1.3, cleanup LEFTOVER=0; not production HA/SLA, hosted pending) (`docs/production/replication-live-results.md`, `docs/runbooks/replication-failover.md`) |
| W141 | `pitr_drill.sh` timeline/promotion options (`--target-timeline`, `--expect-timeline`, experimental `--after-promote-sql`/`--promote-archive` reporting `promoted_lsn`/`timeline`); `self-pitr` adds multi-promotion timeline history 1->2->3 from one base backup and corrupted-archive-part/truncated-WAL/garbage-WAL/missing-timeline-history negatives; `test_pitr_drill.sh` 58 cases; live Linux arm64 W109 artifact run PASS 4/0/0 43 s + gate `PASS_WITH_SKIPS` + dry-run + 58/58 offline; no pgrust Rust fix needed; not production evidence, not CI-wired (`docs/production/pitr-pgrust-live-results.md`, `docs/production/live-verification.md`, `docs/runbooks/backup-restore-pitr.md`, `docs/production/GOALS.md`, `docs/production/verification-gaps.md`) |
| W154 | `pg_checksums --check --wal-dir` WAL `XLOG_SMGR_TABLE_DIR_GEN`/live `WALGEN` generation binding: decodes `RM_SMGR` info `0x80` (12B locator + 32B `WalGen`; other RMs/info skipped, malformed payloads rejected), binds each live table locator's WAL generation base/publisher chain to `dir/WALGEN` entries, CURRENT/manifest `prev_gen`/publisher, and `MANIFEST_RESERVED_WALGEN`; detects missing stamped `WALGEN`, stale/tampered/corrupt stamp, WAL generation ahead/behind, base/publisher mismatch, missing intermediate generation (`missing_generation`), allows legacy unstamped with no stamp/records and ignores absent-locator records; validates `WALGEN` text standalone; hardens WAL clean zero-tail handling for recycled stale pages and resumes later initialized contiguous segments after zero tail; adds `Columnar WAL generation records`/`Columnar WAL generations bound`/`Columnar WAL generations missing`/`Bad columnar WAL generations`; live Linux arm64 W149 artifact PASS (14 TABLE_DIR_GEN gen1..14 bound to WALGEN gen14/CURRENT manifest-14, PGDATA unchanged; missing/stale/tampered/corrupt WALGEN and WAL ahead/behind negatives exit 1; enable/disable `--wal-dir` rejected unchanged); synthetic tests clean/missing/stale/tamper/corrupt/legacy/other-RM-info/malformed/WAL ahead-behind-base-publisher/missing-intermediate/recycled-tail-resume/corrupt-current-page-tail; no WAL replay/repair/full column decode/streaming (docs + evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w154-pgchecksums-walgen/`) |
| W165 | `pg_checksums --check --wal-dir`/`--repair-walgen` offline commit-status awareness: new `xact.rs` classifies 64-bit publisher fxids from stopped primary `pg_xact` CLOG SLRU + shutdown `pg_control` `nextXid` full-xid reconstruction (full `BLCKSZ` page/missing/truncated/epoch-aliased/subcommitted unknown; clean-primary `DB_SHUTDOWNED` in-progress without `pg_twophase` file = crash-implicit abort; recovery/standby/prepared fail closed); provably aborted ahead `TABLE_DIR_GEN` records ignored and counted (`Columnar WAL aborted generation records ignored`/repair `WALGEN aborted WAL generation records ignored`, verbose note) while committed/in-progress/prepared/unknown ahead fail typed `missing_generation` with status reason, malformed/conflicting duplicates still fail, and `WALGEN`/CURRENT stamp binding unchanged; repair safe no-op/missing/corrupt rebuild vs unproven refusal zero writes; 60/61 CLI + 17 unit tests, fmt/clippy/security-ratchet pass; live Linux arm64 `postgres:18 --network none` real crash-killed uncommitted publish (gen 4..6 publisher 758 vs effective gen 3, `pg_xact` status 0) -> check PASS read-only 3 ignored/3 bound/0 missing/0 bad, repair no-op exit 0 ignored 3, committed/prepared/unknown copies exit 1 typed ignored 0, committed retry gen 6 PASS (`W165_LIVE_RESULT: PASS`); evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w165-walgen-offline/`; limits: no WAL commit/abort epoch correlation for standby/PITR in-progress, no offline `pg_subtrans` resolution, no true power-loss/dm-flakey, hosted Actions disabled |
| W188 | `pg_checksums --check --wal-dir`/`--repair-walgen` offline publisher status extended beyond stopped-primary CLOG: `DB_SHUTDOWNED_IN_RECOVERY` trusts explicit complete `pg_xact` committed/aborted (in-progress stays fail-closed); standard PG18 `RM_XACT_ID` commit/abort/prepare/prepared records decoded/validated during WAL scan (malformed -> `Bad WAL transaction records` exit 1 / repair refused) and conservatively correlated via `nextXid`/`oldestXid` full-xid window + post-`TABLE_DIR_GEN` LSN (+ primary checkpoint bound), supplementing missing/truncated CLOG and resolving prepared files while CLOG-vs-WAL/WAL-self conflicts fail closed; complete `pg_subtrans` parent chains resolve `SUB_COMMITTED`; verdicts/errors/verbose notes report `[evidence: CLOG\|WAL\|CLOG+WAL\|prepared-file\|none]`; unchanged safety/binding/zero-write repair; 68/69 CLI + 25 unit tests, fmt/clippy/security-ratchet pass; live Linux arm64 `postgres:18 --network none` crash fixture check PASS read-only 3 ignored CLOG + repair no-op, recovery-state committed/aborted/in-progress copies, synthetic prepared/pg_subtrans fail-closed/resolved cases, fresh explicit-rollback fixture real WAL abort record proved aborted with missing/truncated `pg_xact` WAL evidence, CLOG committed vs WAL abort conflict refused, WAL-only repair restored byte-identical effective `WALGEN` (`W188_LIVE_RESULT: PASS`); evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w188-pgchecksums-xact/`; limits: state-patched recovery copies not a separate live standby stop, recovery in-progress fail-closed, no full xid in WAL, prepared contents/partial pg_subtrans unparsed, true power-loss/dm-flakey/x86_64/hosted CI open |
| W200 | Real stopped pgrust hot-standby PGDATA `pg_checksums` validation: read-only `--check` accepts `DB_IN_ARCHIVE_RECOVERY` (state 5) with warning, mutating modes refuse; new `standby_pgchecksums_drill.sh` + 9 offline tests; live 11 checks + 7 negatives PASS (fast state 2, immediate/kill state 5, real replay rows, WALGEN/CURRENT=9, read-only hashes unchanged, corrupt/truncated/missing negatives fail closed); evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w200-standby-pgchecksums/`; single-host experimental (`production_supported=false`), x86_64/hosted open |
| W151 | `pg_checksums --check` live manifest/generation binding (no new options): when PGDATA has pgrcolumnar table dirs and `--pgrc-archive` or `--wal-dir` is given, validates CURRENT commit pointer (exists/decodes/names newest manifest), manifest generation chain (part filename/length/footer_off/rows/granule/band/grain/schema/locator vs header/footer, DV gen/len/crc triples, every live part referenced, bankstats/sections/stats-run/runrev ties), binds every validated archived/spooled columnar file to a live table file and CURRENT/held manifest (parts by identity/geometry plus publish-patch-aware header/footer comparison allowing pre-publish part_no=0; others exact content + filename/manifest reference), binds WAL `FILE_REF`s to live files in the referenced table dir via record masks, errors on missing/stale/corrupt CURRENT/manifest and unreferenced extra archive parts, adds `Columnar table manifest bindings`/`Columnar archive manifest bindings`/`Bad columnar manifest bindings`; standalone W144/W147 behavior unchanged without PGDATA columnar dirs/options; live Linux arm64 W128 artifact PASS (7 archive+WAL and 7 spool bindings, verbose binding logs, missing/corrupt/stale CURRENT, missing/swapped manifest, swapped part, unreferenced valid extra part, ignored `.partial`/history/backup, enable/disable rejection + archive SHA-256 unchanged); synthetic tests cover clean archive+WAL/spool, missing/corrupt/stale CURRENT, missing/corrupt manifest, swapped manifest/part, extra archive part, WAL table-dir mismatch, patch consistency; `.partial` segments remain ignored/documented; no repair/full column decode/streaming/WAL replay (`docs/architecture/format-and-upgrade-policy.md`, `docs/runbooks/upgrade.md`, `docs/production/verification-gaps.md`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w151-pgchecksums-manifest/`) |
| W147 | `pg_checksums --check` optional read-only WAL-assisted binding via repeatable `--wal-dir=DIR` (`--check` only; `--enable`/`--disable` reject it): scans exact `<24-hex>` WAL segments across timelines/contiguous runs/zero tails via `xlogreader`, decodes only `pgrc` `FILE_REF` records (`RM_PGRC_ID` `0xA0`), computes expected archive part/spool names from `(timeline, lsn, seg_size)`, requires/verifies referenced archive parts (when `--pgrc-archive` is given) or final/pending spool entries (otherwise) by `(spc, db, relnumber, file)`, length, and masked CRC (publish-time patch masks), logs clear per-reference errors and exits 1 on missing/mismatched entries, and adds `Columnar WAL references`/`bound`/`missing` + `Bad columnar WAL references` summary; non-columnar/other WAL records and unreferenced extra archive/spool files ignored for binding (still standalone validated), `.partial`/`.history`/`.backup` ignored; live Linux arm64 W128 artifact run PASS (7 archived `.pgrc` parts referenced by 7 `FILE_REF` records in archived segment, clean archive+WAL 7/7 bound 0 bad, shutdown `pg_wal` zero-tail scan exit 0, extra unreferenced `.pgrc` standalone pass, missing referenced part exit 1 missing/bad=1, swapped valid archive parts exit 1 length/masked-CRC mismatch, corrupted part byte exit 1 standalone+WAL failures, live spool+WAL 7/7 bound without archive, enable/disable with `--wal-dir` rejected with archive SHA-256 unchanged); synthetic tests for clean/missing/swapped/corrupt/multi-segment-multi-timeline/duplicate-dir/option validation; no WAL replay/live-manifest binding/full column decode/streaming (`docs/architecture/format-and-upgrade-policy.md`, `docs/runbooks/upgrade.md`, `docs/production/verification-gaps.md`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w147-pgchecksums-wal/`) |
| W144 | `pg_checksums --check` read-only archived pgrcolumnar part/spool validation: repeatable `--pgrc-archive=DIR` (valid `<segment>.<off>.pgrc` names, non-columnar files ignored), repeatable `--pgrc-spool=DIR` (final/pending entries, `.recv`/aux skipped), automatic `PGDATA/pg_pgrc_spool` scan, content recognition + `pgrc_format` decoders/CRC chains for part/manifest/sidecar/bankstats/sections/stats-run/runrev/rowid/segext/commit-pointer, `Columnar archive files scanned/skipped` + `Bad columnar archive files`, archive/spool options rejected by `--enable`/`--disable`; live Linux arm64 W128 artifact run PASS (heap+index+`pgrcolumnar` DML/compact + by-reference archive + `sort_runs=on`/`sorted_by` 16-part runpass producing 91 columnar files incl. `srun-47-0.pgrcr`/`runrev-49.pgrcv`/stats sidecars, 7 archived `.pgrc` parts and 7 live spool entries; default/verbose/archive/progress/spool-copy checks 0 bad; corrupt/truncated archive part and corrupt spool entry exit 1; enable/disable copy leaves 91 `pgrc_*` + archive files SHA-256-identical); synthetic tests cover archive/spool clean/corrupt/unknown/option-validation; no repair/full column decode/streaming/archive→manifest binding/missing-entry inference (`docs/architecture/format-and-upgrade-policy.md`, `docs/runbooks/upgrade.md`, `docs/production/verification-gaps.md`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w144-pgchecksums/`) |
| W150 | Sync replication cascade + repeated chain: `sync_replication_drill.sh` gains `--cascade` (primary -> sync s1 -> cascading s3; cascading walsender async-only `sync_priority=0` even with s1 sync names `s3`; acked rows reach s3; paused s1 replay blocks primary remote_apply on `SyncRep` while s3 receives received-not-replayed WAL; dead s3 does not block primary sync commits; s3 follows promotion to timeline 2) and `--promotion-chain` (rebuild s3 from promoted timeline-2 s1 via official pg_basebackup+verify, attach sync standby, acked rows `700..703`, promote s3 timeline 2->3 preserving acked rows/checksum, copied sync names block row 704 until cleared, TLSv1.3 across chain); report cascade/chain fields, workflow sync-rep trust/TLS/native flags + fail-closed validators, 34 offline tests; live reused W140 Linux artifact: trust 120 s soak 87,435 acked p50/p95/p99 3.389/6.397/9.413 ms, TLS 60 s soak 45,992 acked 3.117/5.974/8.908 ms, native 30 s soak 23,210 acked 3.018/5.064/7.055 ms, 0 errors; no Rust change/bug found; not production HA/SLA, hosted pending (`docs/production/replication-live-results.md`, `docs/runbooks/replication-failover.md`) |
| W167 | Real kernel network namespace/veth/`tc netem`/`iptables` DROP synchronous-replication partition drill: `scripts/replication/network_partition_drill.sh` (gated `--experimental-netns-partition`, default exit 3, `--check`, bounded cleanup, JSON report) + `scripts/replication/network_partition_image.Dockerfile` (digest-pinned PG18.7 + iproute2 6.15.0/iptables 1.8.11 nf_tables/nftables 1.1.3/procps 4.0.4) + `experimental_report.py netns-partition` fail-closed validator + 10 Python report tests + 11 offline tests (86 host/85 container) + gated `netns_partition` workflow input/job (actionlint PASS, hosted pending); feasibility probe: privileged OrbStack 7.2.12 aarch64 supports netns/veth/netem delay/loss/reorder/iptables-nft/nft DROP, `--user postgres --cap-add` has CapEff=0 and netns/veth denied; live reused W140 artifact PASS: baseline rows 100..119 checksum `20:090506...`, netem 25 ms bidirectional rows 200..219 checksum `20:8686b8...` latency avg 1.367 -> 54.934 ms (delta +53.567 ms, qdisc packets 47/63), iptables DROP blocks standby TCP + sync row 300 waits 1029 ms on `SyncRep` then cancel/local-only (C warning, no silent ack) + local-only row 301 while standby in recovery + walsender pid 1064 disconnect, restore new pid 1090 in 1054 ms/catch-up 11 ms, acked checksum `40:f1e6d8...` preserved, local-only `300,301` replicated `2:c71257...`, resumed rows 400/401 `2:538d20...` acked, final checksum `45:78929e...` 45 rows matched, cleanup complete, 15 tamper mutations rejected, no Rust fix; single-host namespaces in disposable privileged container only, not multi-host/auto-failover/sla; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w167-netns/` (`docs/production/replication-live-results.md`, `docs/runbooks/replication-failover.md`) |
| W171 | Long-soak cadence gap gate: `scripts/soak/soak_report.py` `sample_cadence` check (expected interval from metadata/`--expected-sample-interval`, default 0 missed intervals, post excluded, fail-closed missing/insufficient/non-monotonic, top-level `cadence` object), `soak_long.sh` checkpoints/`--collect` forwarding interval and `--status` warning/digest, thresholds unchanged; tests `test_soak_long.sh` 117 checks, `soak_report.py --self-test` 10 cases, `soak_ci_report.py --self-test` 6 unchanged; read-only W139 copy fails `sample_cadence` (`missed_intervals=681`, `max_gap_s=13349`, 3 gaps) while memory/slope/errors PASS; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w171-long-soak-cadence/`; remaining: W139 running old worktree automation final collect still gap-tainted/manual caveat, clean 24–72h wake-safe host rerun open |
| W176 | Cross-platform isolation closure + CI wiring hardening: `linux-full-regress.sh` digest-pinned image defaults/`--platform`, isolation `libpq5`/`libpq-dev` pin (`18.7-1.pgdg13+5`), rustup `CARGO_HOME` fix for registry-only caches, raw `sql`/`isolation` `--save-artifacts`, 38-check offline `scripts/ci/test_linux_full_regress.sh` wired into `script-dry-runs`; `linux-regress.yml` pinned env/`--platform`; `nightly.yml`/`verify-all.sh` updated; local Linux x86_64 and bounded macOS results + blockers in `docs/production/isolation-linux-results.md`, evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w176-isolation/`; hosted Actions disabled HTTP 422 |
| W170 | Experimental single-host automatic failover state machine characterization: `scripts/replication/ha_auto_failover_drill.sh` gated `--experimental-ha-auto-failover` default exit 3 no temp dirs/`--check`/bounded lease/renew/failure-timeout/`--report` reusing W140 artifact + PG18 tools; bounded `STABLE -> SUSPECT -> FENCING -> PROMOTING -> REJOIN` state machine with 3 localhost Perl TCP witnesses + renewal loop; negative B witness minority 1/3 + proxy partition renewal `NO_MAJORITY`, canceled SyncRep local-only row 902, epoch 2 promotion 1/3 `REFUSED NO_MAJORITY` (no fence/promote, standby recovery, no timeline 2), stale epoch 1 0/3 `STALE_EPOCH`; negative C epoch 2 majority 3/3 + injected fence-command failure `FENCE_UNCONFIRMED` refusal (no promote, old primary alive, no dual-write); positive A SIGSTOP primary/expired lease/partition -> SQL probe failure, 1000 ms bounded window, epoch 2 majority 3/3, **local process-stop fence only** (`fencing_kind=local_process_stop`, 2->0 procs, post-fence write probe rejected) BEFORE `pg_promote=t`, timeline 1->2, acked rows 900/901 checksum `2:850c...` preserved, local-only 902 absent, copied sync names cleared, row 904, no dual-writable, lab RTO 3634 ms (single-host observation, not SLA); rejoin wipes/rebuilds via official `pg_basebackup`+`pg_verifybackup` async->sync, rows 910..912 checksum `3:746c...`, final checksum `7:7d80...`; `experimental_report.py ha-auto-failover` fail-closed validator + 17 Python report tests + 97 offline host/96 container tests (`test_ha_auto_failover_report.py`, `test_replication_drills.sh`) + verify-all script-dry-runs wiring + gated `ha_auto_failover` workflow input/job (actionlint PASS, hosted pending); live PASS `postgres:18 --network none` (7 steps, 14 s, 14 tamper mutations rejected); localhost witness/local process-stop fencing only, `stonith_proof=false`, `production_fencing=false`, `production_supported=false`, not production HA/consensus/STONITH; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w170-ha-auto-failover/` |
| W181 | Experimental single-Docker-host multi-container HA + quorum + container-stop fencing drill: `scripts/replication/ha_multicontainer_drill.sh` + `scripts/replication/ha_multicontainer_node.sh` gated `--experimental-ha-multicontainer` (default exit 3 no temp/containers/networks/volumes; `--check` no Docker contact; bounded `--lease-ms`/`--renew-ms`/`--failure-timeout-ms`/`--timeout`; `--report`, `--keep`; no published host ports); isolated Docker bridge network with separate containers/PID/network namespaces for pgrust primary, sync standby, 3 Perl TCP witness containers (persistent volumes) and coordinator on local `postgres:18` (servers `postgres`, read-only pgrust artifact mount, container-local volumes); live PASS on W168 arm64 artifact: epoch 1 3/3, acked rows 900/901 checksum `2:630a...`, real `docker network disconnect` -> probe timeout, local-only row 902, row 903 blocked on `SyncRep` with no silent ack/commit, epoch 2 majority 3/3, automatic container_stop fence (`docker stop --timeout 5`, running true->false exit 0, write probe rejected `connect_failed_rc=2`) confirmed BEFORE `pg_promote=true`, timeline 1->2, acked checksum preserved/local-only excluded, copied sync names cleared, row 904, bounded client retry to standby container IP success attempt 2 (1 failed, 1686 ms), lab RTO 6326 ms (single-Docker-host observation only, not SLA); rejoin old primary container/volume removed and rebuilt via official `pg_basebackup`+`pg_verifybackup` async->sync (`received_tli=2`, final checksum `7:5875...`); negative B stop 2 witnesses -> renewal/promotion 1/3 `NO_MAJORITY`, stale epoch 0/3 `STALE_EPOCH`; negative C disconnected primary + injected container-stop failure with epoch 4 majority 3/3 -> `FENCE_UNCONFIRMED` refusal, no promote, old primary alive, standby rejects row 907, timeline unchanged, restore resumes sync; flags `experimental_ha_multicontainer=true`, `production_supported=false`, `automatic_failover=true` (exercised), `automatic_fencing=true`, `fencing_kind=container_stop`, `fencing_scope=local_docker_daemon`, `multi_host=false`, `consensus_simulation=true`, `stonith_proof=false`, `production_fencing=false`; `experimental_report.py ha-multicontainer` fail-closed validator + 15 Python report tests (`test_ha_multicontainer_report.py`) + 107 offline replication tests (`test_replication_drills.sh`) wired into `verify-all.sh --lane script-dry-runs`; default cleanup removed containers/network/5 volumes (0/0/0 leftovers, no host ports); live PASS + validator PASS + 15 report tamper mutations rejected; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w181-ha-multicontainer/`; single Docker host/local daemon only, not multi-host/physical separation/consensus/STONITH/production HA/SLA |
| W134 | Experimental weekly `.github/workflows/experimental-live-drills.yml` (build fast-profile artifact incl. `pg_controldata`/`pg_checksums`/`pg_waldump`; gated `self-pitr` in `postgres:18` with offline 44-case tests + default SKIP/exit-3 check; replication offline 13-case tests + default gate exit 3 + TLS/SCRAM promotion; HA split-brain; explicit NOT production evidence, fail-closed `scripts/ci/experimental_report.py` summary validation, reports/log artifacts) + offline PITR/replication self-tests wired into `verify-all.sh --lane script-dry-runs`; local workflow-step validation PASS on w125 Linux artifact + Docker postgres:18; hosted dispatch pending (`docs/production/live-verification.md`, `pitr-pgrust-live-results.md`, `replication-live-results.md`, `verification-gaps.md`) |
| W201 | `pg_waldump` live cross-verification (`scripts/ops/pgwaldump_crossverify_drill.sh` + `pgwaldump_crossverify.py` + 22 offline tests wired into script-dry-runs): native PG18.7 workload **15/15 probes byte-identical** (28,333 records) across official/candidate/bundled; pgrust pgrcolumnar workload 15/15 probes (26,926 records) candidate==bundled, official structural match with 21 declared pgrc/Storage extension diffs (0 unexpected); clean zero-tail bounded/unbounded PASS on both; candidate sha `72d9b064...b1fd53`; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w201-pgwaldump-crossverify/final/`; dump-level only (not WAL replay/recovery), x86_64/hosted open |
| W221 | Extended SQL regression batch3: `run-extended-sql-regression.sh` adds `--profile batch3` (6 batches / 20 additional tests disjoint from 112 policy baseline and W212/W216 67; 87 extended total; bounds 15..100 extended / 120 requested), default `all` includes all three profiles; offline `test_extended_sql_regression.sh` **158 passed**; live Linux arm64 Docker profile all extended **69/18/0** + prerequisite **12/4/0** (81/22/0 total) and profile batch3 **16/4/0** + 3/1 (19/5/0); batch3 failures plan-shape/unordered/parallel-carve only with 0 new errors, no Rust fix/allowlist/register/SQL/expected changes; `opr_sanity` left unselected (C `regress.so` helper); 19 of 233 upstream SQL tests remain unselected; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w221-sql-extended-batch3/` |
| W225 | Extended SQL regression batch4 (final): `run-extended-sql-regression.sh` adds `--profile batch4` (7 batches / 14 additional tests disjoint from 112 policy baseline and W212/W216/W221 87; 101 extended total; bounds 10..110 extended / 130 requested), static explicit-exclusion table for 5 non-runnable remaining tests with reasons, and full corpus accounting 112 baseline + 101 selected + 15 harness-excluded + 5 explicit = 233/233; offline `test_extended_sql_regression.sh` **208 passed**; live Linux arm64 Docker profile all extended **81/20/0** + prerequisite **14/6/0** (95/26/0 total), profile batch4 **12/2/0** + 2/2 (14/4/0); batch4 failures `copy2` (missing C-fixture `widget` from harness-excluded `create_type`) and `plpgsql` (1 EXPLAIN-only Gather-vs-Result hunk), `psql`/`event_trigger`/`event_trigger_login`/`publication`/`subscription`/`numa`/`tablespace` passed, no new value/error bug, no Rust fix/allowlist/register/SQL/expected changes; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w225-sql-extended-batch4/` |
| W202 | Semi-automatic apply of W191 migration replication plans: new standalone `scripts/ops/apply_replication_plan.sh` + offline `test_apply_replication_plan.sh` (**102 passed**) + live validation on native PG18.7 target/source (`postgres:18 --network none`): strict 0600/0400 plan/conninfo parsing, redaction (conninfo via stdin only, never argv/logs/report), slots-first idempotent create/skip/mismatch fail-closed, subscription create/owner/attributes with create_slot policy, check/dry-run/report-json; live physical+logical slots, enabled subscription replicated initial 3 rows + streamed row 4, idempotent skip 3, 4 negatives clean, no secret leak; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w202-replication-plan/`; still needs secrets file/resync + publisher cleanup, not production cutover certification |
| W153 | Current-tree full-feature extension PITR rerun (`afc16a8350` with W149 WALGEN): fresh Linux arm64 `--features main_main/full` fast-profile artifact (`postgres` SHA-256 `4818f186...`, all six binaries, 48 extension controls); `self-pitr --experimental-pgrust-pitr --require-library-extensions` PASS 4/0/0 (53 s) with `pgcrypto`/`hstore`/`uuid-ossp` versions + verify-SQL, WALGEN stamps present/recovered, intagg/LO/long-tx/tablespace/timeline/columnar/by-reference and negatives; gate PASS_WITH_SKIPS 3/0/1, dry-run, require-without-experimental exit 2, smoke 11/0/0, offline 79/79; no Rust fix. Workflow builds full features + checks extension controls and self-pitr passes `--require-library-extensions`; `experimental_report.py self-pitr` rejects skipped library extensions (accepts W153 full, rejects W149 default report); local actionlint/shellcheck/verify-all lanes pass; hosted Actions execution blocked (Actions disabled); evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w153-pitr-full/` (`docs/production/pitr-pgrust-live-results.md`, `docs/production/live-verification.md`, `docs/production/verification-gaps.md`, `docs/production/GOALS.md`) |
| W44 | Real ENOSPC + EIO fault injection in privileged Linux containers for native PG18 and pgrust (`docs/production/fault-injection-lab.md`); fsync still hardware-lab SKIP |
| W45 | Linux arm64 5k-connection short soak: 5k idle 2.31 MB/conn, 5k+64 active 0 errors (`docs/production/soak-linux-results.md`); 24–72h still open |
| W46 | Linux benchmark baseline vs PG18: geomean heap 3.38×, columnar 16.18×; noisy OLTP median 0.81× (`docs/production/benchmark-baseline-results.md`) |
| W189 | Bounded reproducible benchmark gate: `scripts/bench/bench_gate.sh`/`bench_runner.sh`/`bench_gate_report.py` (digest-pinned `postgres:18`, `--user postgres`, `--network none`, no ports, bounded timeout/iterations, report `pgrust-bench-gate-report-v1` JSON+MD+raw), golden query checksums/rows (`benchmarks/queries/expected-results/`, `expected-checksums.json`), local Observed arm64 smoke baseline (`benchmarks/baselines/linux-arm64-smoke.json`), 76 offline fixture tests wired into `script-dry-runs`, gated/manual `.github/workflows/performance-bench.yml` (actionlint/YAML validated, hosted pending); two live Docker runs on W168 artifact `f1f6ea6c2e` tarball `97b6218d...` (Run 1 pass; Run 2 noisy 35 skips + 8 report-only heap regressions; enforce replay exit 1); `docs/production/benchmark-baseline-results.md` W189 addendum, `docs/production/performance-gates.md`, external evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w189-bench/`; README ClickBench/ClickHouse/PGO claims still unverified; not production SLA, dedicated runner/x86_64 baseline/hosted run open |
| W47 | Online supply-chain baseline: initial 53 advisories + metadata fixes; `cargo-deny`/`cargo-audit` tooling + SBOM/signing plan (`docs/release/supply-chain-baseline.md`) |
| W52 | Dependency security remediation (37 packages bumped): cargo-deny + cargo-audit **all green**, 0 vulnerabilities/warnings/yanked |
| W54 | `.github/workflows/supply-chain.yml` weekly pinned cargo-deny/cargo-audit jobs; release workflow cargo-audit + optional `ENABLE_SBOM` CycloneDX scaffold (not yet run on Actions) |
| W93 | Release SBOM attachment + provenance attestations: required `source-sbom` artifact, `scripts/release/assemble_release_assets.sh` (+ offline test), least-privilege `attest` job with pinned `actions/attest-build-provenance`, `gh attestation verify` gate, SBOM in `SHA256SUMS`/`MANIFEST.txt`/draft release (local validation only; hosted release workflow still unexecuted) |

## Workstream status (W1–W12)

W1–W12 are merged, plus follow-ups W13–W19 and W23: observability exporter/watcher
(`deploy/monitoring/`), security/panic ratchet (`scripts/ci/security_ratchet.py`),
documentation path gate (`scripts/ci/check_doc_paths.py`), `scripts/check.sh`,
proof-ledger repair (`proofs/LEDGER-REPAIR-NOTES.md`), nightly native
PostgreSQL 18 reference drills (`native-pg18-drills`), and the macOS
Apple Silicon/arm64 nightly static-gate workflow (`.github/workflows/macos.yml`).
See `docs/production/verification-gaps.md` for current gap state.

| ID | Workstream | Delivered artifacts in this checkout | Remaining gaps / honesty status |
|---|---|---|---|
| **W1** | CI verification gates + asset/doc inventory | `.github/workflows/nightly.yml`; `scripts/ci/verify-all.sh`; `docs/production/verification-gaps.md` | Static/offline gates + native PG18 drills only; isolation runner absent (exit 78); live pgrust drills, full proofs/live crash-sim/fuzz/sanitizers/full workspace tests not wired; no GitHub Actions run result recorded here. |
| **W2** | Crash supervisor + systemd/ops packaging | `deploy/systemd/pgrust.service`; `deploy/systemd/pgrust.env.example`; `deploy/supervisor/pgrust-supervisor.sh`; `scripts/ops/supervisor_live_drill.sh`; `scripts/ops/test_supervisor_live_drill.sh`; `docs/runbooks/operations.md` | Scripts/docs present; W180 recorded clean-host systemd 255 + supervisor live drill in `docs/runbooks/operations.md` §13 (hardening TLS/SCRAM, 37/37 supervisor checks, real systemd reload/kill-9/StartLimit/stop, duplicate-PID + timeout descendant/timer-sleep fixes, 20 offline tests wired into `script-dry-runs`); single local arm64 container only, real host/VM/OOM/power-loss/HA/fencing/extension isolation/x86_64/hosted CI remain open. |
| **W3** | Backup/restore/PITR drills + runbooks | `scripts/ops/backup_logical.sh`; `scripts/ops/restore_drill.sh`; `scripts/ops/pitr_drill.sh`; `scripts/ops/test_pitr_drill.sh`; `scripts/ci/live-pgrust-drills.sh`; `docs/runbooks/backup-restore-pitr.md`; `docs/production/pitr-pgrust-live-results.md` | Requires official PostgreSQL 18 tools; pgrust source and target paths gated behind `--experimental-pgrust`; W43/W111 live pgrust results, W116 repeatable `self-pitr` harness mode (incl. missing-segment/archive-failure/early-target negatives; 29 offline cases), W119 concurrent-writer-during-basebackup + small `pgrcolumnar` scenarios (38 offline cases), W126 extra-database/DDL/sequence + by-reference `pgrc_archive_parts` scenarios (44 offline cases), and W141 multi-promotion timeline history 1->2->3 + corrupted `.pgrc`/truncated+garbage WAL/missing-timeline-history scenarios (58 offline cases), W143 SQL-only extension/large-object/long-transaction/tablespace scenarios (71 offline cases), and W146 library-backed extension PITR (`pgcrypto`/`hstore`/`uuid-ossp`, `--verify-extension`, `--require-library-extensions`) on a fresh `main_main/full` artifact (79 offline cases; WALGEN missing-generation mechanism found unwired, then wired/live-validated by W149), plus W153 rerunning that full-feature/`--require-library-extensions` PITR on a fresh current W149+ (WALGEN) `main_main/full` artifact (PASS 4/0/0 53 s, gate/dry-run/smoke, 79/79 offline; workflow now builds full features and requires library extensions; hosted Actions execution blocked), W152 adds WALGEN lifecycle/hot-standby/failover/recovery-negative drill (`scripts/replication/walgen_lifecycle_drill.sh`, 49 replication offline tests) on the W149 artifact, are experimental evidence, not production PITR; larger scale/other extensions/multiple tablespaces/multi-GB LOs/WALGEN hot-standby-scale/fsync/offsite/CI wiring remain **NEEDS-VERIFICATION**. |
| **W4** | Security baseline and threat model | `SECURITY.md`; `deny.toml`; `docs/security/threat-model.md`; `docs/security/hardening.md`; `deploy/security/pg_hba.conf.template`; `deploy/security/postgresql.hardening.conf` | Static baseline; online `cargo deny`/`cargo audit` not run here; `SECURITY.md` repo/contact placeholders; no external audit; TLS/auth templates not live-validated. |
| **W5** | Observability and alert baseline | `deploy/monitoring/healthcheck.sh`; `deploy/monitoring/alerts.yml`; `deploy/monitoring/queries.sql`; `docs/runbooks/observability.md`; W178 `deploy/monitoring/live_observability_drill.sh`, `live_observability_check.sh`, `tests/alerts_unit_tests.yml`; W217 `deploy/monitoring/dashboards/pgrust-overview.json`, `dashboards-provisioning.yaml`, `README.md`, `scripts/ops/test_monitoring_dashboards.py`, `tests/test_dashboards.py` | Source/catalog-inspected baseline in W5; W58/W101/W178 recorded live Linux Docker validation (healthcheck, watcher, exporter, Prometheus, opt-in mTLS bridge/native `/metrics`, 26 native + 10 SQL metric names, 39 rules promtool-tested including firing cases); W195 live node_exporter textfile/Alertmanager/standby; W217 dashboards statically validated only (no live Grafana). Still no always-on/SQL-backed built-in Prometheus exporter; alert metrics require operator-deployed external exporter/textfile/log pipeline; optional `pgrust.instance_aux` is off by default and mTLS-only; live Grafana rendering, recording rules, multi-host/clean-host deployment remain unvalidated. |
| **W6** | Replication/failover validation harness | `scripts/replication/preflight.sh`; `scripts/replication/logical_drill.sh`; `scripts/replication/physical_failover_drill.sh`; `scripts/replication/ha_splitbrain_drill.sh`; `scripts/replication/sync_replication_drill.sh`; `scripts/replication/test_replication_drills.sh`; `docs/runbooks/replication-failover.md`; `docs/production/replication-live-results.md` (W25/W125/W127/W140/W142/W148/W150) | W25 live macOS + W125/W127/W140/W142/W148/W150 live Linux evidence recorded (logical subscriber, physical streaming, experimental pgrust promotion/timeline bump/post-promote writes+checksums, bounded reconnect/stress, automated TLS/SCRAM drill, gated split-brain/fencing characterization with rebuild/cascade/injected-gap RPO/RTO, W140 synchronous replication priority/quorum/apply-pause/cancel/dead-standby/promotion RPO=0 and native PG18 primary -> pgrust sync standby, W142 sync TLS/SCRAM + 2PC SyncRep waits + bounded high-load 100 commits + experimental `sync-rep` CI job; W148 bounded soak + cross-flavor native PG18.7 standby; W150 cascade async-only sync standby + repeated timeline 1->2->3 promotion chain + 120 s trust / 60 s TLS soak; W163 adds `scripts/replication/ha_quorum_drill.sh` + `scripts/replication/quorum_witness.pl` experimental single-host quorum+fencing coordinator characterization (localhost witness simulation, fence-before-promote, rebuild/rejoin; 75 offline tests; 13 Python report tests); W167 adds `scripts/replication/network_partition_drill.sh` + `network_partition_image.Dockerfile` real kernel netns/veth/`tc netem`/`iptables` DROP partition drill (baseline/netem latency, blocked `SyncRep`/C cancel/no silent ack, local-only commit, walsender reconnect/catch-up, acked checksums; 86 offline tests + 10 Python report tests; live PASS in privileged disposable container; single-host namespaces only, not multi-host/auto-failover); W170 adds experimental automatic failover state machine (`ha_auto_failover_drill.sh`, local process-stop fencing only, refusals + fence-confirmed-before-promote + rejoin; 97 offline host/96 container tests, 17 Python report tests; live PASS); promotion remains gated/experimental, native PG18 remains source of truth; HA fencing/quorum manager/automatic failover, production sync HA, multi-host network load/soak/release/x86_64/CI wiring and advanced logical features remain open. |
| **W7** | Upgrade/format policy and migration tooling | `docs/architecture/format-and-upgrade-policy.md`; `docs/runbooks/upgrade.md`; `scripts/ops/preflight_upgrade.sh`; `scripts/ops/test_preflight_upgrade.sh`; `scripts/ops/logical_upgrade.sh`; `PGDATA/PGRUST_FORMAT` marker in `crates/backend/utils/init/miscinit/src/pgrust_format.rs` (written by initdb, checked by server/preflight/pg_combinebackup); read-only `pg_controldata` CLI in `crates/bin/pg_controldata` (package `pg_controldata_cli`, staged as `bin/pg_controldata` in release packaging/workflow config by W108); workspace `pg_checksums` CLI in `crates/bin/pg_checksums` (package `pg_checksums_cli`, staged in release tarballs W117); workspace `pg_waldump` CLI in `crates/bin/pg_waldump` (package `pg_waldump_cli`, sharing record formatting with `waldesc`, staged W120) | Policy + persisted format marker implemented with unit/offline tests; read-only `pg_controldata` CLI added with unit/integration tests and PG18.7 output comparison; workspace `pg_checksums` CLI implements offline `--check`/`--enable`/`--disable` with PG18-compatible options/messages, synthetic fixture tests, stock PG18.7 output/page/control comparison, and W124/W135 live Linux validation (fresh and heap+index+`pgrcolumnar` cluster PASS; W135 validates columnar format CRCs/structure, detects corrupt part/manifest and v0.3 `V1_MAGIC` files, and leaves columnar files untouched in enable/disable; W144 adds read-only `--pgrc-archive`/`--pgrc-spool` validation with live Linux pass on archived parts and spool entries plus corrupt/truncated negatives; W147 adds optional read-only `--wal-dir=DIR` WAL-assisted `FILE_REF` archive/spool binding and missing-reference detection with live Linux pass; W151 adds live CURRENT/manifest/part generation binding for archive/spool/WAL checks with live Linux pass); workspace `pg_waldump` CLI implements PG18 options/WAL decode/stats/save-fullpage with synthetic fixture tests, stock PG18.7 comparison, and W124 live Linux validation (bounded reads and clean zero-tail unbounded reads PASS; zero-tail exit 0 is a declared pgrust difference); W108 added release packaging/workflow staging + `--help`/`--version`/fresh-cluster smoke config (hosted release tag not run; full dist build not rerun here) and control-file CRC validation in `preflight_upgrade.sh` (uses `pg_controldata` when supplied/found, else built-in CRC32C probe with WARN; synthetic fixture + offline script tests pass); no live pgrust datadir preflight run with packaged tool recorded here; no upgrade drill from prior pgrust version or native PG18 executed here; pgrust-side upgrade runtime path **NEEDS-VERIFICATION**; no native `pg_upgrade`; no pgrust/native WAL cross-verification/replay drill. |
| **W8** | Connection/memory soak harness | `scripts/soak/connection_soak.sh`; `scripts/soak/soak_report.py`; `scripts/soak/soak_long.sh`; `scripts/soak/linux_container_soak.sh`; `scripts/soak/soak_ci_report.py`; `scripts/soak/test_soak_long.sh`; `.github/workflows/soak-ci.yml`; `docs/production/soak-and-connection-testing.md` | Harness/methodology + offline dry-run/status/collect/interrupt/report self-tests (wired into `script-dry-runs`); W145 adds bounded weekly+manual hosted soak lane (default 10m 1k idle + 64 active in disposable `postgres:18`, report-only analyzer thresholds by default, artifacts `soak-report`; locally validated in Docker, hosted dispatch pending; NOT a 24h/72h replacement); W133 added 24–72h wrapper/checkpoints/status/collect and in-container launcher and started detached 24h 5k-idle Linux soak `w133-soak-24h`, which was gap-tainted (960s host/VM suspend) and ended early (~1h30m) when OrbStack VM slept/restarted (output preserved under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w133-soak/out-24h/` and `out-24h-gap-tainted/`); W139 hardened the wrappers and started run `w139-soak-24h-clean` under host `caffeinate`; `pmset -g log` later proved Clamshell Sleep at 02:39:34Z–06:22:43Z (13,389s max sleep episode, 2 clamshell events; `max_gap_s=13349 missed_intervals~453`) despite caffeinate, so W139 is gap-tainted/incomplete (not a clean 24h PASS); W169 adds `scripts/soak/host_wake_guard.sh` preflight/watch/saved-log verification and offline `scripts/soak/test_host_wake_guard.sh` wired into `script-dry-runs` (owner must keep lid open on AC, manually `sudo pmset -a disablesleep 1`, or use a dedicated wake-safe Linux host before clean 24h/72h rerun); W246 adds a clean 24h 3,000-idle x86_64 VPS PASS (0.7264 MB/conn, -3.428 MB/h, 0 missed intervals, 0 errors; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w246-vps-clean-soak/`); 72h G3, active/5k Linux, multi-run/hosted CI, ≤1 MB target and RSS-creep gates remain open; runtime **NEEDS-VERIFICATION**. |
| **W9** | Columnar correctness hardening | `docs/production/columnar-readiness.md`; `docs/production/columnar-test-plan.md`; `crates/backend/access/pgrcolumnar/pgrc_qa/tests/dml_compaction.rs`; `crates/backend/access/pgrcolumnar/pgrc_qa/tests/pgrc_qa_suite.rs` | Read/source snapshot + new regression source; no Rust build/test completed (offline dependency fetch failed; rustfmt check only); SQL/concurrency/parquet/backup/PITR/replication/compaction/columnar runtime paths **NEEDS-VERIFICATION**; W215 later enabled MERGE and ON CONFLICT DO NOTHING on plain pgrcolumnar targets with unit tests and live SQL differential vs PG18 heap; ON CONFLICT DO UPDATE/arbiter and routed/partitioned/triggered MERGE remain refused/unclaimed. |
| **W10** | Extension/compatibility strategy ADR | `docs/architecture/extension-and-compatibility-adr.md`; `docs/compatibility-matrix.md`; `docs/production/ecosystem-gap-analysis.md` | ADR Option B is Proposed awaiting coordinator/product ratification; Phase 1 bundled-extension catalog not started; compatibility matrix keeps `To verify` statuses where no live run exists. |
| **W11** | Reproducible benchmark gate | `scripts/bench/reproducible_bench.sh` (v1.1); `scripts/bench/bench_gate.sh`, `bench_runner.sh`, `bench_gate_report.py`, `test_bench_gate.sh` (76 offline cases); `benchmarks/queries/fixture.sql`, `queries/`, `README.md`, `expected-checksums.json`, `expected-results/`; `benchmarks/baselines/linux-arm64-smoke.json`; `benchmarks/README.md`; `docs/production/performance-gates.md`; `.github/workflows/performance-bench.yml` (W189) | W189 implements a real bounded local Docker gate with fail-closed correctness/report checks, local Observed reference baseline, offline tests wired into `script-dry-runs`, and gated/manual workflow config (locally actionlint-validated; hosted dispatch pending). Two live arm64 Docker runs recorded (Run 1 pass; Run 2 shared-host noisy/report-only; enforce replay fails) in `docs/production/benchmark-baseline-results.md`; baseline is not a production SLA; dedicated pinned runner/calibrated rolling baselines/x86_64/hosted run/full ClickBench/TPC-H/TPC-DS/TPC-C/ClickHouse/PGO reproduction remain open; README performance claims remain **unverified**; pgrust full benchmark runtime path **NEEDS-VERIFICATION** beyond local arm64 synthetic smoke. |
| **W12** | Release engineering/supply chain | `.github/workflows/release.yml`; `scripts/release/build_release.sh`; `scripts/release/generate_sbom.sh`; `scripts/release/assemble_release_assets.sh`; `scripts/release/test_assemble_release_assets.sh`; `docs/release/process.md`; `docs/release/supply-chain.md`; `RELEASE_CHECKLIST.md`; `CHANGELOG.md` | Workflow/docs/script scaffold present, not run here; draft-only release flow; W93 wired required source SBOM attachment + pinned provenance attestation/verification in workflow config (local tests only; hosted run unexecuted); macOS Developer ID signing/notarization, container SBOM/provenance, Docker publish/digest automation, tuned/PGO artifacts, remaining Action SHA pinning, and glibc-floor verification are TODO/blocking for GA; `README.md` artifact matrix drift documented. |

## Documentation map

### Production, architecture, and design

- [`docs/production/GOALS.md`](GOALS.md) — goals, exit gates, W1–W12 backlog,
  and "Current status (after W1–W12)".
- [`docs/production/verification-gaps.md`](verification-gaps.md) — W1 baseline
  inventory of what is runnable and known verification gaps.
- [`docs/production/single-node-support-matrix.md`](single-node-support-matrix.md)
  — W259 frozen single-node deployment/support boundary, W265 `--online`
  read-only live preflight, `PG_VERSION=18` correction, and one local
  disposable-container systemd deployment/acceptance/backup/restart drill
  (`scripts/ci/single_node_systemd_drill.sh`, repo-only) with its limits;
  W266 rebuilt all three platform tarballs from clean commit `ebf0b68` so
  the packaged preflight/runbooks are W265 content and reran the drill
  without the preflight overlay.
- [`docs/production/regression-divergence-policy.md`](regression-divergence-policy.md)
  — W53 policy for the 13 remaining SQL regression divergences, feature policy,
  tie-normalized comparison guidance, and CI classification rules.
- [`docs/production/ecosystem-gap-analysis.md`](ecosystem-gap-analysis.md) —
  ecosystem gaps vs production PostgreSQL expectations (W10, freshness-updated).
- [`docs/compatibility-matrix.md`](../compatibility-matrix.md) — compatibility
  matrix with explicit `To verify` statuses (W10, freshness-updated).
- [`docs/production/soak-and-connection-testing.md`](soak-and-connection-testing.md)
  — connection-scale/memory soak harness and methodology, W139 Clamshell
  Sleep gap root cause, and W169 host-awake guard usage (W8/W139/W169).
- [`docs/production/columnar-readiness.md`](columnar-readiness.md) — W9
  pgrcolumnar readiness snapshot (read/source analysis, not execution).
- [`docs/production/columnar-test-plan.md`](columnar-test-plan.md) — W9 test
  plan and exact commands.
- [`docs/production/performance-gates.md`](performance-gates.md) — performance
  gate procedure, W189 bounded gate/baseline policy, and unverified README
  claim audit (W11/W189).
- [`docs/architecture/extension-and-compatibility-adr.md`](../architecture/extension-and-compatibility-adr.md)
  — ADR-0001 extension/compatibility boundary (Option B proposed).
- [`docs/architecture/format-and-upgrade-policy.md`](../architecture/format-and-upgrade-policy.md)
  — format, versioning, and upgrade policy (W7).
- [`docs/design/carve-ratifications.md`](../design/carve-ratifications.md) —
  ratified product carves (including UTF8-only §11 Addendum).
- [`docs/design/connection-scaling.md`](../design/connection-scaling.md) —
  connection-scaling design and measurements.
- [`docs/conformance/tie-ordering.md`](../conformance/tie-ordering.md) — tie
  ordering conformance notes.
- [`docs/fuzzing/rulings.toml`](../fuzzing/rulings.toml) — fuzzing rulings.
- [`docs/no-drop.md`](../no-drop.md) — no-drop project note.

### Runbooks

- [`docs/runbooks/operations.md`](../runbooks/operations.md) — deployment
  baseline, systemd/supervisor, crash artifacts, health checks, handoff.
- [`docs/runbooks/backup-restore-pitr.md`](../runbooks/backup-restore-pitr.md)
  — logical backup, restore drill, native PG18 PITR drill, rollback tree.
- [`docs/runbooks/upgrade.md`](../runbooks/upgrade.md) — in-place same-format
  swap vs logical dump/restore upgrade, cutover, rollback.
- [`docs/runbooks/observability.md`](../runbooks/observability.md) —
  healthcheck, SQL stats, `pgrust.instance_aux`, alerts, response playbooks.
- [`docs/runbooks/soak-host-wake-guard.md`](../runbooks/soak-host-wake-guard.md)
  — clean 24–72h soak host awake preflight/guard/log verification and W139
  Clamshell Sleep incident/owner requirements (W169).
- [`docs/runbooks/replication-failover.md`](../runbooks/replication-failover.md)
  — physical/logical replication topology, drills, rebuild, data-loss boundary.

### Security and release docs

- [`SECURITY.md`](../../SECURITY.md) — vulnerability disclosure policy
  (beta best-effort, placeholders noted).
- [`docs/security/threat-model.md`](../security/threat-model.md) — W4
  repository-derived threat model.
- [`docs/security/hardening.md`](../security/hardening.md) — operator hardening
  checklist.
- [`deny.toml`](../../deny.toml) — cargo-deny configuration.
- [`docs/release/process.md`](../release/process.md) — release runbook and
  artifact matrix (W12 scaffold).
- [`docs/release/supply-chain.md`](../release/supply-chain.md) — supply-chain,
  SBOM, provenance, reproducibility, signing, AGPL plan.
- [`RELEASE_CHECKLIST.md`](../../RELEASE_CHECKLIST.md) — release operator
  checklist.
- [`CHANGELOG.md`](../../CHANGELOG.md) — change log / release notes baseline.

### Deploy templates

- [`deploy/systemd/pgrust.service`](../../deploy/systemd/pgrust.service)
- [`deploy/systemd/pgrust.env.example`](../../deploy/systemd/pgrust.env.example)
- [`deploy/supervisor/pgrust-supervisor.sh`](../../deploy/supervisor/pgrust-supervisor.sh)
- [`deploy/security/pg_hba.conf.template`](../../deploy/security/pg_hba.conf.template)
- [`deploy/security/postgresql.hardening.conf`](../../deploy/security/postgresql.hardening.conf)
- [`deploy/monitoring/healthcheck.sh`](../../deploy/monitoring/healthcheck.sh)
- [`deploy/monitoring/alerts.yml`](../../deploy/monitoring/alerts.yml)
- [`deploy/monitoring/queries.sql`](../../deploy/monitoring/queries.sql)
- [`deploy/monitoring/live_observability_drill.sh`](../../deploy/monitoring/live_observability_drill.sh) (W178 disposable live drill)
- [`deploy/monitoring/tests/alerts_unit_tests.yml`](../../deploy/monitoring/tests/alerts_unit_tests.yml) (W178 promtool alert unit tests)

### Scripts

- Verification/CI: [`scripts/ci/verify-all.sh`](../../scripts/ci/verify-all.sh),
  [`scripts/ci/linux-full-regress.sh`](../../scripts/ci/linux-full-regress.sh)
  (Linux/Docker full-regression orchestrator; SQL policy gate + isolation),
  [`scripts/ci/concurrency-quality-gates.sh`](../../scripts/ci/concurrency-quality-gates.sh)
  (W69/W72/W73/W79/W84 loom/shuttle/Miri/ASan/TSan/pagepool-tsan gates; see
  [`docs/production/concurrency-quality-gates.md`](concurrency-quality-gates.md)),
  [`scripts/pagepool-tsan.sh`](../../scripts/pagepool-tsan.sh) (W83 restored /
  W84 34-target pagepool ThreadSanitizer wrapper with `cfg(pagepool_tsan)`;
  Docker/host modes)
- Backup/restore/PITR/upgrade:
  - [`scripts/ops/backup_logical.sh`](../../scripts/ops/backup_logical.sh)
  - [`scripts/ops/restore_drill.sh`](../../scripts/ops/restore_drill.sh)
  - [`scripts/ops/pitr_drill.sh`](../../scripts/ops/pitr_drill.sh)
  - [`scripts/ops/preflight_upgrade.sh`](../../scripts/ops/preflight_upgrade.sh)
  - [`scripts/ops/logical_upgrade.sh`](../../scripts/ops/logical_upgrade.sh)
  - [`scripts/ops/native_pg_migrate.sh`](../../scripts/ops/native_pg_migrate.sh)
  - [`scripts/ops/test_native_pg_migrate.sh`](../../scripts/ops/test_native_pg_migrate.sh)
  - [`scripts/ops/supervisor_live_drill.sh`](../../scripts/ops/supervisor_live_drill.sh) (W180 disposable supervisor/systemd containment drill; offline test [`scripts/ops/test_supervisor_live_drill.sh`](../../scripts/ops/test_supervisor_live_drill.sh))
- [`scripts/ops/oom_coredump_drill.sh`](../../scripts/ops/oom_coredump_drill.sh) (W184 disposable systemd cgroup-v2 OOM memory-pressure + core-capture drill; offline test [`scripts/ops/test_oom_coredump_drill.sh`](../../scripts/ops/test_oom_coredump_drill.sh))
- Replication/failover:
  - [`scripts/replication/preflight.sh`](../../scripts/replication/preflight.sh)
  - [`scripts/replication/logical_drill.sh`](../../scripts/replication/logical_drill.sh)
  - [`scripts/replication/physical_failover_drill.sh`](../../scripts/replication/physical_failover_drill.sh)
- Soak: [`scripts/soak/connection_soak.sh`](../../scripts/soak/connection_soak.sh),
  [`scripts/soak/soak_report.py`](../../scripts/soak/soak_report.py),
  [`scripts/soak/soak_long.sh`](../../scripts/soak/soak_long.sh),
  [`scripts/soak/linux_container_soak.sh`](../../scripts/soak/linux_container_soak.sh),
  [`scripts/soak/host_wake_guard.sh`](../../scripts/soak/host_wake_guard.sh),
  [`scripts/soak/host_wake_guard.py`](../../scripts/soak/host_wake_guard.py),
  [`scripts/soak/test_host_wake_guard.sh`](../../scripts/soak/test_host_wake_guard.sh)
- Benchmark: [`scripts/bench/reproducible_bench.sh`](../../scripts/bench/reproducible_bench.sh)
- Release/packaging: [`scripts/release/build_release.sh`](../../scripts/release/build_release.sh),
  [`scripts/release/generate_sbom.sh`](../../scripts/release/generate_sbom.sh),
  [`scripts/release/assemble_release_assets.sh`](../../scripts/release/assemble_release_assets.sh),
  [`scripts/release/smoke_release_tarball.sh`](../../scripts/release/smoke_release_tarball.sh),
  [`scripts/release/build_container_image.sh`](../../scripts/release/build_container_image.sh),
  [`scripts/release/container/Dockerfile`](../../scripts/release/container/Dockerfile),
  [`scripts/release/container/entrypoint-wrapper.sh`](../../scripts/release/container/entrypoint-wrapper.sh),
  [`scripts/release/smoke_container_image.sh`](../../scripts/release/smoke_container_image.sh),
  [`scripts/release/generate_container_sbom.sh`](../../scripts/release/generate_container_sbom.sh),
  [`scripts/release/test_build_container_image.sh`](../../scripts/release/test_build_container_image.sh),
  [`scripts/build-image.sh`](../../scripts/build-image.sh)
- Observability helper: [`scripts/memory-broker-views.sql`](../../scripts/memory-broker-views.sql)
- Reference-tree helpers: [`scripts/pg-reference.sh`](../../scripts/pg-reference.sh),
  [`scripts/pg-reference/README.md`](../../scripts/pg-reference/README.md)

### CI workflows

- [`.github/workflows/ci.yml`](../../.github/workflows/ci.yml) — PR build/lint
  lanes.
- [`.github/workflows/nightly.yml`](../../.github/workflows/nightly.yml) —
  nightly/manual verification gates and known-gap warnings (W1).
- [`.github/workflows/macos.yml`](../../.github/workflows/macos.yml) — macOS
  Apple Silicon/arm64 nightly static gates under stock `/bin/bash` 3.2
  (proofs/doc/security lanes, `py_compile`, `bash -n`; no exclusions).
- [`.github/workflows/linux-regress.yml`](../../.github/workflows/linux-regress.yml)
  — weekly Linux full-regression Docker lane (W53: build/smoke, 112-test SQL
  policy gate, 510-test isolation; **not yet executed on GitHub Actions**).
- [`.github/workflows/experimental-live-drills.yml`](../../.github/workflows/experimental-live-drills.yml)
  — weekly/manual **experimental** gated live drills (W134: fast-profile
  artifact build, `self-pitr` in `postgres:18`, replication offline tests +
  TLS/SCRAM promotion gate, HA split-brain; W153: `--features
  main_main/full` artifact with extension-control checks and `self-pitr
  --require-library-extensions` + fail-closed report validation; explicit NOT
  production evidence, reports/logs artifacts; local validation only, hosted
  Actions dispatch blocked by Actions disabled).
- [`.github/workflows/quality-gates.yml`](../../.github/workflows/quality-gates.yml)
  — weekly/manual concurrency-quality gates (W69/W72/W73/W79/W83/W84:
  loom/shuttle, Miri 27 tests, Docker ASan/TSan + W84 pagepool-tsan 34
  default targets; hosted runs 51065620093, 51094650580, 51112535476, 51126244465, 51152028173 and **51167866738** green with
  W79 104-test loom, W84/W89 pagepool-tsan, Miri 27 tests and Docker
  ASan/TSan).
- [`.github/workflows/release.yml`](../../.github/workflows/release.yml) —
  release workflow scaffold (W12; W60 build/smoke hardening; W93 required
  source SBOM + provenance attestation/verification, locally validated only;
  hosted tag flow unexecuted; TODOs noted inline).
- [`.github/workflows/release-dry-run.yml`](../../.github/workflows/release-dry-run.yml)
  — opt-in branch `workflow_dispatch` release **dry-run** (W137: no tag
  required/created, no GitHub Release, no signing/notarization, no provenance
  attestation; dist build/package/SBOM/assemble/smoke/glibc validation; hosted
  run unexecuted).
- [`.github/workflows/wasm.yml`](../../.github/workflows/wasm.yml) — wasm build
  gate.

### Benchmark, soak, and columnar assets

- [`benchmarks/README.md`](../../benchmarks/README.md) — verified inventory of
  benchmark assets, W189 bounded gate/baseline, and missing claims data;
  [`benchmarks/baselines/linux-arm64-smoke.json`](../../benchmarks/baselines/linux-arm64-smoke.json)
  is a local Observed reference smoke baseline (not a SLA).
- [`benchmarks/queries/README.md`](../../benchmarks/queries/README.md) —
  synthetic analytical query suite; [`benchmarks/queries/fixture.sql`](../../benchmarks/queries/fixture.sql)
  and [`benchmarks/queries/queries/`](../../benchmarks/queries/queries/).
- [`benchmarks/pgo/README.md`](../../benchmarks/pgo/README.md) — PGO training
  corpus and overlap lint docs.
- [`docs/production/performance-gates.md`](performance-gates.md) — benchmark
  methodology, thresholds, runner requirements, claims audit.
- [`docs/production/soak-and-connection-testing.md`](soak-and-connection-testing.md)
  — soak matrix and analysis methodology.
- [`docs/production/columnar-readiness.md`](columnar-readiness.md) and
  [`docs/production/columnar-test-plan.md`](columnar-test-plan.md) — columnar
  readiness/plan; new regression source:
  [`crates/backend/access/pgrcolumnar/pgrc_qa/tests/dml_compaction.rs`](../../crates/backend/access/pgrcolumnar/pgrc_qa/tests/dml_compaction.rs)
  and suite root
  [`crates/backend/access/pgrcolumnar/pgrc_qa/tests/pgrc_qa_suite.rs`](../../crates/backend/access/pgrcolumnar/pgrc_qa/tests/pgrc_qa_suite.rs).

## Verification posture and next evidence

The harnesses above are deliberately honest about what has not been run. Before
any production claim:

1. Run and archive the W1 nightly lanes plus the missing regression/isolation
   runner, proof ledger reconciliation, full proof tiers, and sanitizer/live
   differential work.
2. Execute records for W3 restore/PITR drills (native PG18 reference first;
   W111 experimental pgrust self-restore, W116 gated `self-pitr` harness,
   W119 concurrent-writer/columnar scenarios, W126 extra-database/DDL and
   by-reference `pgrc_archive_parts` scenarios, W141 multi-promotion
   timeline-history and archive-corruption scenarios, W143/W146
   object/tablespace/library-extension scenarios, W153 current-tree
   full-feature extension PITR on a W149+ WALGEN artifact, and W152 WALGEN
   lifecycle/hot-standby/failover/recovery-negative drill are recorded in
   `docs/production/pitr-pgrust-live-results.md`; those pgrust modes remain
   experimental/small-scale, not production evidence (W134 wires them into a
   separate weekly experimental workflow, W153 switches it to full features +
   `--require-library-extensions`; local validation only, hosted Actions
   dispatch blocked by Actions disabled), and larger
   scale/other-extension/multiple-tablespace/WALGEN-hot-standby-scale/
   offsite/hosted-CI gaps remain), W7 upgrade drills (W26 same-release pgrust
   0.4 round-trip and W174 native PG18.7 <-> pgrust 0.4 logical interop are
   recorded in `docs/production/upgrade-live-results.md`; prior-version pgrust
   upgrade and production cutover remain open), W6
   replication/failover drills, W8 24–72h Linux soak/5k validation, W9
   columnar build/tests/e2e checks, and W11/W189 reproducible benchmark
   baselines on dedicated pinned hardware (W189 local bounded gate + shared-host
   arm64 smoke baseline and offline tests exist; dedicated runner, x86_64
   baseline, hosted workflow dispatch, and calibrated thresholds remain open).
3. Dispatch `.github/workflows/release-dry-run.yml` from a branch as dry-run
   evidence (no tag/release/signing/attestation; Actions is currently disabled
   with `HTTP 422`; W157 ran a local Linux aarch64 equivalent on clean
   `43a5936828eb` — dist six-binary build, reproducible tarball SHA-256
   `05eceb3ac14a7f6d...`, `cargo-cyclonedx 0.5.10` SBOM, deterministic
   assembly/`--verify-only`, and `postgres:18 --network none` live smoke PASS
   — recorded in `docs/release/release-artifact-validation.md` §9 and
   `docs/release/sbom-validation.md` §10; W160 added the local Linux x86_64
   equivalent on clean current-main `f781be701d` under Docker
   `--platform linux/amd64` — dist six-binary build 950.52 s under emulation,
   all six max `GLIBC_2.34`, tarball SHA-256
   `4212f691b3060c9a7206fe77a42721f8a38074b955b9fab3b8de51e98efd855c`, SBOM
   SHA-256 `bae53c94efb64576fa5887cb88c38eb6f3d0d336952ec6b2f16685ef6afe07e7`,
   deterministic assembly/`--verify-only` and amd64 `postgres:18` live smoke
   PASS — recorded in `docs/release/release-artifact-validation.md` §10 and
   `docs/release/sbom-validation.md` §11; hosted dry-run/tag release, macOS
   build/signing, provenance attestations, and container SBOM/publish remain
   pending), then validate the W93-wired
   release gates on a hosted draft tag run (required source SBOM +
   `SHA256SUMS`/`MANIFEST.txt` attachment + pinned provenance
   attestation/verification), wire remaining security/dependency checks
   (`cargo deny`, pinned `cargo audit`, container SBOM/provenance,
   signing/notarization, remaining Action SHA pinning) and close W4/W12
   placeholders before any GA claim.
4. Rerun supply-chain/SBOM evidence after dependency changes: W162
   (2026-12-23) locally reran pinned `cargo-deny 0.22.3` + `cargo-audit
   0.23.0` in digest-pinned `rust@sha256:a339861...` (all green, 0 findings,
   1,688 advisories loaded, `Cargo.lock` unchanged) and pinned `syft 1.58.0`
   whole-checkout inventory (17,234 components, 1,161/1,161 root lock
   packages covered; W157/W160 binary-only tarballs yield 0 syft components)
   — recorded in `docs/release/supply-chain-baseline.md` §12 and
   `docs/release/sbom-validation.md` §12, evidence under
   `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w162-supplychain/`. W168
   (2026-12-23) added a local prebuilt-tarball container packaging path
   (`scripts/release/build_container_image.sh` + `scripts/release/container/`)
   and locally validated it on clean base commit `f1f6ea6c2e`: fresh
   aarch64/x86_64 dist tarballs (all six max `GLIBC_2.34`), byte-reproducible
   OCI archives on digest-pinned `postgres@sha256:5bf055c7...` (arm64
   `083f74d1...ba9c1`, x86_64 `151fbc71...8c53c`), non-root + entrypoint
   live smoke PASS, and pinned `syft 1.58.0` container SBOMs (153 components
   / 148 Debian OS packages each; arm64 `3fc83d0d...da86f`, x86_64
   `14ed985f...d6670`; pgrust binaries not identified by syft, documented)
   compared with fresh source SBOM (1,046 components, `909f50e7...27a7a`,
   overlap 0) — recorded in
   `docs/release/release-artifact-validation.md` §12,
   `docs/release/sbom-validation.md` §13, and
   `docs/release/supply-chain-baseline.md` §14, evidence under
   `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/`. Hosted
   Actions remains disabled (`HTTP 422`); container registry publish/immutable
   digest recording, image signing/provenance attestation, base-image policy
   review, Docker publish, macOS signing/notarization, and hosted run
   evidence remain open.

## W174 native PG18 <-> pgrust upgrade interop (2026-12-23)

Local Linux arm64 Docker (`postgres:18`, `--network none`, non-root
`postgres`) live drill using the W168 pgrust 0.4-beta arm64 artifact
(commit `f1f6ea6c2e`, tarball SHA-256 `97b6218d...825ae`) and official
PostgreSQL 18.7 tools: `scripts/ops/preflight_upgrade.sh` on a native PG18
source data dir/cluster passed online (`PASS 36 / WARN 7 / FAIL 0`, native
flavor, missing marker WARN, 18.7 version WARN, LATIN1/roles WARN) and
offline (`PASS 30 / WARN 3 / FAIL 0`) with a byte-identical stopped-data-dir
manifest; `logical_upgrade.sh` migrated three UTF8 native databases (rich
types/JSONB/arrays/bytea/FKs/views/sequences/indexes/comments/LO 43 B/
pgcrypto+hstore+uuid-ossp) into pgrust 0.4 with 9 tables/9 checksums and
independent target queries matching, and now refuses non-UTF8 source
databases (LATIN1 live negative) before any dump/target creation; new
`scripts/ops/native_pg_migrate.sh` migrated pgrust 0.4 -> native PG18.7 with
`--globals` (9 tables/9 checksums/4 views/4 sequences/14 indexes/16
constraints/LO/roles restored; database comments/settings/tablespaces remain
manual), fails closed by default on `pgrcolumnar` tables (`appdb:public.events`
listed, target/dump untouched), and supports explicit
`--convert-columnar-to-heap` (plain-SQL restore as native heap, AM verified
`heap`, no `pgrcolumnar` AM, events 3 rows/sum 9 + view/FK/index verified);
unsupported extensions and invalid targets/empty-datadir/non-pgrust targets
refused. Offline tests `scripts/ops/test_native_pg_migrate.sh` (26 cases,
including the logical non-UTF8 guard) are wired into
`scripts/ci/verify-all.sh --lane script-dry-runs`; preflight tests unchanged.
No pgrust Rust code changed. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w174-native-pg/`; details in
`docs/production/upgrade-live-results.md` W174. Remaining: production
cutover/TLS/scale/timing, x86_64/hosted CI, columnar reloptions/partitioned
conversion/manual export rehearsal, prior-version pgrust v0.3 -> v0.4 upgrade.

## W179 encrypted logical backup + verified offsite copy (2026-12-23)

Local Linux arm64 Docker (`postgres:18`, `--network none`, non-root `postgres`)
live validation with official PostgreSQL 18.7 tools and OpenSSL 3.5.10:
`backup_logical.sh --encrypt openssl-aes-256-cbc --passphrase-file ...`
streams `pg_dump -Fc` to `<base>.dump.enc` (PBKDF2-HMAC-SHA256 200000, no
plaintext dump or temp), verifies ciphertext `.sha256`/`.meta`, and replicates
with fsync/hash-verify/atomic-rename/no-clobber to `--offsite-dir` plus
`offsite-manifest.tsv` `status=verified`; `--keep`/`--offsite-keep` prune both
plain and encrypted sidecars; `restore_drill.sh --passphrase-file ...` verifies
ciphertext SHA-256 before decrypting to a private 0700 temp dir and restores
from the offsite copy with 4 table checksums + 2 SQL/LO assertions, cleaning
temp on exit. 8/8 live negatives fail closed (wrong key, missing key,
checksum-file tamper, ciphertext tamper with/without recomputed `.sha256`,
truncation, offsite target file, offsite copy failure after dump); passphrase
redaction verified in logs/meta/OpenSSL argv. New 39-case offline
`scripts/ops/test_backup_encryption.sh` wired into
`scripts/ci/verify-all.sh --lane script-dry-runs`. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w179-backup/`; docs
`docs/runbooks/backup-restore-pitr.md` §3–§5 and
`docs/production/{GOALS,verification-gaps}.md`. Remaining: scheduled/recorded
RTO-RPO cadence, external/immutable offsite transport, HSM/KMS/envelope +
key rotation/AEAD, WAL archive/basebackup encryption/offsite, globals
encryption/offsite, production-scale timing; scripts/docs only, no pgrust Rust
change needed.

## W177 migration metadata/globals and tablespace/replication guards (2026-12-23)

Local Linux arm64 Docker (`postgres:18 --network none`, non-root `postgres`,
official PG18.7 tools) live validation using the reused W168 pgrust 0.4 arm64
artifact: both `scripts/ops/logical_upgrade.sh` and
`scripts/ops/native_pg_migrate.sh` now support `--globals` and `--metadata`
(`--metadata` requires `--globals`). Native PG18.7 -> pgrust 0.4
`logical_upgrade.sh --globals --metadata` exit 0 (3 DBs/7 tables/7 checksums)
and pgrust 0.4 -> native PG18.7 `native_pg_migrate.sh --globals --metadata`
exit 0 (1 DB/4 tables/4 checksums/1 view/2 sequences/6 indexes/9 constraints/
1 LO); independent target inspection verified roles + role settings
(`statement_timeout`), database owner/ACL/comment/settings (`work_mem` etc.),
schema/table/view/sequence/function owners + grants + comments, publications,
large objects, extensions and data. Columnar default refusal still exits 1
with metadata flags (no dirs), and `--convert-columnar-to-heap --globals
--metadata` restores heap tables with owner/grants/comment/DB metadata and no
`pgrcolumnar` AM. Negatives: non-default tablespaces and replication slots
refused on both source flavors/scripts, subscription refused, non-UTF8
refused, metadata-without-globals exit 2, non-empty sentinel unchanged,
overlapping datadir refused, post-restore `--verify-sql false` leaves source
snapshot unchanged. Globals SQL mode `0600`, never logged; no password hash/
plaintext leak found in logs/meta/evidence. Offline
`scripts/ops/test_native_pg_migrate.sh` **38 passed, 0 failed**. Script-only
fixes during live validation: `pg_db_role_setting` settings capture, relation
`relkind::text` and `acldefault(::"char")` casts, PUBLIC ACL revoke. No pgrust
Rust code changed. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w177-migration-metadata/`;
details in `docs/production/upgrade-live-results.md` W177. Remaining: tablespace
and slot/subscription automatic migration, role password-login/rotation
checks, cross-DB snapshots, production cutover/TLS, large-scale/x86_64/hosted
CI, columnar reloptions/partitioned conversion and prior-version metadata
rehearsal. (Tablespace mapping and slot/subscription manifest plans added by
W191 below.)

## W191 migration tablespace mapping and replication plans (2026-12-24)

Local Linux arm64 Docker (`postgres:18 --network none`, non-root `postgres`,
official PG18.7 tools) live validation on the reused W168 pgrust 0.4-beta
arm64 artifact (`f1f6ea6c2e`, tarball SHA-256 `97b6218d...825ae`): both
`scripts/ops/logical_upgrade.sh` and `scripts/ops/native_pg_migrate.sh` gained
repeatable `--tablespace-map OLD=NEW --tablespace-dir NEW=ABS_DIR` (explicit,
fail-closed validation; unmapped/duplicate/unknown/non-empty/unsafe-dir
refused before writes) and `--slot-mode/--subscription-mode refuse|manifest`
+ `--replication-plan FILE` (0600, conninfo redacted, never auto-copied,
`pg_dump --no-subscriptions`). Native PG18.7 -> pgrust 0.4 with 2 mapped
tablespaces + slot/subscription manifest exit 0 (placement/database-default/
owner/role `default_tablespace` preserved, target slots=subscriptions=0);
pgrust 0.4 -> native PG18.7 with 1 mapped tablespace + physical slot manifest
exit 0. Active-slot, extension-upgrade (pgcrypto 1.3->1.4) and SCRAM
login/rotation drills passed; negatives fail closed with no writes; secret
scan clean outside test fixtures. Offline
`scripts/ops/test_native_pg_migrate.sh` **68 passed, 0 failed**; no Rust
changes. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w191-migration-tablespaces/`;
details in `docs/production/upgrade-live-results.md` W191. Remaining: slots/
subscriptions manual recreate only (LSN reset/resync, conninfo not stored),
cross-DB snapshots, large-scale/x86_64/hosted CI, production cutover/TLS.

## W197 migration fidelity tail (2026-12-24)

Both `scripts/ops/logical_upgrade.sh` and `scripts/ops/native_pg_migrate.sh`
gained `--test-role-login USER:PASSFILE` (requires `--globals`): equal
non-empty `pg_authid.rolpassword` source/target (never printed),
`rolcanlogin=true`, then a live psql login with `PGPASSWORD` from the
passfile under a temporary target `pg_hba.conf` `scram-sha-256` rule
(bootstrap superuser trust first-match), wrong-password rejection, and
`pg_hba.conf` restore/reload; `--update-extensions` with always-on
preflight extension `default_version` mismatch WARN and fail-closed
post-restore `ALTER EXTENSION UPDATE` for extensions below the target
default (normally `pg_restore` creates at default, so alterations_run=0);
and `--pre-dump-check`/`--require-quiesced` recording per-database
`pg_current_xact_id`/snapshot xmin/open transactions (mismatch WARN;
quiesced gate fails closed on open writer txns at check time — not atomic
cross-database consistency). Live arm64 Docker both directions on the W168
artifact: 2 role logins verified each way, pgcrypto 1.3->1.4 and hstore
1.4->1.8 with data intact (standalone ALTER drill md5 unchanged),
quiesced-open-txn and wrong-password negatives fail closed. Offline
`scripts/ops/test_native_pg_migrate.sh` **86 passed, 0 failed**. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w197-migration-extupdate/`;
details in `docs/production/upgrade-live-results.md` W197. Remaining:
script-level ALTER branch not triggered by the normal restore path,
cross-DB atomicity manual, large-scale/x86_64/hosted CI, production
cutover/TLS.

Repository-relative paths in this index were checked to exist in this checkout
as part of the W14 docs sync; see `docs/production/verification-gaps.md` for
paths that are documented as intentionally absent.


## W178 live observability metrics/alert validation (2026-12-23)

Local Linux arm64 Docker validation on the W168 pgrust 0.4-beta arm64 release
artifact (commit `f1f6ea6c2e`, tarball SHA-256
`97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`) using
digest-pinned `rust@sha256:a339861...`, `prom/prometheus@sha256:a6f2ddb4...`
(3.17.0), and `prometheuscommunity/postgres-exporter@sha256:3b8e05a8...`
(0.21.1), with pgrust in `--network none` and Prometheus/exporter sharing only
its private loopback namespace (no host ports published). New reusable
`deploy/monitoring/live_observability_drill.sh` (`--help`/`--check`/`--dry-run`/
`--artifact-dir`/`--evidence-dir`/`--observe-seconds`/`--allow-pull`/`--keep`)
and in-container `live_observability_check.sh` passed end-to-end:

- **Default off:** fresh cluster has `pgrust.instance_aux=off`, healthcheck
  healthy exit 0, port 9432 connection refused (HTTP/HTTPS).
- **Opt-in mTLS:** native `GET /metrics` 200
  `text/plain; version=0.0.4; charset=utf-8` with 26 expected
  `pgrust_instance_aux_*` gauges and matching `/v1/status` JSON; missing client
  cert, foreign-CA client cert, wrong CA trust and plaintext HTTP all failed
  before HTTP 200; `POST /metrics` with admin cert returned HTTP 405 JSON
  `method_not_allowed`.
- **Workload/health/watcher:** SQL table/insert/transaction rollback/errors/
  CHECKPOINT/12 selects + optional `pgrcolumnar` table/insert/select/
  CHECKPOINT all passed; `healthcheck.sh --json` exit 0 healthy
  (process/transport/sql/data_dir/disk_used/replication/ssl_cert ok; archiver
  skip) and after server stop exit 2 unhealthy (process/transport/sql crit);
  watcher `--once` produced expected healthcheck/queue/slow-query/TLS/disk
  gauges and `pgrust_healthcheck_exit_code 2` after stop.
- **Exporter/Prometheus:** exporter `pg_up 1`, load_error 0, 10 `pgrust_*`
  samples/8 names (connections 2/100, checksum 0 for 3 DBs); Prometheus
  targets `pgrust` and `pgrust-aux` up, 26 native + 10 SQL contract metric
  names queried via API, 39 alert rules in 7 groups with all health ok, 0
  alerts over 10 s stability (6+6 scrapes, liveness seq advanced);
  `honor_labels: true` preserves `identity_info{instance="w178-main-1"}`
  (documented in README/runbook). promtool `check config`/`check rules`/
  `test rules` (all 39 alerts firing labels+severity+annotations +
  healthy baseline) PASS; `check metrics --lint=none --extended` exit 0,
  default lint still only the two known `_ms` naming warnings.
- **Down state/tests:** after stopping pgrust and exporter `up{job="pgrust"}=0`,
  `up{job="pgrust-aux"}=0`, `PgrustInstanceDown` pending (`for: 2m` firing
  covered by promtool unit tests), `/metrics` refused. Healthcheck bug fixed
  (`check_process` now skips inaccessible/zombie/wrapper PIDs matching
  `pgrep -f`; false critical with root-owned `su ... -D PGDATA` wrapper
  under postgres user) with new unittest (`12` total tests in
  `deploy/monitoring/tests`); new offline
  `scripts/ops/test_observability_live_drill.sh` (`8 passed, 0 failed`) and
  monitoring unittests wired into `scripts/ci/verify-all.sh --lane
  script-dry-runs`; all checks/`doc-paths`/`security-ratchet` pass. No Rust
  changes/bugs found.

Evidence: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w178-observability/`
(`README.md`, `env.txt`, `summary.txt`, `config/prometheus.yml`, `evidence/`,
`logs/`); details in `docs/production/observability-live-results.md` W178 and
`docs/runbooks/observability.md`. Remaining gaps: watcher textfile not scraped
through real `node_exporter`, SQL/log/drill alerts exercised by promtool unit
tests rather than Alertmanager notification, single disposable primary (no
standby replication positive metrics), no dashboards, local Docker only (no
hosted/x86_64).

## W180 clean-host systemd/supervisor containment live drill (2026-12-23)

Local Linux arm64 Docker drill (`ubuntu:24.04` + apt systemd 255.4, dbus,
procps/psmisc, iproute2, util-linux, openssl, python3; `--network none`, no host
ports) on W168 pgrust 0.4-beta arm64 artifact (`f1f6ea6c2e`, tarball SHA-256
`97b6218d...825ae`, `main_main/full`, PostgreSQL 18.6 compatible), official
PostgreSQL 18.7 psql for SQL/TLS. New reusable
`scripts/ops/supervisor_live_drill.sh` (`--check`/`--dry-run`, `--bin-dir`,
`--psql`, `--work-dir`, `--evidence-dir`, `--port`, `--keep`, non-root only)
passed **37/37 checks** on a private unix-socket-only cluster: normal start/PID
file/current.log/run log, SQL baseline + `/proc` stack 67092480 bytes,
`RUST_MIN_STACK=33554432`, uid 997, `healthcheck.sh --json` healthy, SIGHUP
reload, graceful SIGTERM and SIGINT exit 0/no crash artifact/row intact, real
process-tree SIGKILL crash loop with 4 crash JSON + 4 ordered JSONL records
(`exit_code=137`, `signal_number=9`, `signal_name=SIGKILL`, core/log fields,
elapsed 1s/2s/2s backoff) and committed rows recovered after each restart,
fourth crash `will_restart=false`/`restart_reason=max_restarts_exceeded`/exit 1
with all 5 rows recovered by a fresh supervisor, stale-PID recovery + live
duplicate/invalid PID refused exit 2 without clobber, stop-timeout stub parent
+ child SIGKILL exit 0/no crash artifact, no orphan timer `sleep`, secret
sentinel absent from logs/artifacts. Clean-host validation on the installed
release tree + `deploy/security` hardening templates passed: permissions/root
refusal (`postgres`/`initdb` exit 1), 0700 PGDATA, 0750 logs, 0755 socket dir,
read-only release/docs, TLSv1.3+SCRAM-SHA-256 positive, plaintext TCP and wrong
password rejected by HBA, healthcheck healthy, loopback-only listeners in a
`--network none` container, supervisor stop exit 0/no crash artifact.

Real systemd 255 PID 1 privileged `--network none` container:
`systemd-analyze verify` exit 0 no diagnostics; `systemd-analyze security
--offline=yes` **4.1 OK**; `systemctl enable --now pgrust` active/running with
journald; limits/properties verified (uid 997, stack 67092480/67092480,
NOFILE 131072, NoNewPrivs=1, caps zero, Seccomp=2, UMask=0077,
oom_score_adj=-500, TasksMax=65536, ProtectSystem=strict + only three writable
paths/sandbox write probes, Restart=on-failure/RestartSec=5s/StartLimitBurst=10/
KillMode=mixed/KillSignal=SIGINT); `systemctl reload` SIGHUP MainPID unchanged;
`kill -9` restart after 5s (`NRestarts=1`, row recovered); 9 more SIGKILLs hit
StartLimit (`failed`, NRestarts=10, `Start request repeated too quickly`),
`reset-failed`+start recovered with row intact; `systemctl stop`
inactive/dead/ExecMainStatus=0/MainPID=0/socket gone/no processes.

Fixes in `deploy/supervisor/pgrust-supervisor.sh` (no Rust changes): atomic PID
file acquisition/duplicate-invalid refusal before touching logs/current.log/
crash artifacts (duplicate previously clobbered live PID/log and wrote a crash
artifact); stop-timeout SIGKILL now kills child descendant tree (previously
top-level only) and timer cancellation kills its sleep helper (previously
orphaned `sleep 90`). New 20-case offline
`scripts/ops/test_supervisor_live_drill.sh` (bash 3.2/shellcheck clean) wired
into `scripts/ci/verify-all.sh --lane script-dry-runs`. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w180-supervisor/` (`README.md`,
`env.txt`, `logs/`, `live-work/`, `clean-host-logs/`, validation scripts);
details in `docs/runbooks/operations.md` §13 and `docs/production/
{supervisor-live-results,systemd-live-results}.md`. Remaining: single local
arm64 container (not real host/VM/hardware boot or non-privileged
systemd/AppArmor/SELinux), x86_64/hosted CI, OOM-killer/cgroup memory pressure,
power loss/torn writes/fsync, core dumps/systemd-coredump (W63 file-core only),
multi-node HA/quorum/fencing, native extension isolation, long soak/scheduled
drills, and release-tarball docs packaging.

## W182 scheduled backup cadence verification + recorded restore RTO/RPO (2026-12-23)

New `scripts/ops/backup_cadence.sh` verifies the newest logical backup set in
local/offsite directories (required dump + `.sha256` + `.meta`, checksum sidecar
format/security/ownership, metadata consistency, encryption/KDF fields, offsite
byte/SHA-256/sidecar equality, `offsite-manifest.tsv` `status=verified` when
present, plaintext rejection under `--require-encryption`, `_N` collision
suffix selection), checks RPO age (`--max-age-seconds`/`--max-rpo-seconds`,
default 86400) and retention counts (`--min-keep`/`--max-keep`), and by default
runs `scripts/ops/restore_drill.sh` against the verified offsite copy (or local)
to verify explicit tables/row counts/checksums/SQL and measure wall-clock RTO.
It emits deterministic `pgrust-backup-cadence-report-v1` JSON, Markdown summary,
and append-only `pgrust-backup-cadence-history-v1` JSONL (mode 0600, fsynced,
preserves existing lines), with `--check`/`--dry-run`, `--verify-only`/
`--no-restore`, `--work-dir`/`--keep-work`, `--max-rto-seconds`, and no
passphrase value in argv/logs/reports/history. New hardened `deploy/backup/`
systemd units (`pgrust-backup.service`/`.timer` daily `OnCalendar=*-*-* 02:15:00`
running backup + `--verify-only` cadence; `pgrust-restore-verify.service`/
`.timer` weekly `Sun *-*-* 04:30:00` full restore drill; both `Persistent=true`,
`User=postgres`, `ProtectSystem=strict`, `ReadWritePaths`, `PrivateTmp`,
`NoNewPrivileges`, empty capabilities, `UMask=0077`, env file + key/pgpass file
pointers only) and cron examples/docs in
`docs/runbooks/backup-restore-pitr.md` §2/§4.5–§4.6/§6/§9. Offline
`scripts/ops/test_backup_cadence.sh` **49 passed, 0 failed** (bash 3.2/
shellcheck clean) wired into `scripts/ci/verify-all.sh --lane script-dry-runs`.

Live validation: disposable `postgres:18 --network none`, non-root `postgres`,
official PostgreSQL 18.7 + OpenSSL 3.5.10 on a native PG18 fixture
(`public.items` 42 rows, `public.events` 5 rows, deterministic MD5 checksums).
Three encrypted `gzip:6` backups with `--keep 2 --offsite-keep 2` kept 2/2
complete local/offsite sets (oldest pruned, newest + sidecars + 3-row verified
manifest intact); `--verify-only` PASS (age/RPO 0 s, retention 2/2, checksum/
metadata/offsite/manifest/encryption policy pass, history appended); full
recorded restore from the offsite copy PASS with explicit 2 tables / 2 checksums
/ 1 SQL assertion, `restore_seconds=rto_seconds=4.518` (wall time including
decrypt + disposable cluster init + `pg_restore` + verification; internal
`restore_drill_restore_seconds=0` tiny-fixture timer), `rpo_seconds=0`, 2 JSONL
history records, temp/decrypt dirs cleaned, no secret/plaintext leak; 9/9
negatives failed closed with exit 1 and no `BACKUP_CADENCE_OK` (stale max-age,
tampered local, tampered offsite, missing checksum, missing metadata, missing
offsite, manifest unverified, wrong passphrase full restore, row-count
assertion failure restore). `systemd-analyze verify` PASS with no warnings in a
disposable Debian bookworm (systemd 252.39) container; units were not
installed/enabled and timers were not waited on. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w182-backup-cadence/`
(`README.md`, `live-run.log`, `live_validation.sh`, `live/`,
`systemd-analyze-verify.log`). Remaining gaps: external/immutable/object-lock
offsite transport, PITR/WAL-archive cadence + RTO/RPO history, HSM/KMS/envelope
+ key rotation/AEAD, WAL/basebackup/globals encryption/offsite, production-
scale restore timing, central history shipping/alerting, hosted/x86_64 and
timer execution; scripts/deploy/docs only, no pgrust Rust change needed.

## W193 SyncRep timeout/cancel multi-container HA drill gate (2026-12-24)

Wired the W186 SyncRep timeout/cancel C-contract matrix into the existing
experimental multi-container HA drill as a repeatable live regression stage
and strict report gate. After the rejoin and negative B/C steps restore the
network, `ha_multicontainer_drill.sh` now prepares 6 two-phase transactions
(one normal + `5x` 8000-savepoint prepared transactions), disconnects the
standby container from the isolated bridge, and runs: a normal sync commit
with `statement_timeout=500ms` (ignored per C, blocked >1.2s on `SyncRep`,
row absent before release, then `pg_cancel_backend` WARNING+DETAIL+local
commit), `COMMIT PREPARED` with `statement_timeout=500ms` (C WARNING + local
`COMMIT PREPARED` ~571ms, prepared consumed), `5x` big `COMMIT PREPARED`
(8000 savepoints, `statement_timeout=1ms`) all completing promptly 51..58ms
with C WARNING+local commit, no hang, `waiters_final=0`,
`prepared_final=0`, `pg_cancel_backend` and `pg_terminate_backend` matrices
(warning + local commit / connection lost + backend gone), and client
disconnect (backend stays waiting on `SyncRep`). Before resume only 9 rows
(920..928) exist locally on the primary and 0 on the partitioned standby; no
silent sync ack. After reconnect, sync replication and rows 920..929
(checksum `10:fe4fcb72b2919deb7363f0e79e544b4e`, full checksum
`18:797825775d54c5b453bf260c8d792a04` both sides) plus post-resume healthy
sync row 930 are verified with all waiters/prepared state drained. Fail-closed
report validation in `experimental_report.py ha-multicontainer` now requires
the exact `syncrep_timeout` block/step and rejects hangs, missing warnings,
waiters/prepared leftovers, silent acks or checksum mismatches; the schema is
strict (old reports without the block are rejected) and the synthetic fixture
was updated. `test_ha_multicontainer_report.py` has 17 tests (+2) and
`test_replication_drills.sh` 114 passed/0 failed (+7); no workflow or Rust
changes. Full live drill PASS (32s, 10 steps) on the fresh W186 arm64 artifact
(tar SHA-256
`b12554f36e31eac7dc7e67a443adfb1ad89707520bd70f551c28e49e46e97662`), report
validator PASS, cleanup removed containers/network/5 volumes (0/0/0
leftovers, no host ports); evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w193-syncrep-timeout-drill/`.
Remaining: single Docker host/arm64 lab only; no x86_64/release/hosted CI or
production HA; `statement_timeout` still cannot bound a normal synchronous
commit (C semantics).

## W186 SyncRep wait timeout/interrupt handling fix (2026-12-24)

Fixed a lost-timeout wakeup in pgrust's thread model: `WaitLatch` and
`WaitLatchOrSocket` drained timeout handlers only after the wait returned,
while C's SIGALRM handler runs at delivery. A timeout post landing before the
caller's `ResetLatch` had its latch cleared, letting `SyncRepWaitForLSN` park
without running the timeout handler. Exposed by `COMMIT PREPARED`/`ROLLBACK
PREPARED` (portal keeps `statement_timeout` armed through
`FinishPreparedTransaction` while interrupts are held): on old W168 artifact
an 8000-savepoint prepared transaction with `statement_timeout=1ms` and the
sync standby stopped hung on 1/8 runs (client timeout rc=124/2003ms,
`waiters=1`, row absent, prepared txn left, no warning); fixed 8/8 runs emit
the C WARNING and complete locally in 5-10ms. `SyncRepWaitForLSN` also
best-effort unlinks via `SyncRepCancelWait` on `WaitLatch`/handler errors.
Added Rust regression test
`latch::tests::wait_latch_drains_timeout_delivered_before_reset_latch`
(plus `WaitLatchOrSocket` entry-drain assertion).

Live native PG18.7 vs pgrust matrix in disposable `postgres:18 --network
none` (sync standby `s1` stopped): normal sync `INSERT` with
`statement_timeout=500ms` is ignored per C (`finish_xact_command` disables
the timer before commit; blocks >1.2s then commits after release);
`pg_cancel_backend` => WARNING `canceling wait for synchronous replication
due to user request` + local `INSERT 0 1` (row reaches standby after
release; no silent sync ack); `pg_terminate_backend` => WARNING admin
shutdown + connection lost, row committed locally, backend gone;
client disconnect => backend remains waiting on `SyncRep` then commits
after release; `COMMIT PREPARED` with `statement_timeout=500ms` =>
WARNING + local `COMMIT PREPARED` (~508-512ms, prepared state consumed);
`statement_timeout=0` blocks until cancel. Fixed matrix all rows
`1..7` primary=standby checksum `7:c7c1a24dd67927e4f4d201563fad0fb4`,
`waiters_final=0`, `prepared_final=0`. Built fresh Linux arm64 dist
`main_main/full` artifact from this worktree (`postgres` SHA-256
`c574af7fa7787aecd9fd0c0925f58c4c7847d279526d27240fb7148b007d99e7`;
tar `b12554f36e31eac7dc7e67a443adfb1ad89707520bd70f551c28e49e46e97662`);
`cargo test -p latch -p syncrep --lib --locked` 27+10 passed; `cargo check
-p main_main --locked --offline` and security-ratchet/doc-paths/script gates
pass. Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w186-syncrep-timeout/`
(`logs/`, `scripts/`, `artifact/`, `README.md`). Remaining: no production
HA/fencing/quorum, single-host arm64 only, no x86_64/release/hosted CI;
`statement_timeout` still cannot bound a normal sync commit (C semantics).

## W185 PITR/WAL-archive cadence verification + recorded PITR RTO/RPO (2026-12-24)

New reusable `scripts/ops/pitr_cadence.sh` adds scheduled PITR/WAL-archive
cadence verification and recorded PITR drill results (W182 gap: `pitr_drill.sh`
remained manual). It discovers the newest `pg_basebackup` set under
`--backup-dir` (plain dir or simple tar `base.tar[.gz]`/`pg_wal.tar`; tar sets
with tablespace tars rejected closed), verifies `backup_manifest` with official
`pg_verifybackup -n` (or a built-in JSON/`Manifest-Checksum`/CRC32C/SHA-224/
256/384/512/extra-file/symlink helper when `pg_verifybackup` is unavailable and
`python3` exists), parses `backup_label` `START WAL LOCATION`/`START TIME`/
`START TIMELINE` and manifest `WAL-Ranges`, checks basebackup age/RPO
(`--max-age-seconds`, default 86400) and archive freshness/RPO
(`--max-rpo-seconds`, default 86400), and validates one or more read-only WAL
archive dirs (`--wal-archive-dir`/`--archive-dir`, repeatable): exact 24-hex
segments, `<8-hex>.history` (timeline >= 2, well-formed parent/LSN lines),
`<24-hex>[.<8-hex>].backup` labels, ignored `archive_status/`, rejection of
symlinks/`.partial`/temp/zero/unrecognized/conflicting duplicate entries,
per-segment `pg_waldump` decode (all by default; `--max-wal-scan` bounded
sampling always includes newest), per-timeline continuity/gap detection,
manifest WAL-Ranges start/end segment presence, complete timeline history
chain 2..max timeline, and archive stats (counts/bytes/oldest-newest
timestamps/history and backup-label lists/timeline summary/aggregate
`segments_sha256`). Full mode invokes `pitr_drill.sh --offline --basebackup
... --wal-archive ...` (new `--offline` real fix: artifact-only native PG18
drill with no source connection, requires `--basebackup`, keeps `max_*` from
the backup, and uses `pg_verifybackup -n` so `pg_basebackup -X none` backups
can restore from an external archive) into a disposable PG18 target on a
private Unix socket, verifies repeatable `--table`/`--expect-rows`/
`--expect-checksum`/`--verify-sql` assertions (generic PG18 catalog check when
none supplied), measures wall-clock `drill.rto_seconds` plus parsed
`recovery_seconds`, checks disposable temp cleanup, and enforces optional
`--max-rto-seconds`. Targets `--target-time`/`--target-lsn` (aliases
`--recovery-target*`; `now` rejected as source-mutating) or latest-archived-WAL
heuristic (newest segment mtime + 1s) when unspecified; `--verify-only`
skips the drill; `--check`/`--dry-run` validates and prints the plan without
work dir/reports/history; `--work-dir`/`--keep-work` control logs/staging.
Deterministic `pgrust-pitr-cadence-report-v1` JSON, Markdown summary, and
append-only fsynced `pgrust-pitr-cadence-history-v1` JSONL (mode 0600,
existing lines preserved incl. missing trailing newline), no secrets/passwords
accepted or logged; exit 0 PASS, 1 failure, 2 usage. New hardened
`deploy/backup/pgrust-pitr-verify.service` + `.timer` (daily
`OnCalendar=*-*-* 03:40:00`, `Persistent=true`, `User=postgres`,
`ProtectSystem=strict`, `ReadWritePaths=/var/lib/pgrust-backup`,
`PrivateTmp`, `NoNewPrivileges`, env file/pointer-only, non-secret
`PITR_CADENCE_*` vars/args in `pgrust-backup.env.example`), docs in
`docs/runbooks/backup-restore-pitr.md` (§2/§4.6/§5.2/§5.5/§6/§9), and 100-case
offline `scripts/ops/test_pitr_cadence.sh` (bash 3.2/shellcheck clean) wired
into `scripts/ci/verify-all.sh --lane script-dry-runs`.

Live validation: disposable `postgres:18 --network none`, non-root `postgres`,
official PG18.7 on arm64: fresh source cluster with `archive_mode=on` and
`archive_command='cp %p /work/wal/%f'`, `pg_basebackup -X none` (plain,
24.2 MB/978 files, manifest SHA-256 `a65e1c5f...fbf3`, start segment
`000000010000000000000002` at `0/2000028`), marker rows `before_backup`,
`before_target`, `after_target`, `post_switch_1`, `post_switch_2` with explicit
early/target timestamps between commits, WAL switches producing a 6-segment
96 MB contiguous archive plus real `.backup` label; source stopped before
cadence (offline artifact-only drill). `--check` PASS; `--verify-only` PASS
(6 segments/100,663,296 bytes, base age 7 s, archive age/RPO 1 s, `pg_waldump`
6/6, manifest verified by `pg_verifybackup`, history appended); full PITR
drill to target time PASS with explicit assertions (`public.marker` rows=2,
`before_backup=1`, `before_target=1`, `after_target=0`, post-switch rows=0;
RTO 2 s / recovery 2 s; temp clean; history PASS); early-target drill PASS
(rows=1, only `before_backup`; RTO 2 s / recovery 2 s). 15/15 negatives failed
closed: stale age/RPO thresholds, tampered basebackup file, missing basebackup
file, missing manifest, missing WAL gap, zero/truncated/corrupt segments,
`.partial`, unrecognized archive file, timeline 2 segment without history,
missing archive dir, unreachable future target (`recovery ended before
configured recovery target was reached`), wrong early-target assertion, and
`--target-time now` usage rc=2; original artifacts checksums unchanged,
history preserved pre-existing line + PASS/FAIL records at mode 0600.
`systemd-analyze verify` PASS with no warnings in disposable Debian bookworm
(systemd 252.39) container for all six backup/restore/PITR units; units not
installed/enabled or timer-fired. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w185-pitr-cadence/`
(`README.md`, `live-run.log`, `live_validation.sh`, `live/`, reports/history/
archive/basebackup inventories, `systemd-analyze-verify.log`). Remaining gaps:
external/immutable/object-lock offsite for basebackups/WAL, WAL/basebackup/
archive encryption/HSM/KMS/key rotation, production-scale/large-archive
timing and RPO/RTO SLA, pgrust self-PITR cadence (still gated/experimental
small-scale), history central shipping/alerting integration, hosted CI/systemd
timer execution, x86_64; scripts/deploy/docs only, no pgrust Rust change.


## W184 cgroup-v2 OOM memory-pressure and core capture live drill (2026-12-23)

New reusable `scripts/ops/oom_coredump_drill.sh` (`--help`/`--check`/`--dry-run`,
`--unit`/`--bin-dir`/`--psql`/`--healthcheck`/`--data-dir`/`--socket-dir`/
`--port`/`--os-user`/`--db-user`/`--db-name`/`--memory-max`/`--memory-high`/
`--alloc-mb`/`--timeout`/`--evidence-dir`/`--skip-guard|--skip-oom|--skip-core`)
and 55-case offline `scripts/ops/test_oom_coredump_drill.sh` (bash 3.2/
ShellCheck clean, wired into `scripts/ci/verify-all.sh --lane script-dry-runs`).
Live run in a disposable privileged Ubuntu 24.04 arm64 systemd 255 container
with `--cgroupns=private --network none` on the W168 pgrust 0.4-beta arm64
artifact (`f1f6ea6c2e`, tarball SHA-256 `97b6218d...825ae`) passed **48
passed, 0 failed** (exit 0). Private cgroup namespace exposed a writable
delegated cgroup v2 memory controller (`cpuset cpu io memory pids`) and
`/system.slice/pgrust.service` memory.max/high/swap.max/oom.group/memory.events.

With `MemoryMax=384M` (fresh-cluster peak ~250 MB; 256M is tight),
`MemorySwapMax=0`, and `MemoryHigh` unset (`memory.high=max`; setting
`MemoryHigh=300M<384M` caused kernel throttling 1,490+ events, 7–10 s SQL
connect, ~114 s to OOM and pgrust's `Set MemoryHigh equal to MemoryMax`
warning), the default `pgrust.memory_cancel_threshold=90` cancelled a 512 MB
query with SQL `out of memory ... memory_cancel_threshold canceled` in 0.67 s,
no cgroup OOM kill, same MainPID, rows intact. With a drill-only
`-c pgrust.memory_cancel_threshold=0` override a 512 MB query caused a real
child-generation kernel OOM (`memory.events oom 0->1`, `oom_kill 0->1`, peak
402,644,992 vs max 402,653,184); pgrust's postmaster parent reinitialized a
new generation in **0.920 s** (journal systemd OOM notice, pgrust signal 9
child termination/`reinitializing`, WAL `automatic recovery`, ready),
committed rows 1,2 survived and uncommitted id 999 was absent. Unit fix:
systemd's default `OOMPolicy=stop` had previously made systemd enter
`deactivating/stop-sigterm`, wait the full 90 s `TimeoutStopSec`
(`State 'stop-sigterm' timed out. Killing.`), then SIGKILL + 5 s restart
(~95 s outage) despite fast internal recovery; `deploy/systemd/pgrust.service`
now sets `OOMPolicy=continue` (MainPID death still fails/restarts via
`Restart=on-failure`). Forcing the drill cgroup's `memory.oom.group=1` then
killed the whole unit: root `memory.events oom_kill 6->9`,
`oom_group_kill 1->2`; systemd recorded `Main process exited, code=killed,
status=9/KILL`/`Failed with result 'signal'` and restarted MainPID 6680->8413
ready in **5.798 s** (`NRestarts 0->1`), new cgroup still
`memory.max=402653184`/`oom.group=0`; committed rows 1,2,3 survived, uncommitted
id 998 absent, WAL recovery clean.

Coredump: installing `systemd-coredump` in the privileged container made
systemd-sysctl apply VM-global OrbStack `core_pattern=|systemd-coredump...`
and `fs.suid_dumpable=2`, but the kernel refused the pipe helper in container
namespaces (`coredump: core_pattern handlers not supported in namespaces`,
`format_corename failed, aborting core`), so `coredumpctl list` was empty and
`/var/lib/systemd/coredump` empty — exact blocker recorded, not faked; the
VM-global sysctls were restored to `core`, `core_uses_pid=1`,
`suid_dumpable=0` and proved by a fresh container after removal. With restored
file `core_pattern=core` and `LimitCORE=infinity` drop-in, SIGSEGV MainPID
(3 attempts) produced `code=dumped, status=11/SEGV`/`Failed with result
'core-dump'` and `/var/lib/pgrust/core.8413`: ELF `7f454c46`, mode `0600`
`postgres:postgres`, logical 99,483,385,856 bytes but 12,120 KiB allocated
(sparse), unreadable by `nobody`, removed after metadata; secret-env sentinel
absent; committed row survived; offline `pg_checksums --check` rc 0 (`Files
scanned: 958`, `Blocks scanned: 2806`, `Bad checksums: 0`); restarted SQL OK;
`healthcheck.sh --json` exit 0 healthy; cleanup restored baseline unit
(`memory.max=max`, core soft 0/unlimited, no drop-in/env/core). Supervisor
note: `pgrust-supervisor.sh` does not cap cgroup memory; run it under the
systemd unit drop-in or container cgroup limit. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w184-oom-coredump/` (`README.md`,
`env.txt`, `live/`, `logs/`). Remaining: real host/VM/non-privileged
systemd/AppArmor/SELinux, kernel pipe/systemd-coredump capture, x86_64/hosted
CI, HA/quorum/fencing, native extension isolation, power-loss/fsync matrix and
long soak.

## W192 userspace-NBD volatile-cache power-cut drill (2026-12-24)

- `scripts/ops/powerloss_nbd_drill.sh` + `nbd_powerloss_server.py`:
  privileged-container drill on a real kernel NBD device (ext4 + pgrust
  W168 arm64) where a userspace server acks writes into a volatile cache,
  honours FLUSH/FUA, and on a simulated power cut drops / reorders /
  tears only unflushed pending writes. Three `--only` runs PASS (drop
  524288 B, tear 3072 B torn, reorder with 214 acked commits surviving);
  committed survive, uncommitted absent, WALGEN==CURRENT, offline
  `pg_checksums --wal-dir` 0 bad, `e2fsck -fn` clean. Modelled cache,
  real block faults — not physical/VM power loss. Negatives recorded:
  no KVM/qemu/dm-flakey on this host; crashed NBD pid not freed by the
  OrbStack kernel until container teardown (`--only` containers);
  `pg_checksums` rejects all-zero future WAL segments (drill records and
  removes only those before the check). Offline
  `test_powerloss_nbd_drill.sh` wired into `script-dry-runs`; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w192-powerloss/`;
  detail `fault-injection-lab.md` §9.

## W187 bundled psql client completeness (2026-12-24)

- **Bundled psql client completeness:** new `crates/bin/psql/src/passfile.rs`
  implements libpq `.pgpass`/`passfile`/`PGPASSFILE` lookup (host/port/db/user
  wildcards, `\:`/`\\` escapes, first match, Unix 0600 permission warning and
  ignore, missing-file nonfatal, explicit/PGPASSWORD precedence, per-host
  lookup so `\c`/multi-host use it, wrong-password file mention without
  leaking secrets); new `crates/bin/psql/src/prompt.rs` ports
  `simple_prompt` (/dev/tty else stdin/stderr, termios echo off/restore, CRLF
  strip) and wires psql getPassword trivalue: `-W/--password` pre-connect
  prompt, server password-request prompt with `Password for user <user>:`
  retry, `-w` fail-closed, argv-order override, plus encrypted-key
  `Enter PEM pass phrase:` prompt when a tty is available and clear
  fail-closed error without tty/sslpassword. `main.rs`/`conninfo.rs` add
  comma-separated `host`/`hostaddr`/`port` lists with libpq arity/active
  target semantics, `connect_timeout` (bounded TCP/TLS/startup/target
  queries, `timeout expired`), keepalives/`tcp_user_timeout` validation and
  setsockopt application, `target_session_attrs=any|read-write|read-only|
  primary|standby|prefer-standby` enforcement via `SHOW
  transaction_read_only` / `SELECT pg_catalog.pg_is_in_recovery()` with
  libpq mismatch messages, and `load_balance_hosts` invalid/random
  fail-closed behavior. `secure.rs` enables CRL flags only when CRL
  file/dir loaded, creates `sslkeylogfile` with mode 0600 and warnings, and
  supports encrypted-key prompting; `describe.rs` adds `\conninfo` TLS
  library/protocol/key-bits/cipher/compression/ALPN rows and Host Address.
- **Validation:** psql passes **127 unit + 116 integration** tests
  (`cargo test --offline --locked -p psql`), including 4 new `passfile.rs`
  unit tests, 5 new `crates/bin/psql/tests/client.rs` integration tests
  (passfile escapes/perms/precedence/`\c`, prompts via pipe+pty echo-off,
  multi-host/target attrs/timeout stall/keepalive), 2 new TLS tests in
  `crates/bin/psql/tests/tls.rs` (CRL revocation/keylog/`\conninfo` TLS
  details, encrypted-key sslpassword/fail-closed), and updated `-W` argv
  expectations. `psql` clippy has no new warnings in added code beyond
  pre-existing ones; security ratchet passes (unsafe count 20 at baseline,
  psql unwrap/panic unchanged). Linux arm64 fast-profile bundled psql
  (SHA-256 `2c77fac921da143655ef4394f08cac1dd003ef3b561f27d61822402c986e0f15`)
  validated in disposable `postgres:18 --network none` containers as
  `postgres` against both the W168 pgrust 0.4-beta arm64 TLS server
  (`f1f6ea6c2e`) and official PostgreSQL 18.7: **61/61 checks pass on each**
  (`validate_in_container.sh`: passfile default/env/option/escaped/precedence/
  loose perms/missing/wrong/`\c`, -W/server/eof/-w prompts, CRL empty/revoked
  file+dir/missing, sslkeylogfile 0600/NSS/warning, conninfo TLS rows,
  encrypted-key fail-closed/sslpassword, multi-host failover/arity,
  read-write/read-only/primary/standby-negative target attrs, connect_timeout
  stall bounded 1s, keepalive valid/invalid), **4/4 pty prompt checks pass**
  across bundled+official psql on both servers (`validate_pty_in_container.sh`
  + host `host_pty_validate.py`, echo off and no secret in transcript for DB
  password and encrypted key), and the W183 **45/45 regression passes on
  each** server with the new binary (`validate_w183_compat.sh`).
- **Evidence:** `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w187-psql-client/`
  (`README.md`, `env.txt`, `validate_in_container.sh`,
  `validate_pty_in_container.sh`, `host_pty_validate.py`, `pty_driver.c`,
  `validate_w183_compat.sh`, `logs/`, `build/out/psql`,
  `build/out/pty_driver`); containers removed, no host `~/.cargo` mounted.
- **Remaining gaps:** `require_auth`/`requirepeer`, GSSAPI/SSPI/OAuth and
  pass-through SCRAM keys remain fail-closed unimplemented;
  `load_balance_hosts=random` was rejected at W187 (implemented in W218
  below); live two-server fixture is primary +
  read-only-session server (real streaming standby positive not live-started;
  standby positive in fake-server tests, standby rejection live);
  `connect_timeout` uses socket read/write timeouts rather than libpq async
  poll timer and does not bound DNS resolution; `sslpassword` prompt has a
  single attempt; Windows/macOS pty and Windows `pgpass.conf`/keepalive
  paths compiled but not live-tested; `-W` prompts after conninfo resolution;
  Linux arm64 fast-profile psql only (no x86_64/release artifact or hosted
  CI); `sslcompression=1` runtime behavior beyond NO_COMPRESSION unverified.

## W190 gated pgrust self-PITR cadence (2026-12-24)

`scripts/ops/pitr_cadence.sh --mode pgrust --experimental-pgrust-pitr
--pgrust-bin DIR` adds a gated experimental self-PITR cadence (exit 3
without the gate; native PG18 mode remains the supported production path
and is unchanged). It fail-closed validates the pgrust artifact/share
(optional `--require-library-extensions`), plain basebackups with
WALGEN/`manifest-*.pgrcm` stamp binding, and `.pgrc` archive parts, then
optionally runs `pitr_drill.sh --offline --experimental-pgrust`
pgrust->pgrust self-restore (offline pgrust flavors newly accepted; mixed
flavors/source-mutating options rejected). Reports/history schema
(`pgrust-pitr-cadence-report-v1`/`-history-v1`) gain
`flavor`/`experimental`/`production_supported=false`/`gate`/`pgrust.*`
fields. Offline: `test_pitr_cadence.sh` **130 passed**,
`test_pitr_drill.sh` **89 cases** (bash/shellcheck clean). Live disposable
`postgres:18 --network none` on the W168 arm64 full artifact (pgrust
ordinary + `pgrcolumnar` source, official `pg_basebackup -X none`, WALGEN
`2 756 / 3 756`, 5 segments, source stopped): gated check PASS,
verify-only PASS (RPO 1 s), full drill PASS (marker=2/events=3,
RTO 2 s/recovery 2 s) and early drill PASS (RTO 3 s), history preserved
(0600), negatives PASS (missing gate rc=3, corrupt WAL, missing segment,
WALGEN mismatch, wrong assertion); inline `.pgrc` parts = 0. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w190-self-pitr-cadence/`.
Remaining: by-reference live cadence, scale RTO/RPO, offsite/encryption,
x86_64/hosted/scheduled pgrust timers. Not production PITR evidence.

## W196 by-reference `.pgrc` live self-PITR cadence (2026-12-24)

`pitr_cadence.sh` (`--mode pgrust --experimental-pgrust-pitr`) now validates
real by-reference archive entries structurally (added `PRCB` bankstats
`version=1`/`meta_len` and `PRCS` sidecar `payload_len`/kind/version bounds
alongside `PGRC2FMT`/`PRC2` parts; W190 accepted only parts) and supports
`--expect-pgrc-archive-parts N` (fail-closed exact count, recorded as
`pgrc_archive_parts_expected`/`pgrc_archive_parts_ok` in JSON/Markdown/
history). Live disposable `postgres:18 --network none` on the W168 arm64
artifact with a by-reference source (`pgrc_parts_in_wal=reference`,
`pgrc_archive_parts=on`, `pgrc_ref_min_bytes=1`): 26 archived `.pgrc`
parts (`FILE_REF` 26, `TABLE_DIR_GEN` 22), 7 WAL segments, `--verify-only
--expect-pgrc-archive-parts 26` PASS (RPO 1 s), full drill PASS (RTO 2 s),
restored `pg_checksums --check --pgrc-archive --wal-dir` PASS, history
preserved 0600; 8 negatives fail closed (missing gate, corrupt/removed
archive part, typed `FILE_REF` drill failure, WALGEN mismatch, checksums
corrupt/missing archive). Offline `test_pitr_cadence.sh` **141 passed**;
evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w196-pitr-byref/`.
Still gated experimental (`production_supported=false`): scale RTO/RPO,
immutable offsite/encryption, retention cadence, x86_64/hosted and timer
firing open. Native PG18 stays the production PITR path.

## W199 NBD power-cut rerun with W194-fixed `pg_checksums` (2026-12-28)

Rebuilt current-main `pg_checksums` Linux arm64 (SHA-256
`bd1ca3fdc7ef3d7e3641203c51e33f6612810eb95ef2d630b36c2cdcdba6a5b2`) in the
existing builder image and reran `scripts/ops/powerloss_nbd_drill.sh` in
fresh privileged OrbStack containers (`--only`) on the W168 arm64 artifact.
The W192 delete-the-zero-segment workaround is removed: `pg_wal` is
unchanged, trailing all-zero segments are retained and must be
skipped/counted (`Columnar WAL zero segments skipped: 1` + diagnostic), and
a corrupt-WAL copy negative control fails closed (`invalid WAL page magic`).
Live PASS: drop 524288 B dropped; tear pending 2086912 B / 3072 B torn;
reorder 532480 B reversed with **141 acknowledged commits survived** (sum
10011); committed survive, uncommitted 9001 absent, WALGEN==CURRENT, retry
publish OK, e2fsck -fn clean, `pg_checksums --check --wal-dir` rc=0.
Offline `test_powerloss_nbd_drill.sh` **18 PASS**. Still modelled volatile
cache (`true_power_loss=false`, `production_supported=false`); VM-reset/
dm-flakey/x86_64 open. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w199-nbd-fixed/`.

## W198 bundled psql `require_auth`/`requirepeer` (2026-12-28)

`crates/bin/psql/src/auth.rs` adds a libpq-compatible `AuthPolicy`:
`require_auth` parsing/validation in connectOptions2 order (password, md5,
gss, sspi, scram-sha-256, oauth, none; comma lists; all-negated `!method`;
duplicate/mixed/invalid errors before dial; explicit empty accepted but arms
an empty allowed set), enforced at each server AuthRequest / SASL mechanism
selection / channel-binding check with libpq's exact error text and before
credentials are sent. `main.rs` adds `requirepeer` on Unix-domain sockets
only via `pgclient::check_requirepeer_fd` (reusing pgclient's existing
SO_PEERCRED/getpeereid + getpwuid_r code; zero new `unsafe`, security
ratchet unchanged; TCP ignores it like libpq).
Options work via conninfo/URI/env. Tests: **135 unit + 117 integration**
(`cargo test -p psql`). Live Linux arm64 fast-profile bundled psql
(SHA-256 `a6715bd4...74e1`) in disposable `postgres:18 --network none`:
**37/37 cases identical** (rc/stdout/stderr) to official PG18.7 `psql` on
both official PG18.7 and W168 pgrust 0.4-beta servers, covering
allow/deny policies for SCRAM/md5/trust, negated/list/none mixes, empty
value, invalid tokens, duplicates, URI/env, Unix-socket requirepeer
match/mismatch/missing/empty and TCP ignore. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w198-psql-auth/`. Remaining:
GSSAPI/SSPI/OAuth exchanges and SCRAM pass-through keys fail closed;
x86_64/release artifact and hosted CI not run.

## W200 real stopped hot-standby PGDATA `pg_checksums` (2026-12-28)

Read-only `pg_checksums --check` (including `--wal-dir` checks) accepts
`DB_IN_ARCHIVE_RECOVERY` (state 5, immediate/crash-stopped standby) with a
`cluster is in archive recovery state` warning while keeping every checksum/
columnar/WALGEN/WAL check; `--enable`/`--disable`/`--repair-walgen` still
refuse `cluster must be shut down` byte-identically, and
`XactStatusOracle` trusts explicit CLOG statuses with `IN_PROGRESS`
fail-closed. New `scripts/ops/standby_pgchecksums_drill.sh` (offline
`test_standby_pgchecksums_drill.sh` **9 PASS**, wired into script-dry-runs)
builds a real primary -> physical hot standby via official PG18
`pg_basebackup`/`pg_verifybackup` on the W168 pgrust arm64 artifact with
`pgrcolumnar`/`pgrc_flush` + heap committed/rolled-back/open-txn workload.
Live on the rebuilt binary (`e5797c57...853f3c`): **11 checks + 7
negatives PASS** — fast-stop (SIGTERM, state 2), immediate-stop (SIGQUIT,
state 5), crash-kill (SIGKILL, state 5) copies pass read-only `--check
--wal-dir` and plain `--check` with identical before/after hashes, 0 bad
checksums/columnar/WAL generations, state-5 warning present, `--enable`
refused; negatives corrupt heap page, corrupt columnar part, corrupt WAL
magic, truncated WAL, empty/missing `--wal-dir` all fail closed. Tests:
`pg_checksums_cli` **26 unit + 74 CLI**, fmt/clippy clean,
security-ratchet OK. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w200-standby-pgchecksums/`.
Single-host small-scale experimental evidence (`production_supported=false`);
multi-node/fencing/scale, x86_64/hosted CI and online recovery checks open.

## W201 pg_waldump live cross-verification (2026-12-28)

New `scripts/ops/pgwaldump_crossverify_drill.sh` +
`scripts/ops/pgwaldump_crossverify.py` +
`scripts/ops/test_pgwaldump_crossverify.sh` (**22 PASS**, wired into
`verify-all.sh --lane script-dry-runs`). Live in disposable `postgres:18
--network none` with the W168 pgrust arm64 artifact:
- native official PG18.7 workload: **15/15 probes byte-identical**
  (stdout/stderr/rc) across official PG18.7, candidate and bundled W168
  `pg_waldump`; **28,333 records**, 0 diffs.
- pgrust pgrcolumnar workload: **15/15 probes PASS**, **26,926 records**;
  candidate vs bundled byte-exact; official structural match with only
  declared pgrust extension diffs normalized: **21** (pgrc rmid 150 18:
  DIR_CREATE 1, ROWID_RESERVE 2, ROWID_EXTENTS 2, PUBLISH 3, FILE_REF 4,
  ROW_UPDATE 6; Storage TABLE_DIR_GEN 3); 21 official unknowns matched,
  0 unexpected; `-D/--pgdata/--path/--stats-only` option equivalence PASS.
- clean zero-tail on fresh native/pgrust initdb clusters: unbounded official
  rc=1 `invalid record length ... got 0` while candidate/bundled rc=0 with
  empty stderr and identical stdout; bounded `--limit=1` all three tools
  identical (1 record).
Candidate `pg_waldump` sha256 `72d9b064...b1fd53`; evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w201-pgwaldump-crossverify/final/`
(`report.json`, `run.env`, `native/`, `pgrust/`). Limits: dump-level only
(not WAL replay/data recovery); official does not semantically decode pgrc/
Storage extension payloads (headers/LSN/length/tx/prev/stats compared); not
every RMGR/option; other PG minor versions, scale and x86_64/hosted CI open.


## W202 semi-automatic replication plan apply (2026-12-28)

New standalone `scripts/ops/apply_replication_plan.sh` consumes the W191
redacted mode-0600 plan (`format=pgrust-migration-replication-plan-v1`) and
semi-automatically recreates slots then subscriptions, with offline
`scripts/ops/test_apply_replication_plan.sh` (**102 passed, 0 failed**;
main agent wires it into `script-dry-runs`). Strict parser refuses
symlink/insecure plans (mode 0600/0400), unknown/malformed/duplicate fields,
unsafe identifiers, non-redacted conninfo, temporary slots and
missing/extra conninfo entries. Subscription conninfo is operator-supplied
in a mode-0600/0400 `--conninfo-file`
(`subscription=<db>.<name><TAB><conninfo>`), sent to psql via stdin only,
never argv/stdout/stderr/report/logs. Apply preflights target
connectivity/databases/owner roles/existing slots+subscriptions before any
mutation, skips exact-compatible existing objects idempotently, fails closed
on mismatches, creates missing slots first (`pg_create_physical_replication_slot`
/ `pg_create_logical_replication_slot`), then subscriptions (`CREATE
SUBSCRIPTION` with slot_name/create_slot/enabled/binary/streaming +
`ALTER SUBSCRIPTION ... OWNER TO`; `create_slot=false` when a plan slot
matches the subscription slotname else true). `--check`/`--dry-run` write
nothing (dry-run prints masked SQL); `--report-json` writes atomic mode-0600
status/count JSON with no secrets. Live on disposable `postgres:18
--network none` with native PG18.7 publisher+target clusters (arm64, no
pgrust artifact needed): dry-run/check exit 0; apply #1 created physical +
logical (`test_decoding`) slots and `w202_sub` (owner `app_owner`, enabled
true, stream parallel); subscription active in `pg_stat_subscription`,
initial 3 rows synced and streamed row 4 arrived; rerun applied 0/skipped 3;
negatives (insecure conninfo, wrong plan format, existing slot plugin
mismatch, missing owner) exit 1 with no mutation; secret scan clean. Real
W191 plan fixture accepted by `--check`. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w202-replication-plan/`
(`README.md`, `env.log`, `logs/`, `reports/`, `scripts/`). Still open:
apply is semi-automatic and requires an operator-supplied secrets file,
publisher-side old subscription/slot cleanup and subscriber resync (LSN
state resets); target must already have `wal_level=logical`, roles,
databases and tables; initial sync/worker health is not awaited by apply;
live validation is native PG18.7 arm64 only (pgrust-target live apply not
separately run, x86_64/hosted CI open); not production cutover
certification. See `docs/production/upgrade-live-results.md` W202.

## W204 continuous verification matrix tooling (2026-12-28)

Added `scripts/ci/workspace-tests-full.sh` (deterministic offline metadata
enumeration, sorted round-robin `--shard N/M`, `fuzzgen` excluded, `--plan`/
`--dry-run`/`--check`, timeout), `scripts/ci/sanitizers.sh` (`--plan`/
`--check` over ASan/TSan/pagepool TSan/Miri with digest-pinned Docker image
validation and explicit UBSan GAP), `scripts/ci/live-drill-matrix.sh` (both
`linux/amd64`+`linux/arm64` x build/smoke/sql/isolation/upgrade/backup/
benchmark/soak/observability with delegated dry-runs and exit-78 gaps for
unwired upgrade/backup/soak live execution), and `scripts/ci/live-crash-fuzz-modes.sh`
(explicit exit-78 live crash/fuzz GAP scaffold). Wired lanes
`workspace-tests-full` and `sanitizers` into `scripts/ci/verify-all.sh`;
nightly jobs for 8-shard full-workspace check, sanitizers, crash/fuzz live-gap
assertion, and offline matrix plan; quality-gates Miri/sanitizers via
`sanitizers.sh`; experimental `full-matrix-plan` plus opt-in `full-matrix`.
Offline tests: `test_workspace_tests_full.sh`, `test_sanitizers.sh`,
`test_live_drill_matrix.sh`, `test_live_crash_fuzz_wiring.sh` (all in
`script-dry-runs`) and `test_workflow_matrix.py` (in `script-lint`). Local
validation only: script-lint, script-dry-runs, doc-paths, security-ratchet,
new tests, local actionlint; evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w204-ci-matrix/`. **Hosted
Actions remained disabled (HTTP 422); no hosted runs are claimed.** Remaining
gaps: hosted execution evidence; live crash-simulator/fuzzgen modes;
upgrade/backup/soak live matrix orchestration; UBSan on pinned rustc 1.96.0;
full workspace Miri/sanitizer coverage; real full-workspace compile/test not
run locally. See `docs/ci-matrix.md`.


## W208 SQL divergence register + hunk-level semantic gate (2026-12-28)

Owner dispositions for all 13 remaining Linux SQL regression divergences are
recorded in `scripts/regress/sql_divergence_register.json`
(4 tie/unordered baseline countersigns, 7 accepted result-neutral plan-shape
entries with re-open triggers, `aggregates` parallel/Gather carve
`docs/design/carve-ratifications.md` §12, `sysviews` Gravity memory-context
carve §13; 118-hunk budget). `analyze_sql_divergences.py` validates
status/labels/hunk budget/coverage from the register, and
`scripts/ci/linux-full-regress.sh` always enforces the hunk-level semantic
gate after the separate raw policy summary (`--semantic-report` legacy no-op).
Offline analyzer tests **30 pass**; preserved W175 evidence (112 tests)
re-analyzes with `register_issue_count=0`, **0 real mismatches** and 118
classified hunks. Not a new live `pg_regress` run; hosted CI remains disabled.

## W217 monitoring dashboards (2026-12-28)

Added production Grafana dashboard artifacts under
`deploy/monitoring/dashboards/`: `pgrust-overview.json` (`uid=pgrust-overview`,
`schemaVersion` 39, 53 panel entries = 5 rows + 48 stat/timeseries panels,
78 PromQL targets, 8 variables including `datasource`/`job`/`instance`/
`node_job`/`node_instance`/`aux_job`/`aux_instance`/`mountpoint`; no secrets or
hardcoded datasource uid), `deploy/monitoring/dashboards/dashboards-provisioning.yaml`
(file-provisioning provider, no credentials), and
`deploy/monitoring/dashboards/README.md` (scrape/job assumptions matching
`deploy/monitoring/README.md`, variables, metric/panel/alert mapping,
provisioning/import steps, limits). Coverage: all 10 SQL contract metrics,
all 29 native `pgrust_instance_aux_*` gauges, all 26 watcher textfile metrics,
2 bridge-only timestamps, host `node_*`/`up`, thresholds mirroring
`alerts.yml`. Added stdlib validator
`scripts/ops/test_monitoring_dashboards.py` (parses JSON/schema/layout,
datasource/template refs, secret patterns, source-parsed metric contracts from
`alerts.yml`/`postgres_exporter.yml`/`metrics_queries.sql`/
`instaux/src/metrics.rs`/`pgrust_aux_bridge.py`/`pgrust_metrics_watcher.py`,
full contract coverage, optional `promtool check rules` with explicit SKIP if
absent; `--self-test` 9/9) and `deploy/monitoring/tests/test_dashboards.py`
(3 unittest cases). Validator PASS (`sql=10 native_aux=29 bridge_only=2
watcher=26 alert_exprs=39 allowed=75`; `panels=53 targets=78 metrics=75`;
`promtool: SKIP` absent locally, plus optional digest-pinned container
`promtool check rules` 78 rules SUCCESS), shell drill tests 13/13,
`doc-paths`/`script-lint`/`security-ratchet` pass. Docs updated in
`docs/runbooks/observability.md`, `deploy/monitoring/README.md`,
`docs/production/observability-live-results.md` (W217 section), and
`docs/production/{GOALS,README,verification-gaps}.md`. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w217-monitoring-dashboards/`.
**Limits:** static validation only — no live Grafana server/datasource
provisioning/render/screenshot, no recording rules or optional `queries.sql`
extension/memory-broker panels, still single-dev-host validation (no
multi-host/clean-host, x86_64/hosted CI); main agent to wire
`python3 scripts/ops/test_monitoring_dashboards.py` into `script-dry-runs`.

## W213 owner-gated release container path + hosted action-pin check (2026-12-28)

Added `container-release-plan` / `container-build` / `container-release` jobs
to `.github/workflows/release.yml`: disabled by default unless
`vars.ENABLE_CONTAINER_RELEASE == 'true'` plus explicit
`CONTAINER_REGISTRY`/`CONTAINER_REPOSITORY`/`CONTAINER_SIGN_MODE` vars and
registry/cosign secrets are set (fail-closed when enabled but misconfigured).
Enabled path builds per-arch Linux x86_64/aarch64 OCI images from validated
release tarballs with digest-pinned `postgres@sha256:5bf...` base and
syft 1.58.0 container SBOMs, refuses existing destination tags, pushes
per-arch `v<version>-amd64`/`-arm64` tags (never `latest`, no combined
multi-arch index), resolves immutable `@sha256:` digests, signs + attests
SBOMs with checksum-pinned cosign 2.4.1 (keyless GitHub OIDC or base64 key
secrets decoded to 0600 temp files), verifies with
`verify_container_image_signature.sh`, and uploads `container-release-evidence`
(report JSON, SBOMs, metadata, logs). `.github/workflows/supply-chain.yml`
adds an offline `action-pins` job running
`scripts/release/check_action_pins.sh --strict --check`; all 164 workflow
`uses:` references are full-SHA pinned. New
`scripts/release/test_release_container_workflow.py` (54 assertions) runs via
`test_container_signing.sh` (29 cases) in `script-dry-runs`; local validation
ran YAML/actionlint, bash -n/shellcheck/py_compile, `doc-paths`,
`script-lint`, `security-ratchet` and both tests. **Hosted execution not run
and not claimed** (owner registry/credentials/secrets + Actions currently
HTTP 422 on fork); no image pushed/signed/verified or hosted action-pins run
exists. Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w213-release-container-signing/`.
See `docs/release/container-signing.md`, `docs/release/process.md` §8, and
`docs/release/supply-chain.md`.

## W218 bundled psql `load_balance_hosts=random` (2026-12-28)

`crates/bin/psql/src/conninfo.rs` accepts libpq `load_balance_hosts=disable`
(default) and `random`, rejecting invalid/wrong-case/explicit-empty values
with `invalid load_balance_hosts value: "<v>"` before dialing, via
conninfo/URI/service/`PGLOADBALANCEHOSTS`. `main.rs` seeds `pg_prng` from
`pg_strong_random` (time/PID/address fallback), shuffles whole
host/hostaddr/port `HostTarget` tuples once per connection attempt with
libpq's inside-out Fisher-Yates shuffle, reuses that order for the
`prefer-standby` second pass and password-prompt retries, preserves
`target_session_attrs` failover, shuffles resolved TCP addresses, and reports
the actual connected host/port in errors and `\conninfo`. Uses existing
workspace crates only (`pg_prng`/`pg_strong_random`), zero new `unsafe`.

Tests: **137 unit + 118 integration** (`cargo test --offline --locked -p
psql`); 2 new main.rs unit tests (seeded shuffle bijection/pairing/
determinism, disable identity and host/hostaddr/port pairing), updated
conninfo parse/URI/env/invalid validation assertions, and 1 new integration
test `load_balance_hosts_random_permutes_hosts_and_forms` (disable first-host
identity, explicit/env/URI random over 32 attempts each reaching both healthy
fake hosts, hostaddr+host pairing, random+prefer-standby two-pass with and
without standby, unreachable-host failover, invalid/empty conninfo/env/URI
pre-dial). fmt clean; clippy no new warnings in added code; security ratchet
clean. Live Linux arm64 fast-profile bundled psql (SHA-256
`4ba214976d71f0df502f06de9a45ae02323ae27ecb5ba46bbc3f748f20b619e3`) built
in `w168-arm64-builder:rust1.96` and run in disposable
`postgres:18 --network none` against two real PG18.7 clusters (read-write +
`default_transaction_read_only=on`) compared with official PG18.7 psql:
**24/24 PASS** — disable conninfo/env first port 5 each; random conninfo
60/env 40/URI 40/hostaddr-list 30 connections each both ports reached with
zero psql errors/stderr; `target_session_attrs=read-only`/`read-write` with
random 24 each always matching port; unreachable-port failover 12 each;
invalid bogus/case/empty conninfo+URI/env errors identical rc/stdout/stderr.
Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w218-psql-load-random/`.
Remaining gaps: GSSAPI/SSPI/OAuth exchanges and pass-through SCRAM keys fail
closed; real streaming-standby and separate multi-A DNS live fixtures not
run; x86_64/release artifact and hosted CI not run.

## W223 Hearth memory observability (2026-12-28)

Added safe read-only Hearth page-pool accounting for operators:
`pagepool::accounting()` / `PoolAccounting` (allocator/env/default/pool
on/allocates, `Stats` claimed/warm/in-use/lazy_committed, resident
bytes/age, idle-tail default/switch/active/counters/times) and
`write_memctx_pool`; `pgrust: memctx` appends bounded `memctx: pool ...` lines
(pool off reports zeros/off; existing lines intact); `pgrust_memory_settings`
adds `pool_idle_tail` (`PGRUST_POOL_IDLE_TAIL`, default on Linux Hearth) and
`pool_peak_release` (`PGRUST_POOL_PEAK_RELEASE`) rows; `scripts/memory-broker-views.sql`
adds optional read-only `pgrust_memory_pool` (OID 9082, kind/name/value/source/
note rows: allocator, pool, warm split, resident, per-tag in-use, idle-tail),
with `deploy/monitoring/queries.sql` §11 query. No new `postgres_exporter`
metric or dashboard panel; docs updated (`connection-memory-analysis.md`,
`docs/runbooks/observability.md`, `deploy/monitoring/README.md`,
`docs/production/{GOALS,README,verification-gaps}.md`). Tests:
`pagepool` lib accounting tests, `gravity_hosts` pool/settings rows,
`scripts/ops/test_memory_views.py`, doc-paths/script-lint/security-ratchet;
evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w223-hearth-memory-observability/`.
Remaining: ≤1 MB/conn still unmet (W123/W128 ~1.08–1.26 MB/conn), no
per-connection live/stack reduction, mimalloc fields still mimalloc-specific,
no live Linux SQL/memctx execution in W223, no exporter metric/dashboard panel.

## W229 Hearth memory-pool metrics + dashboard (2026-12-28)

Surfaced the W223 `pgrust_memory_pool` SQL accounting through the monitoring
stack: `deploy/monitoring/postgres_exporter.yml`/`metrics_queries.sql` export
26 diagnostic `pgrust_memory_pool_*` gauges (claimed/warm_free/lazy_committed/
in_use_total/resident/warm_target/moved_vmas bytes, warm split by `part`,
in-use by `tag`, pool/build/idle-tail flags, cumulative idle-tail counters,
allocator info, resident age) from the optional view (superuser applies
`scripts/memory-broker-views.sql` first; resident series absent before the
first sweep; 10 original alert-contract SQL metrics unchanged and no new alert
rule); `deploy/monitoring/dashboards/pgrust-overview.json` gains the Hearth
memory-pool row (10 panels, ids 55-64; 64 entries / 6 rows / 58 panels / 105
targets / 101 metric tokens) with claimed/warm/in-use/resident and idle-tail
interpretation; validator covers 36 SQL names (10 alert + 26 diagnostics) plus
`pgrust_memory_pool` query checks and a 10th self-test mutation; dashboard
README/runbook/connection-memory-analysis/live-results and
`deploy/monitoring/README.md` updated; tests in
`deploy/monitoring/tests/test_dashboards.py` updated. Validation: validator
PASS (`sql=36 allowed=101`), self-test 10/0, 16 unittest tests OK, offline
live-drill self-test 13/13, `test_memory_views.py` 89 checks OK, cached
digest-pinned `promtool check rules` 105/105 `SUCCESS: 105 rules found`,
native PG18 disposable SQL smoke over the extracted queries/mock W223 table
`SQL_SMOKE_ON_OK`/`SQL_SMOKE_OFF_OK`, doc-paths/script-lint/security-ratchet
PASS. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w229-memory-pool-metrics/`.
Remaining gaps: static validation only (no live exporter/Prometheus/Grafana
scrape/render or SQL view run); optional view must be applied; pool panels are
diagnostic with no alert rule; no ≤1 MB/conn reduction (W123/W128 ~1.08–1.26
MB/conn) and no per-connection live/stack reduction; mimalloc-specific fields
remain limited; non-pool memory views not dashboarded; multi-host/clean-host/
x86_64/hosted CI open.

## W228 TLS/SCRAM migration/apply/encrypted backup validation (2026-12-28)

Live-validated TLS + SCRAM authentication across upgrade/migration/apply and
encrypted backup/PITR scripts in a disposable `postgres:18 --network none`
loopback container (ephemeral CA/server cert SAN localhost/127.0.0.1,
`ssl=on`, `hostssl ... scram-sha-256`, `hostnossl ... reject`, SCRAM roles,
mode-0600 `PGPASSFILE`, `PGSSLMODE=verify-full` + `PGSSLROOTCERT`):
`logical_upgrade.sh`/`cutover_drill.sh` native PG18.7 TLS/SCRAM -> pgrust
0.4 (`--globals --metadata --test-role-login`, role logins=2, TLSv1.3 + SCRAM
in server log), `native_pg_migrate.sh`/`cutover_drill.sh` pgrust 0.4
TLS/SCRAM -> native PG18.7 (`--convert-columnar-to-heap`), 7 migration/
cutover fail-closed negatives (wrong CA/password/`sslmode=disable`),
`apply_replication_plan.sh` TLS/SCRAM target+publisher (2 slots + 1
subscription synced with wait/health, idempotent rerun, publisher walsender
TLSv1.3, 6 fail-closed negatives, no secret leak in script outputs/reports and
password-redacted target server log evidence; PostgreSQL logs failed
`CREATE SUBSCRIPTION` conninfo under default `log_min_error_statement=error`,
so restrict/redact target logs or use a target-owned `passfile=` conninfo in
production), and encrypted
basebackup+WAL+`pitr_encrypted_cadence.sh` from a TLS/SCRAM native PG18.7
source (local 0600/offsite immutable 0444 ciphertext, 3 fail-closed
negatives, full T1 cadence PASS, offsite immutable fallback + PITR T2 PASS).
Fixed `basebackup_crypt.sh` local restore/verify failing on inherited
`PGHOST`/`PGPORT`/`PGUSER` env (explicit CLI args now tracked separately;
backup still honors libpq TLS env); hardened `apply_replication_plan.sh` psql
with `-w` and target postgres env (`PGPASSWORD`/`PGPASSFILE` unset);
documented libpq TLS/SCRAM source usage in help/runbooks. Offline:
`test_basebackup_crypt.sh` 261, `test_native_pg_migrate.sh` 98,
`test_pitr_encrypted_cadence.sh` 212, `test_apply_replication_plan.sh` 148,
`test_cutover_drill.sh` 23; bash -n/shellcheck; doc-paths/script-lint/
security-ratchet. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w228-tls-scram-migration/`;
details in `docs/production/upgrade-live-results.md` W228. Remaining:
single-container loopback small fixture only; temporary migration/cutover/
restore targets remain private Unix-socket trust auth (no target TLS
listener); pgrust-target TLS apply/outbound TLS subscription worker and
pgrust-source TLS encrypted backup/PITR not separately run; no multi-host/
DNS/service switch, production cutover certification, large scale, x86_64,
hosted CI, external PKI/CRL/mTLS/rotation; passphrase-only AES-CBC/PBKDF2 and
local 0444 offsite (no AEAD/KMS/rotation/cloud WORM); timer not fired.

## W231 Hearth memory observability + W229 metrics: live validation (2026-12-28)

Fresh Linux arm64 fast-profile pgrust artifact built from main `adece599da`
(`postgres` SHA-256 `d92fb1bb...`) live-validated in disposable
`postgres:18 --network none --user postgres`: `scripts/memory-broker-views.sql`
applies cleanly; `pgrust: memctx` existing lines plus four bounded
`memctx: pool ...` lines; non-superuser rejected; `pgrust_memory_pool` 50 rows
(6 kinds) and `pgrust_memory_settings` 163 rows with `pool_idle_tail`/
`pool_peak_release`; view/function grants verified; coherent pool movement
under small workload/concurrent sessions; all five W229 SQL queries (superuser
and least-privilege role) plus real cached `postgres_exporter` 0.21.1 scrape
(26 `pgrust_memory_pool_*` names / 48 series, `pg_up 1`, load-error 0);
mimalloc leg shows pool off/zeros and NULL resident -> 0 rows. 716/716
validation checks PASS; evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w231-live-memory-observability/`.
Remaining: single local arm64/fast-profile host, no live Prometheus/Grafana
render, no x86_64/clean-host/multi-host/hosted CI; view needs superuser apply;
diagnostic gauges only (no alert rule); mimalloc Hearth fields zero/off;
exporter default `wal` collector `pg_ls_waldir` denial and promtool style lints
open; observability only — ≤1 MB/conn still unmet (W123/W128 ~1.08–1.26
MB/conn), no per-connection live/stack reduction.

## W232 pgrust 0.4 TLS/SCRAM target/source follow-up validation (2026-12-28)

Live-validated the W228 follow-up TLS combinations in two disposable
`postgres:18 --network none --user postgres` arm64 loopback runs (official
PG18.7, W199 pgrust 0.4-beta artifact `f1f6ea6`; ephemeral CA/server cert
CN=localhost SAN DNS:localhost/IP:127.0.0.1, `ssl=on`, `hostssl ...
scram-sha-256`, `hostnossl ... reject`, SCRAM roles, mode-0600 `PGPASSFILE`,
`verify-full`): (1) `apply_replication_plan.sh` targeting a pgrust 0.4
TLS/SCRAM target where the pgrust subscription/outbound apply worker connected
to a native PG18.7 TLS/SCRAM publisher over TLSv1.3 + SCRAM (2 slots + 1
subscription synced with `--wait-sync-timeout`/`--require-worker-healthy`/
`--max-lag-bytes`, waited_ms=297 lag_bytes=0, streamed row 4, idempotent
rerun, 6 wrong-CA/wrong-password/`sslmode=disable` negatives with no mutation;
publisher log SCRAM=8/TLS=8; pgrust target log negatives counted; secret sweep
and password-redacted public server logs; official PG18 `psql` used over TLS
because the W199 bundled pgrust `psql` predates W183 client TLS); (2) pgrust
0.4 TLS/SCRAM source with encrypted WAL archive (27 entries = 4 segments + 1
`.backup` + 22 `.pgrc`, W226 v2 HMAC manifests) and encrypted basebackup
(32,778,272 B, local 0600/offsite immutable 0444), wrong-CA/password/
`sslmode=disable` and wrong-passphrase MAC negatives fail closed, gated
`pitr_encrypted_cadence.sh --mode pgrust --experimental-pgrust-pitr` no-gate
exit 3 + verify-only PASS + T1/T2 PITR PASS (timeline 2, pgrust target +
`pg_checksums --check`, RTO 3s) with source TLS env inherited and reports/
history `experimental=true`/`production_supported=false`/`source_flavor=pgrust`
mode 0600; immutable offsite restore fallback + `pg_verifybackup` PASS.
No script behavior changes (W228 fixes sufficient). Offline tests:
`test_apply_replication_plan.sh` **151**, `test_basebackup_crypt.sh` **278**,
`test_pitr_encrypted_cadence.sh` **304**, `test_wal_archive_crypt.sh` 146;
`bash -n`/shellcheck/doc-paths/script-lint/security-ratchet PASS. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w232-pgrust-tls-followup/`;
details in `docs/production/upgrade-live-results.md` W232 and
`docs/production/pitr-pgrust-live-results.md` W232. Limits: single-container
loopback small fixtures; temporary migration/cutover/restore targets stay
private Unix-socket trust auth; pgrust remains beta and gated PITR remains
experimental (`production_supported=false`); no multi-host/DNS/service
switch/cutover certification/large scale/x86_64/hosted CI/external PKI/CRL/
mTLS/cert rotation; passphrase-only AES-256-CBC/PBKDF2 + W226 HMAC-SHA256
(no AEAD/KMS/cloud WORM); timer not fired.

## W234 live Prometheus scrape, PromQL + Grafana validation (2026-12-28)

Live-validated the W229 monitoring stack on one local arm64 Docker host using
the fresh W231 pgrust artifact (`postgres` SHA-256 `d92fb1bb...`) in a
disposable private bridge with real `postgres_exporter` 0.21.1 (repo
`postgres_exporter.yml`), Prometheus 3.17.0, Alertmanager, node_exporter, and
freshly pulled Grafana 13.4.1. Results: `pg_up 1`, load-error 0, all 26
`pgrust_memory_pool_*` names / 48 series with nonzero live pool values, 8/10
present alert SQL metrics (lag/wal-receiver absent on primary/empty), 39
repo alert rules loaded (names match, 0 firing), all 105 dashboard targets
and 39 alert expressions parse/type OK in Prometheus API (instant + range;
41 dashboard targets non-empty, 64 legitimately empty without
aux/watcher/standby/systemd/TLS-report fixtures), Grafana dashboard
provisioned (`uid=pgrust-overview`, 64 panels, 105 targets match repo) with
7/7 live datasource queries; image render SKIP (no renderer plugin). No
defect found (docs/evidence only); offline gates dashboard self-test 10/0,
validator PASS, unittest 16, memory-views 89, drill 13/13, doc-paths/
script-lint/security-ratchet PASS. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w234-live-prometheus-metrics/`;
details in `docs/production/observability-live-results.md` W234. Limits:
single local arm64 host/server; no Grafana image render/browser UI; no
Alertmanager notification retest; no systemd/node or aux/watcher/standby
fixtures; optional view needs superuser apply; pool gauges diagnostic (no
alert rule); no multi-host/clean-host/x86_64/hosted CI; exporter default
`wal` collector denial and promtool style lints open; observability only —
≤1 MB/conn still unmet (W123/W128 ~1.08–1.26 MB/conn), no per-connection
live/stack reduction.

W236 adds local encrypted backup retention/prune tooling
`scripts/ops/prune_backup_stores.sh` +
`scripts/ops/test_prune_backup_stores.sh`: report-only `--check`/`--dry-run`
or `--apply --confirm-retention`; strict local mutable v2/v3 basebackup/WAL
manifest + ciphertext SHA-256/byte validation before mutation; basebackup
keep-last/max-age/protected labels; WAL restore-window protection from oldest
retained basebackup minus safety margin (default 3600s; timeline history +
newest backup-history + kept-segment pgrc protection; all-WAL prune refused);
quarantine-rename apply + atomic manifest rewrite; immutable/offsite refused;
atomic 0600 JSON report. Offline **121** cases PASS; arm64
`postgres:18 --network none` live prune + retained verify + restore/PITR +
untouched immutable offsite + fail-closed tamper/offsite/WAL-only negatives +
secret sweep PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w236-backup-retention/`).
Limits: local mutable stores only; no cloud WORM/remote transport/lifecycle/
automatic schedule firing; no MAC HMAC recomputation without key (run crypt
verify tools separately); no logical dump prune; single-host arm64 live; prior
gaps unchanged.

## W237 memory accounting gaps: stacks + allocator retained (2026-12-28)

- **Closed (code + live small-container evidence):** `memctx` stack census
  fixed (typed `Vec<u8>` mincore tag vector — pre-existing `i32` inference bug
  — and isolated pinned low page excluded from `high_water_kb`, reporting
  `pin_excluded_kb`; live `region_kb=368188 resident_kb=192 high_water_kb=192
  pin_excluded_kb=4`, was `high_water_kb=368188`); process-wide
  `thread_stacks` measured from Linux `/proc/self/smaps`
  (`pagegive::thread_stacks()`: main+pthread mapped/resident/main/largest/
  locked) in `memctx: stacks`, `pgrust_memory_pool` kind `stack` (8 rows) and
  `pgrust_memory_reconcile` term `thread_stacks` (now resident Rss, was NULL;
  + mapped/info rows); `allocator_retained` defined as
  `max(0, allocator_resident - live + not_resident_heap)` with
  `live_source=allocator_count|accounts_door1`, Hearth
  `pool_present_free` lower bound, mimalloc `allocarena` committed-slice
  fallback when VMA naming unavailable, and full inputs/source in
  `memctx: allocator_retained` and `pgrust_memory_pool` kind `retained`
  (14 rows; `pgrust_memory_pool` 50→72 rows/6→8 kinds; no OUT-column change,
  no exporter/dashboard change; W229 SQL queries unchanged). Rust tests
  updated/added; memory-views contract 103 checks; security-ratchet clean.
- **Live:** fresh Linux aarch64 fast-profile artifact `postgres` SHA-256
  `a7010bd7...` (isolated caches, W231 method) in disposable `postgres:18
  --network none --user postgres`, three legs (default Hearth,
  `PGRUST_ALLOCATOR=mimalloc`, `PGRUST_ALLOC_COUNT=1`): views applied, both
  memctx captures, grants/non-superuser rejection, 72-row view invariants,
  snapshots coherent under workload/concurrent sessions/idle (3 stacks added
  during sessions), reconcile/accounts fields, all five W229 SQL queries and
  full `metrics_queries.sql` rc 0/no ERROR, no panic/assert/crash; validation
  **723/723 PASS**. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w237-memory-accounting-gaps/`;
  docs `connection-memory-analysis.md` W237, `observability-live-results.md`
  W237, `observability.md`, `queries.sql` §11.
- **Honest limits:** accounting only — **≤1 MB/conn target still unmet**
  (~1.08–1.26 MB/conn W123/W128), no per-connection live/stack reduction;
  single local arm64 Docker/fast-profile host (three separate disposable
  servers), no x86_64/clean-host/multi-host/hosted CI; optional views require
  superuser apply; `thread_stacks` Linux smaps estimate only (not macOS);
  `allocator_retained` remains an accounting composition (Hearth has no
  allocator-internal retained stat; mimalloc committed-slice fallback excludes
  `allocarena::own` and `PGRUST_ALLOC_ARENAS=0` OS arenas and reports
  unavailable); no live Prometheus/Grafana/exporter scrape in W237.

W238 adds scheduled local encrypted backup/WAL retention pruning systemd units
`deploy/backup/pgrust-backup-prune.service` + `.timer` and wrapper
`scripts/ops/prune_backup_stores_systemd.sh` (deliberate failure policy,
`PRUNE_*` env knobs in `deploy/backup/pgrust-backup.env.example`, fixed
`--apply --confirm-retention`, no eval/secrets/offsite/immutable/extra-arg
bypass; offline `test_prune_backup_systemd_units.sh` **206** host / **205**
container cases PASS, W236 121 unchanged). Live-fired under real systemd 257
PID1 in a disposable privileged arm64 `postgres:18` container (0 failed
units): timer-triggered unset/invalid env and immutable-offsite failures
exited 2/1 with service `failed`, timer `active/waiting`, no mutation; valid
timer pass pruned b1 + 4 old WAL entries (mode-0600 report, idempotent auto
rerun `pruned=0`), retained verify + restore/PITR timeline 2 + secret sweep
PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w238-systemd-prune-timer/`).
Limits: disposable privileged container/systemd not real host/VM,
container-only rapid-fire timer drop-in, local mutable stores only (no cloud
WORM/remote transport/immutable retention/automatic key rotation), single
arm64 small fixture, no x86_64/hosted/multi-host CI.

## W241 independent MAC key / KMS hook + pgrust 0.4 TLS/SCRAM gated PITR (2026-12-28)

Live-validated the W230 independent MAC key and operator KMS MAC-unwrap hook
(with W226 encrypt-then-MAC, W228/W232 TLS/SCRAM, W227 gated pgrust PITR) in a
disposable arm64 `postgres:18 --network none --user postgres` container
(official PG18.7, OpenSSL 3.5.10, W199 pgrust 0.4-beta): pgrust TLS/SCRAM
source (`ssl=on`, `hostssl ... scram-sha-256`, `hostnossl reject`, by-reference
columnar) with a random 64-byte raw independent MAC key file (0600) and KMS
MAC unwrap hook produced encrypted basebackup (32,778,272 B local 0600/offsite
0444, W230 v3 manifests `mac_key_source=independent`/`mac_key_id`) and 27
encrypted WAL entries at quiescence / 30 final (6 segments + 2 `.backup` + 22
`.pgrc` after KMS basebackup leg, v3 local/immutable), verified/restored/fetched
via CLI and `BASEBACKUP_MAC_*`/`PITR_ENCRYPTED_MAC_*` env; KMS hook passed
basebackup backup/verify/restore and cadence verify-only (`mac_kms_hook=true`);
gated `pitr_encrypted_cadence.sh --mode pgrust --experimental-pgrust-pitr`
no-gate rc3 + verify-only PASS + T1/T2 PASS (markers 2/3, items=20, events
4000/5000 checksum match, timeline 2, pgrust target/`pg_checksums --check`,
RTO 3s/recovery 2s T1 + 4s/3s T2, reports/history 0600 `mac_alg=hmac-sha256`/`mac_key_source=independent`/
`mac_key_id`/`authenticated=true`/`pgrc_archive_parts=22`,
`experimental=true`/`production_supported=false`); 58 fail-closed negatives
(missing/wrong/short/0644 MAC key, tampered source/id/ciphertext/metadata/v3
header/immutable manifest, wrong CA/password/`sslmode=disable`, wrong
passphrase restore/fetch/full drill, KMS hook fail/short, cadence tamper/wrong
key) with no target publish, secret sweep clean (MAC key/passphrase never
argv/logs/reports). Offline regression tests: `test_basebackup_crypt.sh`
**317**, `test_wal_archive_crypt.sh` **182**, `test_pitr_encrypted_cadence.sh`
**341**; bash -n/shellcheck/doc-paths/script-lint/security-ratchet PASS. No
production script bug exposed. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w241-independent-mac-tls-pgrust/`;
details in `docs/production/pitr-pgrust-live-results.md` W241 and
`docs/runbooks/backup-restore-pitr.md` §5.1.2/§5.1.3. Limits: small-scale
arm64 single-container experimental gated pgrust (`production_supported=false`;
native PG18 remains the production PITR path); passphrase-only AES-256-CBC/
PBKDF2 + W230 independent MAC/KMS operator hook (no AEAD/GCM, no built-in
external KMS/HSM/cloud client, no cloud WORM, no automatic rotation);
temporary restore target private Unix-socket trust; independent-MAC
verify-only authenticates ciphertext without decrypting so wrong passphrase
fails at restore/fetch/full drill; no multi-host/DNS/x86_64/hosted CI/scale
RTO-RPO SLA.

## W243 offsite/WORM provider contract and manager (2026-12-29)

- **Delivered:** provider contract v1
  (`docs/production/offsite-worm-provider-contract.md`), manager
  `scripts/ops/offsite_worm.sh`, local reference provider
  `scripts/ops/offsite_worm_local_provider.sh`, reusable local fake WORM
  fixture `scripts/ops/test_offsite_worm_fixture_provider.sh`, shared
  `scripts/ops/offsite_worm_lib.sh` + `scripts/ops/offsite_worm_json.pl`, and
  offline `scripts/ops/test_offsite_worm.sh` **300 passed** host + container.
  Contract fixes provider CLI (`put`/`stat`/`get`/`list`, config FILE,
  credential refs/env chains never argv/logs), strict result schema
  `pgrust-offsite-worm-provider-result-v1`, write-once/idempotent/conflict
  semantics, stable version IDs, retention proof/clock tolerance, manager
  journal/report/status schemas, no-secret/bounded-output/timeout rules, and
  revocation/delete/rotation boundaries. Local reference reports
  `worm_proven=false`/`mode:none`/`retain:null` (0444/append-only is NOT WORM);
  fake WORM fixture is a local test stub only, NOT cloud WORM.
- **Live validation:** disposable arm64 `postgres:18 --network none --user
  postgres` (PG18.7/OpenSSL 3.5.10/Perl 5.40.1) generated real encrypted
  W214/W230 basebackup (24,606,752 B, v3 manifests, immutable offsite),
  W210/W230 WAL archive (5 objects incl `*.backup`, immutable offsite), and
  W203/W230 logical dump (1,616 B, immutable offsite) with independent MAC
  key `w243-live-mac-1`; native offsite verify PASS; manager dry-run no
  provider calls/writes; local-reference ship/verify PASS with
  `worm_proven=false` warning; fake-stub WORM COMPLIANCE+30d retention
  ship/verify PASS with `--require-worm`; negatives (local --require-worm
  rejected, tampered/missing remote, mode_none/expired/short/false_proof/
  malformed, overwrite conflict remote unchanged, partial failure stored=3/
  failed=1/skipped=1 run FAIL) fail closed; journal/report/config modes 0600;
  secret sweep PASS. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w243-offsite-worm-contract/`.
- **Honest limits:** contract + local reference + local fake/stub WORM only;
  W244 fake-AWS adapter + W243 manager integration live PASS; no owner credentials/real cloud run/cloud
  WORM certification (W244 fake-AWS adapter + manager integration PASS, real cloud not run); backup scripts still have no
  remote transport; no deletes/retention expiry/automatic re-upload/rotation
  automation; no `verify-all.sh` edit/new test wiring in W243; prior gaps
  unchanged.

## W239 per-connection memory reduction (2026-12-28)

- **Delivered:** four bounded changes on current main — `mcx::session_root`
  starts with the 1 KiB small first block (new `new_start_small_wholesale`
  for GravityPointRun), lazy init-file relcache L1 shells (L2 cores still
  published/adopted; only 22 nailed entries eager, non-nailed adopt via
  `miss_via_l2`; entries 139→28, estimated heap 122,320→24,640 B/conn),
  idle zero-stack/TLS trim at release/passivation (stack resident 192→180
  KiB/conn), and smaller per-session contexts (MessageContext 16→8 KiB,
  PqComm 16→12 KiB, ErrorContext/TransactionAbort/RecordTransactionCommit/
  GravityPointRun small starts). Context forest 330,624→262,016 B/conn at 500.
- **Live (fresh Linux arm64 fast-profile artifact `postgres` SHA-256
  `cd9de5b7...`, isolated W231/W237 builder caches, disposable `postgres:18
  --network none --user postgres`):** paired W237-baseline vs W239 default
  idle RSS/PSS MB/conn at **100 / 500 / 1,000 / 5,000** connections:
  **0.721→0.590 / 1.007→0.902 / 1.062→0.922 / 1.150→0.887** (saving
  0.105–0.263 MB/conn), all 0 errors/timeouts/cancels, threads/fds unchanged
  (+1/+5 per connection). The measured idle floor is therefore **≤1 MB/conn at
  all four measured scales**; CRUD/DDL/SQL (joins/aggregates/views/sequences/
  temp/savepoints/prepared/catalog), cross-connection DDL invalidation,
  optional views snapshots, and official `pg_checksums --check` (950 files /
  2,904 blocks / 0 bad) passed; Rust tests mcx 231, relcache 55, pqcomm 28,
  postgres 80, xact 26/1 ignored, backend_startup 23, gravity_exec 299;
  clippy/fmt/security-ratchet/doc-paths/script-lint pass. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w239-memory-reduction/`; docs
  `connection-memory-analysis.md` W239.
- **Honest limits:** short local arm64 Docker fast-profile idle legs only;
  **not** a 24–72 h soak, 5k+64 active validation, isolated-host p99, or
  x86_64/clean-host/multi-host/hosted CI; lazy init-file shells still need
  full cold-planning/EXPLAIN(BUFFERS) + reactivation-latency regression gates;
  residual ~0.40–0.45 MB/conn Hearth-pool/allocator geometry plus ~0.25–0.29
  MB/conn live contexts/24 KiB heap/~180 KiB stack/TLS remains.

## W244 AWS S3 Object Lock WORM provider adapter (2026-12-28)

New `scripts/ops/offsite_worm_s3_provider.sh` implements the W243 AWS S3
Object Lock provider contract (`put`/`stat`/`get`/`list`, schema
`pgrust-offsite-worm-provider-result-v1`, provider `aws-s3-object-lock`) with
`scripts/ops/fixtures/fake_aws_s3api.pl` fake CLI/store and
`scripts/ops/test_offsite_worm_s3_provider.sh` (**272 passed, 0 failed** host
and `postgres:18 --network none` container; bash -n/shellcheck/perl -c
clean). It uses bash 3.2+ and Perl core JSON modules (official `postgres:18`
has no python3/jq/aws); config is mode-0600 non-symlink JSON/key=value with
strict field/key/bucket validation; credentials are inherited only by `aws`
(never read/copied/logged/argv). `put` validates local SHA-256/bytes before
AWS, checks existing key first (identical + adequate lock -> `exists`, any
difference/expired/shorter retention -> fail closed no overwrite), conditionally
creates with `--if-none-match '*'` + Object Lock mode/retain-until +
checksum/metadata (+ optional SSE-KMS/storage class), and proves lock via
post-put `head-object` (`worm_proven` true only with mode/VersionId/future
requested retention/ContentLength/sha+bytes). `stat` reports actual proof;
`get` pins VersionId, verifies expected/metadata, atomically publishes private
0600 temp via no-overwrite hardlink (`present`, diff/symlink
refused, temp cleanup); `list` bounded pagination. Live stub in disposable
arm64 `postgres:18 --network none --user postgres` used a real 131104-byte
OpenSSL AES-256-CBC/PBKDF2 encrypted artifact with fake AWS: put/idempotent/
stat/get+decrypt/list+pagination/overwrite+missing-lock+expired+mismatch+
missing-object negatives/secret sweep PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w244-offsite-s3-provider/`).
Docs: `docs/production/offsite-worm-s3-provider.md`,
`docs/runbooks/backup-restore-pitr.md`. **Limits:** fake AWS only — **no real
AWS S3/Object Lock/IAM/KMS/network validation** (operator real-bucket drill
required); no W243 manager live wiring yet (`verify-all.sh` untouched); no
credential provisioning/rotation/CRL/lifecycle/deletion/retention monitoring/
bucket creation/multipart/retries/CLI fallback/clock override; list does not
fetch per-object head proof; no SSE-C/DSSE-KMS/legal hold.

## W242 KMS/HSM key rotation lifecycle for encrypted backup stores (2026-12-29)

Added `scripts/ops/backup_keyring.sh` and `scripts/ops/test_backup_keyring.sh`
(**145 offline cases PASS**): non-secret references-only owner-only 0600 TSV
keyring `pgrust-backup-keyring-v1` (`key_id`, `role`
`encryption-passphrase`/`kms-envelope`/`mac-key`/`mac-kms`, provider file or
operator wrap/unwrap command + optional mac-kms envelope, `active`/`retiring`/
`retired`, timestamps/notes; rejects secret-looking fields, traversal,
symlinks, loose permissions/owners, invalid/duplicate ids; no command execution
in `check`/`status`/dry-run); read-only `status` classification/ref/count
reports; fail-closed `verify-all` across mixed key epochs (passphrase v2 trial,
exact KMS/independent-MAC ids, existing basebackup/WAL/offsite-immutable script
invocations + read-only local logical verification, decrypt-to-`/dev/null` key
checks, atomic 0600 no-secret JSON reports); batch local logical `kms-envelope`
`rekey-logical` (dry-run default; `--apply --confirm-rotation`; optional
independent MAC file/KMS-hook rotation; immutable/offsite refused; idempotent;
ciphertext/.sha256 unchanged; batch `.meta` rollback); and safe `retire`
(refuses while any artifact refs/needs/verifies key or verification fails;
`--apply --confirm-retire` atomically rewrites keyring status with mode 0600
fsync; never deletes key material/commands). Live-validated in a disposable
arm64 `postgres:18 --network none --user postgres` container (PG18.7/OpenSSL
3.5.10/Perl 5.40.1, no python3): real KMS-envelope logical, WAL
`archive_command` and basebackup epoch1 (pass-1/mac-1 v3, immutable offsites)
rotated to epoch2 (pass-2/mac-2/mac-hook-2); `rekey-logical` apply PASS and
idempotent/immutable-refusal PASS, `verify-all` **21/21** mixed artifacts PASS,
`retire` refused for old refs and safe-retire fixture PASS (key material
retained), wrong/missing-key FAIL reports, 7 fail-closed negatives, secret
sweep PASS; evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w242-keyring-rotation/`. Docs:
`docs/production/kms-hsm-key-rotation.md`,
`docs/runbooks/backup-restore-pitr.md`. Limits: manual operator keyring/rotation
(no automatic scheduler or `retire_after_utc` enforcement), no built-in
external KMS/HSM/cloud client (operator hooks/key files only; keyring file
integrity not authenticated/HSM-backed), AES-256-CBC/PBKDF2 + W226/W230
HMAC-SHA256 (no AEAD/GCM), immutable/offsite WORM artifacts cannot be rekeyed
in place (forward epoch rotation), WAL epoch directories per MAC key id, no
cloud WORM/remote transport/real HSM validation, single arm64 small container
run/no x86_64/hosted CI, prior gaps unchanged.

## W246 clean 24 h 3,000-connection Linux x86_64 VPS soak (2026-12-30)

- **Evidence:** `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w246-vps-clean-soak/`
  (`README.md`, `evidence/soak-run-24h/soak/*`, `evidence/art/*`,
  `reanalysis-summary.json`, `SHA256SUMS`); full record in `docs/production/soak-linux-results.md` W246.
- **Artifact/run:** local x86_64 `dist`/`main_main/full` from `2e28f540c6`
  (`postgres` SHA-256 `826de9ed...`), fresh Ubuntu 24.04.3 VPS (2 vCPU,
  ~3.8 GiB RAM, unprivileged `pgrustlab`), fresh data-checksum `initdb`,
  loopback port 55432, `max_connections=6000`, default `PGRUST_POOL_IDLE_TAIL`,
  PG18.7 `pgbench`, `soak_long.sh` 3,000 idle / 0 active / 10×30s ramp / 24h /
  30s samples / 300s checkpoints, default thresholds unchanged.
- **Result:** PASS all 7 checks; 2,892 samples / 86,676 s; cadence
  `max_gap_s=31.0`, `gap_count=0`, `missed_intervals=0`; 289 checkpoints;
  3,000/3,000 connections, 3,035 threads peak, server alive; 0 errors/
  timeouts/cancels/sampler/server; RSS baseline 387.121 MB / peak 3,154.344 MB
  / steady 2,566.438 MB / end 2,187.988 MB; **0.7264 MB/conn** (peak-delta
  0.9224, limit 1.0); slope **−3.428 MB/h** (R² 0.0860, 2,881 hold points,
  limit 1.0); PSS baseline 367.366 MB / peak 3,145.363 MB; clean shutdown
  (`cleanup_rc=0`). Local `soak_report.py` re-analysis matches `summary.json`
  on all keys except `generated_at`. Host `tcp_max_syn_backlog=256` warning
  recorded and not tuned (all connections succeeded). VPS4 temporary data/
  artifact and temporary authorized key removed after collection.
- **Honest limits:** one 24h 3,000-idle run on a single 2-vCPU/4-GiB cloud VPS
  over loopback; not 72h G3, not 5k connections, not active/OLTP, no p99
  latency, no passivated-floor/reconnect-storm, no native PG18 comparison, no
  multi-run variance, no HA/power-loss component, no hosted CI run; local
  dist/full build, not a signed release tarball. Thresholds unchanged; prior
  W133/W139 gap-tainted history remains documented.
