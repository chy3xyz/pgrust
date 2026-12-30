# Replication and Failover Runbook

Status: operational runbook for pgrust `v0.4-beta` and PostgreSQL 18, covering
the analytical-replica wedge and the reproduction harness in
`scripts/replication/`. Companion documents:
`docs/runbooks/backup-restore-pitr.md` (backup, restore, PITR),
`docs/runbooks/operations.md` (server runtime baseline), and
`docs/production/GOALS.md` (production-readiness goals).

External fencing helper adapters for the experimental etcd-backed HA
supervisor (`pgrust-ha`) are documented in
`docs/production/ha-fencing-providers.md` (W252; Redfish/IPMI/SSH
provider contract + scripts under `scripts/ha/`; offline fake-stub
tests only, no real BMC/cloud/STONITH validation, operator-owned
provider correctness/audit/dual control, `production_supported=false`).

**Production posture:** native PostgreSQL 18 is the source of truth. pgrust
`v0.4-beta` is a **read-only analytical replica / query engine** fed from that
native source. pgrust is **not** a production primary and **not** a supported
failover target; keep native PostgreSQL 18 PITR, backups, and native-to-native
standby promotion as the data-safety path. See `README.md` ("Status": keep
Postgres as the source of truth for data you cannot afford to lose) and
`docs/production/GOALS.md` (Wedge 1).

**Honesty status of replication support in this checkout (2026-12-23):** the
repository contains substantial implementations of physical streaming,
standby recovery/promotion, basebackup, and logical replication (cited in §1).
The harness in `scripts/replication/` validates them with disposable or
explicitly guarded test instances. First live pgrust-target results were
recorded in `docs/production/replication-live-results.md` (W25, disposable
macOS arm64 dev build `bd3510b`, official PG18.7): logical subscriber,
snapshot fallback, and physical hot-standby streaming/read-only checks passed;
the default pgrust promotion gate exited 3 without promoting. W125 extended
this on a fresh Linux aarch64 `fast-profile` artifact (official PG18.7):
experimental pgrust `pg_promote()` + timeline bump + post-promote writes/reads
and data checksums passed on disposable clusters, along with bounded
sustained/reconnect/standby-crash stress, manual TLS verify-full + SCRAM
streaming/promotion, and existing-primary passfile mode with cleanup. W127
then added automated `--tls-scram` options to `physical_failover_drill.sh`
(disposable self-signed cert, `sslmode=verify-full`, `scram-sha-256` passfile,
non-SSL rejection, TLSv1.3 verified on client/replica/walsender/post-promote)
and a gated `ha_splitbrain_drill.sh --experimental-split-brain` scenario:
unfenced old native PG18 primary remained writable after pgrust promotion,
timelines 1 vs 2 diverged with timeline history on the promoted node, naive
old-primary rejoin failed (rebuild required), rebuild from the promoted pgrust
node plus a two-level native cascade passed, and bounded RPO/RTO under an
injected replication gap showed 20 lost rows / 3048 bytes lag / ~126 ms RTO.
Those are disposable-artifact characterization results, **not** production
evidence: pgrust promotion remains gated/experimental, HA fencing/quorum/
split-brain prevention is not implemented, and long-duration/soak,
release/x86_64, and CI wiring remain **NEEDS-VERIFICATION**. W140 then
live-validated synchronous replication in disposable Linux drills (pgrust
primary -> two pgrust standbys, plus native PG18 primary -> pgrust sync
standby): `synchronous_standby_names` syntax/range validation, `FIRST` priority
takeover, `ANY` quorum, `remote_apply`/`on`/`remote_write` wait semantics with
replay paused, `SyncRep` wait event and `pg_cancel_backend` warning, dead sync
standby blocking (no silent RPO>0 success), and promotion preserving acked
commits (timeline bump, empty `pg_stat_replication`, clearing copied sync
config on the promoted node). W142 extended that drill with `--tls-scram`
(TLS verify-full/SCRAM on clients, walsenders, and post-promote),
prepared-transaction (`PREPARE TRANSACTION`/`COMMIT PREPARED`) SyncRep waits
plus dead-standby boundary, a bounded concurrent high-load commit sanity check,
and experimental CI wiring (`sync-rep` job). W148 added a bounded sustained
soak (`--soak-seconds` default 30, `--soak-workers` default 4; p50/p95/p99
latency, throughput, acked-row verification on primary + sync standby, with
SIGSTOP pause and kill/restart fault injection and a `statement_timeout`
C-semantics probe) and `--replica-flavor native` for pgrust primary ->
official PG18.7 synchronous standbys; live trust, TLS/SCRAM+2PC+soak, and
cross-flavor native runs PASSed on the reused Linux aarch64 artifact (no Rust
change/bug found). W150 added `--cascade` (primary -> sync s1 -> cascading s3:
a cascading walsender is never a synchronous candidate, `sync_priority=0`/
`sync_state=async` even when s1's `synchronous_standby_names` names s3;
acked rows flow through the cascade; with s1 replay paused primary
`remote_apply` waits on `SyncRep` while s3 receives received-not-replayed WAL;
dead s3 does not block primary sync commits; s3 follows s1 promotion to
timeline 2) and `--promotion-chain` (rebuild s3 from promoted s1 with official
`pg_basebackup`, attach as sync standby, write acked rows, promote s3 to
timeline 3 preserving acked rows/checksum, clear copied
`synchronous_standby_names` with the same block-until-cleared behavior; TLS
verified across the chain). Live trust 120 s soak (87,435 acked, p50/p95/p99
3.389/6.397/9.413 ms), TLS 60 s soak (45,992 acked, 3.117/5.974/8.908 ms) and
native 30 s soak with cascade+chain PASS, 0 worker errors (34 offline tests).
W156 adds `--partition-proxy` (deterministic localhost TCP proxy freeze/drop/
reconnect + bounded per-direction delay) and `--cert-rotation` (requires
`--tls-scram`; disposable CA/leaf + SCRAM password/passfile reload with new
serial/fingerprint/not_after verification, old-session survival and walsender
reconnect). Live trust 20 ms-delay proxy run (acked rows 500..512, latency p99
88.3 ms, 10 s soak 237 acked) and TLS/SCRAM 50 ms-delay cert-rotation+proxy run
(serial 1001->2002, old connection preserved, old CA rejected, old password
rejected/new accepted, 10 s soak 91 acked, latency p99 152.2 ms) PASS on the
reused Linux aarch64 artifact; 60 offline tests. W159 adds
`--partition-failover` (requires `--partition-proxy`; `--failover-fence-policy
unfenced|stop`): fresh partition-triggered failover chain with proxy drop
blocking a sync commit on `SyncRep` (canceled; C cancel completes locally
without sync ack), old primary local-only rows while unfenced or manually
SIGSTOPped with `stop`, s1 promoted to TLI2 while old primary stays TLI1,
acked rows/checksum preserved on promoted and local-only rows excluded,
inherited `synchronous_standby_names` cleared, old primary wiped and
rebuilt/rejoined from promoted s1 via official `pg_basebackup`/`pg_verifybackup`
(async then sync), new sync rows replicated, and second promotion to TLI3
preserving acked rows/checksum with copied sync names cleared. Live trust,
TLS/SCRAM+cert-rotation and stop-policy runs PASS (65 offline tests;
16/18/12 steps); no Rust bug found. W163 added the gated single-host
quorum+fencing coordinator characterization (`ha_quorum_drill.sh`; localhost
TCP witness simulation, not consensus/production HA). W170 added the gated
automatic failover state machine characterization
(`ha_auto_failover_drill.sh`; bounded STABLE->SUSPECT->FENCING->PROMOTING->
REJOIN with local process-stop fencing only, not production HA/STONITH).
W206 adds an operator-supplied external fencing provider hook
(`--fencing-command`/`--fencing-timeout`) plus bounded failure-detector
settings and report-only/enforce-fail RTO/RPO SLA evaluation to the
experimental multi-container drill; it remains single-Docker-host
experimental (no built-in IPMI/cloud STONITH provider, no consensus
implementation, no multi-host validation, no production SLA).
W220 brings the same optional external fencing hook
(`--fencing-command`/`--fencing-timeout`, safe `PGRUST_FENCE_*` env,
fail-closed `FENCE_UNCONFIRMED`) and failure-detector/RTO/RPO/SLA reporting
(`--sla-rto-ms`/`--sla-rpo-rows`/`--enforce-sla`) to the experimental
single-host `ha_auto_failover_drill.sh` and `ha_quorum_drill.sh` as well;
still single-host witness/process-stop simulation, not multi-host/STONITH/
consensus/production SLA evidence.
W167 added the gated
real-kernel network-partition drill (`network_partition_drill.sh
--experimental-netns-partition`; Linux network namespaces + veth + `tc netem`
delay + `iptables` DROP in a privileged disposable container; single-host
namespaces, not multi-host physical networking). These remain experimental
disposable evidence, not production HA/fencing/SLA, multi-host network
emulation, long soak, power-loss/fsync, arbitrary chain lengths, or external
PKI/HSM/mTLS credential stores.
RPO=0 is the acknowledged-commit safety property under an active synchronous
configuration; it is **not** a production HA or automatic-failover claim (see
§6.4 and W140/W142/W148/W150/W156/W159 results in
`docs/production/replication-live-results.md`). Re-run the preflight matrix and drills against the
exact pgrust binary and native PostgreSQL 18 build you deploy and archive the
JSON reports as the evidence record.

## 1. Supported topology, code support, and boundaries

### 1.1 Recommended wedge topology

| Role | Software | Mode | Notes |
|---|---|---|---|
| Source of truth / publisher / primary | native PostgreSQL 18 (official) | read/write, WAL archiving and backups per `backup-restore-pitr.md` | `wal_level=logical` only for logical mode; `replica` is enough for physical streaming |
| Analytical read replica / subscriber | pgrust `v0.4-beta` (`bin/postgres` + `bin/initdb` + `share/`) | read-only (physical hot standby or logical subscriber) | Start in foreground under systemd/supervisor; pgrust has no `pg_ctl` |
| Tooling host / operators | official PostgreSQL 18 client/server tools | `psql`, `pg_dump`, `pg_restore`, `pg_basebackup`, `pg_verifybackup` | pgrust release tarballs do not ship these tools; the repo `Dockerfile` removes stock server-side tools and keeps official client tools |

Two feed mechanisms are implemented in the tree:

1. **Physical streaming standby (recommended first target):** official PG18
   `pg_basebackup` creates a base backup from the native PG18 primary; pgrust
   starts on that data directory with `standby.signal`, `primary_conninfo`
   (and optional `primary_slot_name`), `hot_standby=on`, and streams/applies
   WAL. It stays read-only while in recovery. This matches the
   analytical-replica wedge and keeps all writes on native PostgreSQL 18.
2. **Logical replication:** native PG18 `CREATE PUBLICATION` -> pgrust
   `CREATE SUBSCRIPTION` (`pgoutput`, tablesync/apply workers). Useful for
   table-level subsets/schema separation, but has the caveats in §1.4 and
   needs explicit drill verification; a snapshot fallback is documented in §4.

### 1.2 What the code in this checkout actually contains

Inspect and cite these paths when reporting evidence (paths are relative to
the repository root):

| Capability | Code paths | Status |
|---|---|---|
| Physical walsender protocol | `crates/backend/replication/walsender/src/lib.rs` (`IDENTIFY_SYSTEM`, `START_REPLICATION`, `BASE_BACKUP`, `TIMELINE_HISTORY`, replication-slot commands; logical `START_REPLICATION`); `crates/backend/replication/repl_gram/`, `repl_scanner/`; dispatched from `crates/backend/tcop/postgres/src/main_loop.rs` (`exec_replication_command`) | Implemented in tree; live-validated on disposable Linux artifacts (W25/W125/W140) |
| Synchronous replication (commit wait/release) | `crates/backend/replication/syncrep/src/lib.rs` (`SyncRepWaitForLSN`, `SyncRepInitConfig`, `SyncRepReleaseWaiters`, `SyncRepGetCandidateStandbys`, `SyncRepUpdateSyncStandbysDefined`), `config.rs` (`synchronous_standby_names` scanner/parser); seams installed in `crates/_support/seams_init/src/lib.rs:256`; commit/prepare waits in `crates/backend/access/transam/xact/src/engine.rs` and `twophase/src/{core,finish}.rs`; walsender SIGHUP/StartReplication/reply calls in `crates/backend/replication/walsender/src/{streaming.rs,replies.rs,logical_stream.rs}`; checkpointer `UpdateSharedMemoryConfig` in `crates/backend/postmaster/checkpointer/src/lib.rs`; `pg_stat_replication` sync state in `crates/backend/utils/adt/pgstatfuncs/src/stats.rs` and `walsender/src/lib.rs` | Implemented in tree; W140 live-validated on disposable Linux aarch64 (FIRST priority takeover, ANY quorum, on/remote_write/remote_apply, replay pause, cancel, dead standby, promotion, native PG18 primary -> pgrust sync standby). Production HA/failover/fencing/quorum manager/soak/x86_64 remain NEEDS-VERIFICATION |
| Walsender connection identity | `crates/backend/tcop/backend_startup/src/lib.rs` (`replication=true` sets physical/logical walsender flags); `crates/backend/libpq/auth/src/lib.rs`, `hba/src/check.rs` (replication HBA handling) | Implemented in tree; NEEDS-VERIFICATION |
| WAL receiver / standby streaming | `crates/backend/replication/walreceiver/src/lib.rs`, `client.rs` (in-tree `libpqwalreceiver`-equivalent client); `walreceiverfuncs/src/lib.rs`; child process registration in `crates/backend/postmaster/launch_backend/src/lib.rs` (`wal_receiver`) and `postmaster/src/serverloop.rs` | Implemented in tree; NEEDS-VERIFICATION |
| Standby recovery, hot standby, promotion | `crates/backend/access/transam/xlogrecovery/src/lib.rs` (`standby.signal`/`recovery.signal`, recovery targets, hot standby, timeline source selection); `xlogrecovery/src/targets.rs` (`CheckForStandbyTrigger`, `promote` file handling); `crates/backend/utils/adt/adt_misc/src/builtins.rs` (`pg_promote` writes `promote`, signals postmaster SIGUSR1, waits for `RecoveryInProgress()` to clear); GUCs in `crates/backend/utils/misc/guc_tables/src/tables.rs` | Implemented in tree; W125 characterized disposable Linux promotion/timeline bump/post-promote write+checksum (experimental, not production evidence). Not a production failover path for pgrust |
| Server-side basebackup | `crates/backend/backup/basebackup/src/lib.rs` (basebackup sink chain, manifest, WAL inclusion, compression, incremental support); wired through `walsender_seams::base_backup` in `walsender/src/lib.rs` | Implemented in tree; pgrust clients still need official PG18 `pg_basebackup`/`pg_verifybackup`. NEEDS-VERIFICATION |
| Logical publication DDL / output plugin | `crates/backend/commands/publicationcmds/src/lib.rs`; `crates/contrib/pgoutput/src/lib.rs` (streaming, two-phase, row filters, column lists, schema publications, origin forwarding) | Implemented in tree; NEEDS-VERIFICATION |
| Logical subscription DDL / publisher handshake | `crates/backend/commands/subscriptioncmds/src/lib.rs` (`CreateSubscription`, `AlterSubscription`, `DropSubscription`); `subscriptioncmds/src/{connect.rs,conninfo.rs,origin.rs}` (slot creation, table list fetch, conninfo validation) | Implemented in tree. **Note:** the file header comment at `subscriptioncmds/src/lib.rs:1-2` still says logical-replication execution is "unported"; the body, `connect.rs`, worker and launcher wiring show that comment is stale. Do not rely on either the comment or the code alone: run the drill. NEEDS-VERIFICATION |
| Logical launcher / apply / tablesync | `crates/backend/replication/launcher/src/lib.rs` (`ApplyLauncherRegister`, `ApplyLauncherShmemInit`, worker pool); `crates/backend/replication/logical/worker/src/{lib.rs,tablesync.rs,apply.rs,parallel.rs,stream_apply.rs,conflict.rs}`; `logical/{logical,logical_decode,snapbuild,reorderbuffer,relation}/`; `origin/`; `slot/`; `slotfuncs/`; `slotsync/`; registered from `crates/backend/postmaster/postmaster/src/main_entry.rs` and `crates/_support/seams_init/src/lib.rs` | Implemented in tree; NEEDS-VERIFICATION. Tablesync scope is a subset (see §1.4) |
| Observable views | `crates/bin/initdb/share/system_views.sql`: `pg_stat_replication` (line 906), `pg_stat_wal_receiver` (945), `pg_stat_subscription` (979), `pg_replication_slots` (1019), `pg_stat_replication_slots` (1045), `pg_stat_subscription_stats` (1384) | Views exist; field behavior on pgrust is NEEDS-VERIFICATION. Use replicas' SQL plus primary-side native views in drills |
| Packaging | `Dockerfile` removes stock `postgres`, `initdb`, `pg_ctl`, `pg_rewind`, `pg_checksums`, `pg_upgrade`, `pg_waldump`, etc. (lines ~78-93); pgrust `postgres`/`initdb` and `share/` are installed; official PG18 client tools remain | Verified from Dockerfile. The prebuilt Docker Hub image's documented contents differ (`psql` only C component); verify the image you deploy before relying on `pg_dump`/`pg_basebackup` |

### 1.3 Key GUCs and defaults (from `crates/backend/utils/misc/guc_tables/src/tables.rs`)

| GUC | Context | Default in this checkout | Use |
|---|---|---|---|
| `wal_level` | postmaster | `replica` | Set `logical` on the native PG18 publisher for logical replication; `replica` or `logical` is enough for physical streaming |
| `max_wal_senders` | postmaster | `10` | Must be >0 on a primary/reachable source; fails startup with an explicit error when `wal_level` is incompatible (postmaster startup check) |
| `max_replication_slots` | postmaster | `10` | Primary slots; also subscriber capacity check |
| `max_logical_replication_workers` | postmaster | `4` | Must be >=1 on a logical subscriber (0 disables the launcher registration) |
| `max_sync_workers_per_subscription` | sighup | `2` | Initial table sync concurrency |
| `max_parallel_apply_workers_per_subscription` | sighup | `2` | Parallel apply workers |
| `max_active_replication_origins` | postmaster | `10` | Logical apply origin capacity |
| `primary_conninfo` | sighup | empty | Standby connection string to the native primary (host/port/user/dbname/passfile etc.) |
| `primary_slot_name` | sighup | empty | Optional physical or logical slot on the sender |
| `hot_standby` | postmaster | `on` | Allows reads during recovery |
| `wal_receiver_timeout` | sighup | `60000` ms | Receiver timeout |
| `archive_mode` | postmaster | `off` | Leave off for a read replica unless deliberately archiving |
| `recovery_target_action` | postmaster | `pause` | PITR only; not required for standby streaming |
| `recovery_target_inclusive` | postmaster | `on` | PITR only; see `backup-restore-pitr.md` |
| `synchronous_standby_names` | sighup | empty | Synchronous standby selection: `FIRST n (s1, s2)`, `ANY n (...)`, bare list (FIRST 1), `*`; parsed by `syncrep/src/config.rs`. Empty disables synchronous commit wait; invalid syntax or `num_sync <= 0` is rejected without changing the active value. |
| `synchronous_commit` | userset | `on` (= remote flush) | Valid values `remote_apply`, `on`, `remote_write`, `local`, `off` (PostgreSQL has no `remote_flush` spelling; `on` is remote flush). Waits on the configured sync standbys for `on`/`remote_write`/`remote_apply`; `local`/`off` do not wait for replication. |
| `wal_receiver_status_interval` | sighup | `10` s | Standby feedback cadence; a new/reloaded sync candidate becomes `sync` and releases waiters on its next reply (drills use `1` s for fast transitions; production default can add up to the interval before takeover/release). |

Synchronous replication in this checkout is real (not a no-op): `SyncRepWaitForLSN`
is called from xact commit (`engine.rs`), 2PC prepare/commit (`twophase`), and
`SyncRepReleaseWaiters` runs on each walsender standby reply. Acknowledged
commits with `synchronous_commit > local` and a matching streaming standby
have been observed to wait for standby flush/apply and survive promotion in
disposable W140 runs. That is the **RPO=0 for acknowledged commits** property
under an active synchronous configuration, not a production HA guarantee:
there is no automatic failover/fencing/quorum manager, if the required sync
standbys are lost commits can block indefinitely (PostgreSQL semantics; see
§1.4 and §6.4), and async replication remains RPO > 0.

### 1.4 Explicit limitations and non-goals

- pgrust is not recommended as a production primary (`README.md` Status;
  `docs/production/GOALS.md`); pgrust promotion/failover is **gated** in
  `physical_failover_drill.sh` and must not be used for production failover.
- Synchronous replication is implemented and live-validated on disposable
  clusters, but it does not create a production HA posture by itself: there is
  no fencing, automatic failover, leader election, or quorum manager. Commits
  with `synchronous_commit=on/remote_write/remote_apply` **can block
  indefinitely** if the configured sync standbys die/disconnect (C/PostgreSQL
  semantics; `statement_timeout` is disabled before normal commit
  (`finish_xact_command`), so cancel with
  `pg_cancel_backend`/connection termination or explicitly alter/reset
  `synchronous_standby_names` and reload to wake waiters, which commits those
  waiters locally with reduced durability; for `COMMIT PREPARED`/
  `ROLLBACK PREPARED` the portal keeps the statement timer armed, so a
  timeout emits the C WARNING and completes locally rather than raising
  ERROR — see replication-live-results W186 for the verified PG18.7 matrix). A standby cloned from a primary
  that had `synchronous_standby_names` in its config inherits that setting:
  after promotion, clear it (`ALTER SYSTEM SET synchronous_standby_names = ''`
  or edit the config + reload) before writing, or new sync commits wait for
  nonexistent standbys. Prefer multiple named standbys (`FIRST`/`ANY` with
  `num_sync < candidates`) rather than a single `*` sync standby.
- pgrust release tarballs do not ship `pg_basebackup`, `pg_verifybackup`,
  `pg_dump`, `pg_restore`, `pg_ctl`, `pg_rewind`, `pg_checksums`, or
  `pg_upgrade`. Use official PostgreSQL 18 binaries (`--pg-bin`/`PG_BIN`);
  pgrust has no `pg_rewind` so replica rebuild is a fresh basebackup (or
  logical resync).
- pgrust-specific PITR/basebackup is not production-validated; the W3
  `pitr_drill.sh` `--source-flavor pgrust` path is gated behind
  `--experimental-pgrust` and restores into native PG18, not pgrust. Use native
  PG18 for source-of-truth PITR (`backup-restore-pitr.md` §5).
- Logical replication does not replicate DDL or sequence state. Apply schema
  changes to the target manually before dependent rows replicate, and manage
  sequences independently (the drill asserts non-replication and verifies the
  manual-DDL path).
- Tablesync implementation scope (`crates/backend/replication/logical/worker/src/tablesync.rs:1-6`)
  is a subset: plain non-partitioned tables; row filters, published generated
  columns, and binary COPY are refused loudly. The drill uses a simple plain
  table with a primary key. Advanced publication features are NEEDS-VERIFICATION.
- `walsender/src/lib.rs` (~line 1141) notes snapbuild snapshot `export`/`use`
  remains a contained refusal. The wedge direction is native PG18 publisher ->
  pgrust subscriber; pgrust as a logical publisher (and snapshot export) is not
  claimed or validated here.
- Logical/columnar caveat: `pgrcolumnar` tables are not validated as logical
  replication targets; use ordinary heap tables for replicated tables unless
  you have verified columnar apply in a disposable drill. pgrust v0.3 columnar
  tables require dump/restore before v0.4 (`README.md`).
- Only `UTF8` is accepted as a server encoding in v0.4; SQL_ASCII and other
  non-UTF8 server encodings are refused at create/connect time
  (`docs/design/carve-ratifications.md` §11 Addendum, 2026-09-16).

## 2. Prerequisites

### 2.1 Binaries and versions

- **Official PostgreSQL 18** (major 18 enforced by scripts):
  - local/drills: `initdb`, `postgres`, `psql`;
  - physical drill: `pg_basebackup`, `pg_verifybackup`, `psql`;
  - logical snapshot fallback / logical backup: `pg_dump` (and `psql`);
  - verify with `--version`; the scripts refuse a pgrust binary where an
    official PG18 tool is required.
- **pgrust `v0.4-beta`**: `bin/postgres`, `bin/initdb`, and the `share/` tree
  (`postgres.bki`, timezone, timezonesets, tsearch, local setup SQL). Point
  `--pgrust-bin DIR` (or `PGRUST_BIN_DIR`) at the directory containing both
  binaries; `--pgrust-share-dir`/`PGRUST_PGSHAREDIR` overrides share
  discovery. pgrust `bin/postgres --version` prints
  `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`; `initdb --version` prints
  `initdb (pgrust) 18.6`. Stock PostgreSQL binaries are refused in pgrust
  arguments.
- Do not assume a Docker image contains tools; the prebuilt Docker Hub image
  documents only `psql` as a C component, while the repo `Dockerfile` retains
  official PG18 client tools and removes stock server binaries.

### 2.2 pgrust runtime baseline

Follow `docs/runbooks/operations.md` §1 and `deploy/systemd/pgrust.service`:
dedicated non-root account, data directory owned by it with mode `0700`,
`RUST_MIN_STACK=33554432` (32 MiB), process stack limit `ulimit -s 65520`,
`io_method=sync`, `max_stack_depth=60000`, writable Unix socket directory, and
a reachable `share/` tree. pgrust has no `pg_ctl`: start `bin/postgres`
directly (foreground, under systemd/supervisor) and stop it with `SIGINT`
(fast shutdown) or `SIGTERM` (smart); the drill scripts start and stop their
own disposable processes with `SIGINT` and remove only their own temp
directories unless `--keep`.

### 2.3 Authentication and connection security

- Use a dedicated replication role with `REPLICATION` (or superuser only for
  bootstrap/drills) on the native primary, and explicit `pg_hba.conf` rules
  for the replication host/database. Disposable drills use `trust` only on
  `127.0.0.1` with private non-default ports; never copy that configuration to
  production.
- Never put passwords in argv, shell history, logs, reports, or SQL text
  visible in `psql` history. Prefer `PGPASSFILE`/`--source-passfile`/
  `--primary-passfile` mode `0600`. When a password is needed for a
  subscription or `primary_conninfo`, the scripts embed only
  `passfile=<absolute path>` in the connection string (the pgrust/libpq
  conninfo parser recognizes `passfile`, `crates/backend/commands/subscriptioncmds/src/conninfo.rs`,
  and `walreceiver/src/client.rs` uses libpq conninfo parsing). Ensure the file
  is readable by the server account.
- Keep the replication port on a private network/allow-list; pgrust replica
  listeners in drills bind `127.0.0.1` and use private Unix socket directories
  under `/tmp` to stay below the ~104-byte socket-path limit on macOS.
- For TLS, configure it on native PostgreSQL 18 first and include libpq
  parameters (`sslmode`, `sslrootcert`, `passfile`, etc.) in
  `primary_conninfo`/subscription conninfo. The disposable
  `physical_failover_drill.sh --tls-scram` option automates a self-signed
  `verify-full` + `scram-sha-256` drill (generated cert/key/passfile removed
  with the run dir unless `--keep`; password never in argv/logs/report); W127
  validated TLSv1.3 on client, replica listener, walsender and promoted node.
  Cert rotation/expiry, CA/mTLS/CRL, hostname-mismatch negatives, and
  credential-store integration remain NEEDS-VERIFICATION. Existing-primary
  TLS still relies on caller-supplied `PGSSLMODE`/`PGSSLROOTCERT` env.

### 2.4 Run preflight first

```bash
# Install/pin official PG18 and pgrust trees first. Example:
export PG_BIN=/usr/lib/postgresql/18/bin        # or Homebrew path
export PGRUST_BIN_DIR=/opt/pgrust/bin           # contains postgres, initdb, share/
export PGRUST_PGSHAREDIR=/opt/pgrust/bin/share

# Read-only preflight; creates/removes only a probe temp dir under --work-dir
scripts/replication/preflight.sh \
  --pg-bin "$PG_BIN" \
  --pgrust-bin "$PGRUST_BIN_DIR" \
  --pgrust-share-dir "$PGRUST_PGSHAREDIR" \
  --for all

# Official-only check (useful before pgrust binaries are staged)
scripts/replication/preflight.sh --for reference --pg-bin "$PG_BIN"

# Validate the exact disposable ports you plan to use
scripts/replication/preflight.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" --for physical \
  --primary-port 55442 --replica-port 55443
```

`preflight.sh` prints `[PASS]`/`[WARN]`/`[FAIL]` rows and a support matrix
(`logical_drill_ready`, `logical_snapshot_fallback`, `physical_drill_ready`,
`pgrust_promotion` = WARN/GATED) and exits `0` only when every required check
for the selected `--for` scope passes. It checks tool versions (major 18 and
pgrust identity), share tree, work-dir writability, port validity (5432 is
refused; duplicates and busy 127.0.0.1 ports fail), and never starts a server,
creates a cluster, or modifies an existing instance. If pgrust binaries are
missing, pgrust scopes correctly FAIL rather than claiming readiness.

## 3. Physical streaming read replica (recommended wedge path)

### 3.1 Initial sync and start

On the native PostgreSQL 18 primary (adjust names/paths; run as the database
owner, not root):

```sql
-- On native primary; verify wal_level is replica or logical.
SHOW wal_level; SHOW max_wal_senders; SHOW max_replication_slots;

-- Create a physical slot (recommended for production WAL retention; monitor it).
SELECT * FROM pg_create_physical_replication_slot('pgrust_replica_slot');
```

On the pgrust host, with official PostgreSQL 18 binaries in `PG_BIN`:

```bash
export PGBASE=/srv/pgrust/replica
export PGHOST=db-primary.example.internal
export PGPORT=5432
export PGUSER=pgrust_replica            # REPLICATION or superuser
export PGPASSFILE=/etc/pgrust-replica/pgpass   # mode 0600
export PGRUST_BIN_DIR=/opt/pgrust/bin
export PGRUST_PGSHAREDIR=/opt/pgrust/bin/share

# Take a fresh base backup from the native primary into a NEW empty directory.
"$PG_BIN/pg_basebackup" -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" \
  -D "$PGBASE" -X stream -c fast -w

# Verify the backup manifest before starting pgrust.
"$PG_BIN/pg_verifybackup" "$PGBASE"

# Put the pgrust instance into standby mode. Do not copy primary_conninfo
# secrets into logs; use a passfile-readable conninfo.
touch "$PGBASE/standby.signal"
cat >>"$PGBASE/postgresql.auto.conf" <<'EOF'
primary_conninfo = 'host=db-primary.example.internal port=5432 user=pgrust_replica application_name=pgrust_replica passfile=/etc/pgrust-replica/pgpass'
primary_slot_name = 'pgrust_replica_slot'
hot_standby = on
EOF
# Ensure the data dir and passfile are owned/readable by the pgrust account
# and mode 0700/0600. Start pgrust in the foreground under systemd/supervisor:
ulimit -s 65520
RUST_MIN_STACK=33554432 "$PGRUST_BIN_DIR/postgres" -D "$PGBASE" \
  -c io_method=sync -c max_stack_depth=60000 \
  -c listen_addresses='' -k /run/pgrust
```

If you set `primary_conninfo` through a file, remember it is a `PGC_SIGHUP`
GUC (`tables.rs:2281`): reload (`SIGHUP`) or restart after changing it. A
physical replay slot is not a backup; it retains WAL only while the primary
and slot exist (`max_slot_wal_keep_size` / disk monitoring required).

### 3.2 Verify streaming and read-only behavior

```sql
-- On pgrust replica:
SELECT pg_is_in_recovery(), pg_last_wal_receive_lsn(),
       pg_last_wal_replay_lsn(), pg_last_xact_replay_timestamp();
SELECT * FROM pg_stat_wal_receiver;   -- view exists (system_views.sql:945); NEEDS-VERIFICATION

-- On native primary:
SELECT application_name, state, sent_lsn, write_lsn, flush_lsn, replay_lsn,
       pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS replay_lag_bytes
FROM pg_stat_replication;
SELECT slot_name, slot_type, active, restart_lsn, confirmed_flush_lsn
FROM pg_replication_slots WHERE slot_name = 'pgrust_replica_slot';
```

Confirm a write on the primary is replayed (compare LSN and row checksums) and
that a write attempt on the replica while in recovery fails with a read-only
error. The disposable drill does exactly this:

```bash
# After pgrust binaries are staged: streaming + read-only check only (no promotion)
scripts/replication/physical_failover_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --replica-flavor pgrust --no-promote \
  --timeout 90 --report /tmp/pgrust-physical-stream-report.json

# Default pgrust invocation runs the same streaming checks and then exits 3
# (GATED) because pgrust promotion is not production-supported.

# Disposable TLS + SCRAM variant: self-signed cert in run dir, hostssl +
# scram-sha-256 passfile (mode 0600), sslmode=verify-full, hostnossl rejected.
scripts/replication/physical_failover_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --replica-flavor pgrust --tls-scram --no-promote \
  --timeout 90 --report /tmp/pgrust-physical-tls-stream-report.json
```

The drill creates a disposable native PG18 primary and disposable replica,
runs official `pg_basebackup -X stream -c fast` + `pg_verifybackup`, starts the
replica with `standby.signal`/`primary_conninfo`, writes INSERT/UPDATE/DELETE,
verifies replay LSN and row checksum catch-up, records lag, attempts a write on
the replica and requires rejection, then cleans up (unless `--keep`). Use
`--check` for validation without creating anything. For a self-check of the
harness with official tools only, add `--replica-flavor native` (not evidence
for pgrust).

### 3.3 Optional synchronous replication (experimental operational mode)

Synchronous replication works in the directions exercised by W140/W148:
native PG18 primary -> pgrust standby, pgrust primary -> pgrust standby, and
pgrust primary -> official PG18.7 synchronous standbys (`--replica-flavor
native`). It does **not** change the production posture: native PG18 remains
the source of truth; pgrust promotion/failover remains gated/experimental and
no automatic failover/fencing/quorum manager exists.

Configure on the primary (reloadable, no restart):

```sql
-- Use explicit names to exercise priority/quorum; '*' means FIRST 1 matching
-- any application_name (a single sync standby, so commits block if it dies).
ALTER SYSTEM SET synchronous_standby_names = 'FIRST 1 (pgrust_replica)';
-- For quorum with two standbys: 'ANY 1 (pgrust_replica, pgrust_replica2)'
SELECT pg_reload_conf();
SHOW synchronous_standby_names;
-- Applies per committing transaction (default is on = remote flush):
--   SET synchronous_commit = 'remote_apply';  -- wait for standby replay
--   SET synchronous_commit = 'on';            -- wait for standby flush
--   SET synchronous_commit = 'remote_write';  -- wait for standby write
--   SET synchronous_commit = 'local';         -- local flush only, no wait
```

Verify on the primary and standby:

```sql
-- Primary: a streaming candidate becomes sync/quorum after its next feedback
-- reply; sync_priority reflects FIRST list position (0 = not in list/async).
SELECT application_name, state, write_lsn, flush_lsn, replay_lsn,
       sync_priority, sync_state
FROM pg_stat_replication;

-- While a commit is waiting, the backend reports IPC/SyncRep:
SELECT pid, state, wait_event_type, wait_event, query
FROM pg_stat_activity WHERE wait_event = 'SyncRep';

-- Standby (to isolate remote_apply from remote flush): pause replay; 'on'
-- commits should complete once WAL is flushed, while remote_apply waits until
-- pg_wal_replay_resume() and the row becomes visible on the standby.
SELECT pg_wal_replay_pause();
SELECT pg_is_wal_replay_paused();
SELECT pg_wal_replay_resume();
```

Use the disposable two-standby sync drill (it validates `FIRST` takeover,
`ANY 1` vs `ANY 2`, replay-pause `remote_apply` vs `on`, cancel warning, dead
standby blocking, promotion acked-commit preservation, timeline bump,
clearing copied sync config on the promoted node, 2PC `PREPARE TRANSACTION`/
`COMMIT PREPARED` SyncRep waits + dead-standby boundary, and a bounded
concurrent high-load commit sanity check, and bounded sustained soak with
standby pause/restart fault injection; `--tls-scram` adds disposable
self-signed TLS/SCRAM with verify-full and pg_stat_ssl checks; `--replica-flavor
native` runs the same matrix with official PG18 standby binaries):

```bash
scripts/replication/sync_replication_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --pgrust-share-dir "$PGRUST_PGSHAREDIR" \
  --primary-port 55452 --replica1-port 55453 --replica2-port 55454 \
  --timeout 30 --work-dir /tmp --report /tmp/pgrust-sync-rep-report.json

# Disposable TLS + SCRAM variant (requires openssl; secret stays in mode-0600
# passfile inside the run dir and is removed with it unless --keep):
scripts/replication/sync_replication_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --pgrust-share-dir "$PGRUST_PGSHAREDIR" --tls-scram \
  --primary-port 55472 --replica1-port 55473 --replica2-port 55474 \
  --timeout 30 --work-dir /tmp --report /tmp/pgrust-sync-rep-tls-report.json

# Cross-flavor: pgrust primary -> official PG18 synchronous standbys
# (--pg-bin must contain official postgres; the script passes native recovery
# GUCs needed for the pgrust primary's pg_control settings):
scripts/replication/sync_replication_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --pgrust-share-dir "$PGRUST_PGSHAREDIR" --replica-flavor native \
  --primary-port 55492 --replica1-port 55493 --replica2-port 55494 \
  --timeout 30 --work-dir /tmp --report /tmp/pgrust-sync-rep-native-report.json
```

Optional cascade and repeated-promotion scenarios (disposable only; opt-in,
using `--cascade-port`, default 55455):

```bash
# Cascading sync standby primary -> s1 (sync) -> s3 (cascading, async-only)
# plus repeated promotion chain (rebuild s3 from promoted s1, promote to tli 3)
scripts/replication/sync_replication_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --pgrust-share-dir "$PGRUST_PGSHAREDIR" --cascade --promotion-chain \
  --primary-port 55452 --replica1-port 55453 --replica2-port 55454 \
  --cascade-port 55455 --soak-seconds 120 --timeout 90 --work-dir /tmp \
  --report /tmp/pgrust-sync-rep-cascade-report.json
```

Optional deterministic partition/delay proxy and cert/credential rotation
(disposable, opt-in; keep default behavior unchanged):

```bash
# Route sync standby s1 through a localhost TCP proxy (Perl core modules; no
# kernel privileges, works with --network none, TLS end-to-end). SIGSTOP freeze
# and SIGUSR1 drop/reject verify a synchronous commit blocks on SyncRep with no
# silent ack, old primary local commit still works while s1 remains in recovery
# (unfenced; no auto-failover/fencing claim), SIGUSR2 resume reconnects/catches
# up, and --proxy-delay-ms N (default 20) reports bounded commit latency p99.
scripts/replication/sync_replication_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --pgrust-share-dir "$PGRUST_PGSHAREDIR" \
  --partition-proxy --proxy-port 55456 --proxy-delay-ms 50 --proxy-commits 20 \
  --primary-port 55452 --replica1-port 55453 --replica2-port 55454 \
  --timeout 90 --work-dir /tmp --report /tmp/pgrust-sync-rep-proxy-report.json

# Requires --tls-scram: rotate disposable CA/server cert+key/client trust
# bundle on disk, reload via pg_reload_conf/SIGHUP, verify new serial/fingerprint/
# not_after via openssl s_client, established session survival, walsender
# reconnect, and SCRAM password/passfile rotation (old rejected, new accepted,
# no secret in logs). Self-signed disposable only, not external PKI/HSM/mTLS.
scripts/replication/sync_replication_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --pgrust-share-dir "$PGRUST_PGSHAREDIR" --tls-scram --cert-rotation \
  --primary-port 55472 --replica1-port 55473 --replica2-port 55474 \
  --timeout 90 --work-dir /tmp --report /tmp/pgrust-sync-rep-rotation-report.json
```

`--partition-proxy` is a single-host deterministic TCP fault injector for
synchronous-commit semantics, not a multi-host network/netem or production
network-partition test; it does not add fencing, quorum management, or
automatic failover. `--cert-rotation` uses disposable self-signed CA/leaf and
SCRAM passfile files under the run dir (removed with the run dir unless
`--keep`); it verifies reload semantics, not an external PKI/HSM or production
credential store. Credential DDL in the drill suppresses statement logging so
disposable secrets do not leak into kept debug logs. `--partition-failover`
(requires `--partition-proxy`) adds a fresh partition-triggered failover,
unfenced split-brain, rebuild/rejoin and second-promotion timeline 1->2->3
chain; `--failover-fence-policy stop` manually SIGSTOPs the old primary before
promotion (still a manual drill policy, not automatic fencing). It is
characterization only: no automatic failover/fencing/quorum manager, and
canceling a `SyncRep` wait completes the already-flushed commit locally without
sync ack (those local-only rows are verified absent after rebuild).

Experimental quorum+fencing coordinator characterization (disposable, opt-in,
separate gated script; NOT production HA/fencing/consensus evidence):

```bash
# Live requires --experimental-ha-quorum (without it exit 3 GATED, no temp dirs)
scripts/replication/ha_quorum_drill.sh --experimental-ha-quorum \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --pgrust-share-dir "$PGRUST_PGSHAREDIR" \
  --primary-port 55452 --standby-port 55453 --proxy-port 55456 \
  --witness1-port 55461 --witness2-port 55462 --witness3-port 55463 \
  --timeout 90 --work-dir /tmp --report /tmp/pgrust-ha-quorum-report.json

# Validate tools/ports/plan only, or test the default gate:
scripts/replication/ha_quorum_drill.sh --check ...
scripts/replication/ha_quorum_drill.sh ...   # exits 3 GATED
```

`ha_quorum_drill.sh` + `quorum_witness.pl` model three independent localhost
TCP witnesses with file-backed state (single-host shared-localhost simulation,
not Byzantine/network-partition consensus or a production lease service). It
demonstrates lease epoch 1 majority, proxy-dropped sync commit blocking on
`SyncRep` (cancel -> local-only commit, no sync ack), witness minority 1/3
refusing lease renewal and epoch 2 promotion (`NO_MAJORITY`), stale epoch 1
refused by all witnesses (`STALE_EPOCH`, no new timeline), epoch 2 2/3 majority
grant, manual SIGSTOP fence of the old primary **before** `pg_promote` (manual
policy, not automatic fencing), timeline 1 -> 2 preserving acked rows and
excluding the local-only row, fenced old-primary write probes rejected, and
rebuild/rejoin via official `pg_basebackup` + `pg_verifybackup` as a sync
standby with new sync rows. Report validation fails closed via
`scripts/ci/experimental_report.py ha-quorum`. There is **no** real multi-host
network/quorum/consensus, STONITH/hardware fencing, automatic failover/fencing,
multi-host latency, power-loss test, or production SLA/RTO claim; keep
promotion gated and native PostgreSQL 18 as the source of truth.

Experimental automatic failover state machine characterization (disposable,
opt-in, separate gated script; NOT production HA/failure-detector/consensus/
STONITH/fencing evidence):

```bash
# Live requires --experimental-ha-auto-failover (without it exit 3 GATED, no
# temp dirs). Reuses a pgrust artifact + official PG18 tools; bounded options
# default lease-ms=3000 renew-ms=300 failure-timeout-ms=1000 timeout=60.
scripts/replication/ha_auto_failover_drill.sh --experimental-ha-auto-failover \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --pgrust-share-dir "$PGRUST_PGSHAREDIR" \
  --primary-port 55502 --standby-port 55503 --proxy-port 55506 \
  --witness1-port 55511 --witness2-port 55512 --witness3-port 55513 \
  --work-dir /tmp --report /tmp/pgrust-ha-auto-failover-report.json

# Validate tools/ports/bounds/plan only, or test the default gate:
scripts/replication/ha_auto_failover_drill.sh --check ...
scripts/replication/ha_auto_failover_drill.sh ...   # exits 3 GATED
```

`ha_auto_failover_drill.sh` + `quorum_witness.pl` exercise a **bounded
single-host state machine** `STABLE -> SUSPECT -> FENCING -> PROMOTING ->
REJOIN` (terminal refusal `REFUSED`) around a disposable pgrust sync pair:
majority lease epoch 1 + renewal loop; negative B witness minority + proxy
partition -> renewal loses majority, bounded SyncRep row canceled locally
(no sync ack), coordinator refuses promotion at quorum check with
`NO_MAJORITY` (no fence/promote, standby in recovery, timeline unchanged) and
stale epoch 1 refused `STALE_EPOCH`; negative C with majority reachable but
injected fence-command confirmation failure -> `FENCE_UNCONFIRMED` refusal
(no promote, no dual-write); positive A with SIGSTOP old primary + expired
lease + partitioned replication -> bounded probe failure, failure window,
epoch 2 majority 3/3, **automatic local process-stop fence only**
(`fencing_kind=local_process_stop`: SIGCONT+SIGKILL old-primary tree,
confirmation via empty process table + rejected write probe) **before**
`pg_promote`, timeline 1 -> 2, acked rows preserved, local-only row 902
absent, copied sync names cleared, post-promotion row, no dual-writable
rows; then rebuild/rejoin via official `pg_basebackup` + `pg_verifybackup`
async -> sync with new sync rows/checksums. Report validation is fail-closed
via `scripts/ci/experimental_report.py ha-auto-failover`. There is **no**
multi-host quorum/network model, consensus, STONITH/hardware/remote fencing,
storage-level lease fencing, production failure detector, autonomous
reconciliation, SLA/RTO/RPO guarantee, or auto-failover production support;
lab RTO/RPO numbers are single-host disposable observations only. Keep
promotion gated and native PostgreSQL 18 as the source of truth.

Experimental multi-container Docker HA/quorum/container-stop fencing drill
(disposable single Docker host, opt-in, separate gated script; NOT
multi-host/STONITH/production consensus/HA evidence):

```bash
# Live requires --experimental-ha-multicontainer (without it exit 3 GATED, no
# temp dirs/containers/networks/volumes). Does not publish host ports.
scripts/replication/ha_multicontainer_drill.sh --experimental-ha-multicontainer \
  --pgrust-artifact-tar /path/to/pgrust-linux-aarch64.tar.gz \
  --pgrust-sha256 <sha256> --pg-image postgres:18 \
  --lease-ms 2000 --renew-ms 200 --failure-timeout-ms 500 --timeout 30 \
  --work-dir /tmp --report /tmp/pgrust-ha-multicontainer-report.json

# Validate artifact/options plan without contacting Docker, or test the gate:
scripts/replication/ha_multicontainer_drill.sh --check ...
scripts/replication/ha_multicontainer_drill.sh ...   # exits 3 GATED
```

`ha_multicontainer_drill.sh` (+ `ha_multicontainer_node.sh`) creates an
isolated user-defined Docker bridge network with separate containers/PID/
network namespaces for a pgrust primary, pgrust sync standby, three independent
Perl TCP witness containers (`quorum_witness.pl` with persistent state volumes),
and a coordinator/tooling container on official `postgres:18` (servers drop to
`postgres`, pgrust binaries mounted read-only, data in container-local named
volumes, no published host ports). It exercises lease epoch 1 + healthy
renewals; real container `docker network disconnect` failure injection;
local-only row + bounded SyncRep client timeout with no silent ack; witness
majority epoch 2; automatic external **container_stop** fencing
(`docker stop`, container not running + write-probe rejected) **before**
`pg_promote`; timeline 1->2; acked checksum preserved/local-only excluded;
bounded client retry to standby container IP; rebuild/rejoin via official
`pg_basebackup` + `pg_verifybackup` async->sync; negative witness-minority
`NO_MAJORITY` + stale epoch `STALE_EPOCH`; negative injected container-stop
failure `FENCE_UNCONFIRMED` refusal with no promotion/dual-write. After
network restore it also runs the `syncrep_timeout_semantics` stage (W193):
disconnect the standby container, verify normal sync commit
`statement_timeout=500ms` is ignored/blocked per C then cancel locally;
`COMMIT PREPARED` with `statement_timeout=500ms` and `5x` 8000-savepoint
prepared transactions with `statement_timeout=1ms` emit C WARNING + local
`COMMIT PREPARED` promptly (bounded timeout guards; fail on hang/leftover
waiter/prepared state); `pg_cancel_backend`/`pg_terminate_backend`/client
disconnect warnings and local commit/backend behavior; then reconnect, verify
rows/checksums replicate, post-resume healthy sync, no silent ack. Report
adds fail-closed-required `syncrep_timeout` block/step (old reports without it
are rejected by the validator). Default cleanup removes
containers/network/volumes/temp dirs unless `--keep`. Report validation is
fail-closed via `scripts/ci/experimental_report.py ha-multicontainer`. This is
**single Docker host/local Docker daemon only**:
separate containers are not multi-host/physical failure domains, witnesses are
a simplified consensus simulation, fencing is not STONITH/out-of-band/storage
lease fencing (`multi_host=false`, `stonith_proof=false`,
`production_fencing=false`, `consensus_simulation=true`), and lab RTO/RPO are
not production SLA. Keep promotion gated and native PostgreSQL 18 as source of
truth.

**W206 — external fencing provider hook and lab RTO/RPO SLA checks (still
experimental single-host).** `ha_multicontainer_drill.sh` accepts an optional
operator-supplied fencing command used **instead of** built-in `docker stop`
in both the positive fence and negative-C injected-fence-failure phases:

```bash
scripts/replication/ha_multicontainer_drill.sh --experimental-ha-multicontainer \
  --pgrust-artifact-tar /path/to/pgrust-linux-aarch64.tar.gz --pgrust-sha256 <sha256> \
  --pg-image postgres:18 --lease-ms 2000 --renew-ms 200 --failure-timeout-ms 500 \
  --probe-interval-ms 100 --failure-threshold 2 --promote-timeout-ms 15000 \
  --fencing-command '/path/to/operator-fence-wrapper.sh' --fencing-timeout 5 \
  --sla-rto-ms 30000 --sla-rpo-rows 0 [--enforce-sla] \
  --work-dir /tmp --report /tmp/pgrust-ha-fencing-sla-report.json
```

External fencing contract (`--fencing-command CMD`, executed via `bash -c CMD`
in the host shell): the command receives only validated safe identifiers in
environment variables — `PGRUST_FENCE_NODE` (logical node, e.g. `primary`),
`PGRUST_FENCE_EPOCH` (lease epoch), `PGRUST_FENCE_TARGET` (container/host
target), `PGRUST_FENCE_TARGET_IP`, `PGRUST_FENCE_ROLE=old_primary`, and
`PGRUST_FENCE_REASON`. Identifier values must match `[A-Za-z0-9._:-]+`.
Exit `0` within `--fencing-timeout S` (default 10, bounds 1..120) means a
confirmed fence (the drill still checks the bounded post-fence write probe);
nonzero exit, timeout (`124`), missing/unexecutable command, or spawn failure
=> `FENCE_UNCONFIRMED` fail-closed with **no promotion**. The drill runs the
command in its own process group and captures stdout/stderr into a bounded
(<=1024 bytes + truncation marker) redacted excerpt (`password`/`passwd`/
`secret`/`token`/`api_key`/`credential`/`authorization` labels and URL
credentials redacted); the raw command string is never written to logs or the
report, only `fencing_command_configured=true`. Do not embed secrets in
`--fencing-command` (host argv); use a wrapper script with protected
permissions and environment/file-based credentials. When `--fencing-command`
is omitted, built-in `container_stop` behavior is unchanged
(`fencing_kind=container_stop`, `fencing_provider=container_stop`,
`fencing_command_configured=false`). The hook is an integration seam for real
operators/providers; the repository still ships **no** built-in IPMI/cloud/
power STONITH provider, no consensus implementation, and no multi-host
validation (`stonith_proof=false`, `production_fencing=false`,
`multi_host=false`).

Failure-detector and SLA measurement options: `--probe-interval-ms`
(50..10000, default 200) and `--failure-threshold` (1..10 consecutive failed
SQL probes, default 1, bounded by `--timeout`) control the bounded detection
loop; `--promote-timeout-ms` (100..600000, default derived from `--timeout`)
bounds `pg_promote`. The report records detection -> fence start/confirm ->
promote -> first successful client write/read timings and computes
`rto_rpo.rto_ms` = failure detected (`failure_detected_at_ms`) to first
successful client write/read on the promoted primary (`client_success_at_ms`,
row 904), alongside legacy `failover_rto_ms` (injection -> promotion).
`rpo` records acked committed rows (`900,901`) vs acked lost `0`, excluded
local-only row `902`, unacked row `903` not committed, and `rpo_rows_lost=0`
under the injected gap. Optional `--sla-rto-ms N` and `--sla-rpo-rows N`
produce a `sla` block (`PASS`/`FAIL`/`NOT_CONFIGURED`) that is **report-only**
by default (observed lab numbers, not production SLA); `--enforce-sla` requires
at least one threshold and aborts fail-closed (exit 1, status FAIL, no PASS
report) when a threshold is missed. Reports keep `fencing_provider`/
`fencing_command_configured` and fence timeout/result/evidence fields; the
`ha-multicontainer` validator accepts legacy W193/W181 reports without W206
fields and fails closed on malformed/missing external-provider or SLA fields
(including enforced-FAIL PASS reports).

**W220 — external fencing hook and lab RTO/RPO SLA parity for the other two
experimental HA drills (still single-host, not STONITH/production HA/SLA).**
`ha_auto_failover_drill.sh` and `ha_quorum_drill.sh` accept the same optional
`--fencing-command CMD` and `--fencing-timeout S` (default 10, bounds 1..120)
plus `--sla-rto-ms N`, `--sla-rpo-rows N`, `--enforce-sla` semantics as W206:

```bash
scripts/replication/ha_auto_failover_drill.sh --experimental-ha-auto-failover \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" --pgrust-share-dir "$PGRUST_PGSHAREDIR" \
  --fencing-command '/path/to/operator-fence-wrapper.sh' --fencing-timeout 5 \
  --sla-rto-ms 60000 --sla-rpo-rows 0 [--enforce-sla] \
  --work-dir /tmp --report /tmp/pgrust-ha-auto-failover-report.json

scripts/replication/ha_quorum_drill.sh --experimental-ha-quorum \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" --pgrust-share-dir "$PGRUST_PGSHAREDIR" \
  --fencing-command '/path/to/operator-fence-wrapper.sh' --fencing-timeout 5 \
  --sla-rto-ms 120000 --sla-rpo-rows 0 [--enforce-sla] \
  --work-dir /tmp --report /tmp/pgrust-ha-quorum-report.json
```

The command runs via `bash -c` with validated safe env
`PGRUST_FENCE_NODE`, `PGRUST_FENCE_EPOCH`, `PGRUST_FENCE_TARGET`,
`PGRUST_FENCE_TARGET_IP`, `PGRUST_FENCE_ROLE=old_primary`, and
`PGRUST_FENCE_REASON` (identifiers `[A-Za-z0-9._:-]+`; for these host-process
drills the target is `old_primary:<port>`). Exit `0` within timeout means a
confirmed fence and is still followed by the bounded post-fence write-probe
rejection; nonzero exit, timeout (`124`), missing/unexecutable command, or
spawn failure => fail-closed `FENCE_UNCONFIRMED` with no promotion (the
quorum drill also runs an explicit negative fence-unconfirmed refusal step
before its positive fence). Raw commands are never logged/in the report;
stdout/stderr is captured in its own process group, redacted and bounded
(<=1024 B + truncation marker). Without `--fencing-command`, behavior is
unchanged: auto-failover keeps local SIGCONT+SIGKILL process-stop
(`fencing_provider=local_process_stop`) and quorum keeps manual SIGSTOP
(`fencing_provider=manual_sigstop`, `automatic_failover=false`,
`automatic_fencing=false`).

Reports add `fencing_provider`/`fencing_command_configured`/`fencing_scope`,
fence `timeout_seconds/result/timed_out/evidence_captured/durations_ms/
output_excerpt/exit_code` (plus negative-fence equivalents),
`failure_detection` timing, `rto_rpo.rto_ms` = failure detected
(`failure_detected_at_ms`) -> first successful client write/read on promoted
primary (`client_success_at_ms`, row 904) alongside legacy `failover_rto_ms`,
and `rpo` (acked committed 2 / acked lost 0 / local-only row 902 excluded /
unacked 0 / `rpo_rows_lost=0`). `--sla-rto-ms N` (1..600000) and
`--sla-rpo-rows N` (0..1000000) produce PASS/FAIL/NOT_CONFIGURED checks that
are **report-only** by default; `--enforce-sla` requires at least one
threshold and aborts fail-closed (exit 1, status FAIL, no PASS report) when
missed. The `ha-auto-failover` / `ha-quorum` validators accept legacy reports
without W220 fields and fail closed on malformed/tampered external-hook,
negative-fence, RTO/RPO and SLA fields. These remain experimental single-host
disposable lab observations: not multi-host, not STONITH/out-of-band/storage
fencing proof, not production consensus/HA/failure-detector, and not
production RTO/RPO/SLA guarantees (`production_supported=false`,
`stonith_proof=false`, `production_fencing=false`). Live validation on
W186-fixed arm64 artifact: 8/8 drill runs (external exit-1 + timeout negative
+ default local regression + enforce-SLA fail-closed for both drills) plus
validator PASS/tamper checks; evidence outside repo in
`w220-ha-fencing-parity/`.

Experimental real kernel network-namespace/netem/iptables partition drill
(disposable privileged container, opt-in, separate gated script; NOT
multi-host/production HA/fencing evidence):

```bash
# Build the disposable image from the digest-pinned PG18.7 base + iproute2/
# iptables/nftables/procps (root inside container creates netns/veth/qdisc/
# iptables then drops to postgres for DB processes).
docker build -t pgrust-netns-partition:local \
  -f scripts/replication/network_partition_image.Dockerfile scripts/replication

# Live requires --experimental-netns-partition (without it exit 3 GATED, no
# temp dirs/namespaces); run --privileged --network none inside disposable env.
scripts/replication/network_partition_drill.sh --experimental-netns-partition \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --pgrust-share-dir "$PGRUST_PGSHAREDIR" \
  --primary-port 55482 --standby-port 55483 \
  --commits 20 --delay-ms 25 --block-hold-ms 1000 --timeout 60 \
  --work-dir /tmp --report /tmp/pgrust-netns-partition-report.json

# Validate tools/options/ports/plan without root or side effects, or test gate:
scripts/replication/network_partition_drill.sh --check ...
scripts/replication/network_partition_drill.sh ...   # exits 3 GATED
```

`network_partition_drill.sh` creates two isolated network namespaces
(`10.200.1.1/24` primary, `10.200.1.2/24` standby) linked by a real veth pair,
verifies feasibility (netns/veth/loopback/`tc netem`/`iptables` probes),
streams a pgrust synchronous standby `s1` over the veth, then runs bounded
synchronous commits at baseline and under `tc netem delay` on both veth
directions (latency min/avg/p50/p95/p99/max and qdisc packet counters),
applies real `iptables` INPUT/OUTPUT DROP between the standby/primary IPs,
confirms a synchronous commit blocks on `SyncRep` until `pg_cancel_backend`
with the C SyncRep cancel warning (local commit characterized as
unacknowledged/local-only; no silent sync ack), commits a local-only row while
the standby stays in recovery and the walsender times out/disconnects, then
removes the DROP rules and verifies new-walsender reconnect, catch-up
(includes the local-only rows), preserved acked-row checksum, acked resumed
`on`/`remote_apply` commits, final checksum match and complete cleanup
(processes/netns/veth/qdisc/iptables). The JSON report is validated
fail-closed by `scripts/ci/experimental_report.py netns-partition`; offline
tests live in `test_replication_drills.sh` and
`test_netns_partition_report.py`. This is **single-host Linux network
namespaces inside a disposable privileged container/VM**, not multi-host
physical networking, production latency/SLA benchmark, automatic
failover/fencing, quorum/consensus, or production HA evidence
(`production_supported=false`, `automatic_failover=false`,
`automatic_fencing=false`); keep promotion gated and native PostgreSQL 18 as
the source of truth.

The high-load step is bounded (`--load-workers` default 4, max 8;
`--load-commits` default 25, max 200, total <=1000; timeout `2*--timeout`;
average-latency sanity bound 2000 ms). The soak step is also bounded
(`--soak-seconds` default 30, 0 disables or 5..120; `--soak-workers` default
4, max 8; average-latency sanity bound 5000 ms, max includes the injected
pause/restart window; fails on any worker error or missing acked row). It
pauses the sync standby and kills/restarts it mid-soak, requires queued
`SyncRep` waiters to release, and asserts a `statement_timeout` commit probe
still waits per C semantics. Treat all latency/throughput numbers as
disposable localhost sanity checks, not production SLAs or benchmarks.
`--check` validates the TLS/load/soak/flavor plan without creating temp dirs.

Operational rules:

- Do not set `synchronous_commit=on` with a single sync standby unless you
  accept that commits block when it is unavailable; use `ANY`/`FIRST` with
  multiple candidates or be ready to alter `synchronous_standby_names` and
  reload (which wakes queued waiters and lets them commit locally).
- `pg_cancel_backend`/client cancel of a waiting commit returns the C warning
  `canceling wait for synchronous replication due to user request`, commits
  locally, and may or may not reach the standby; check the warning rather than
  assuming synchronous durability.
- **SyncRep wait timeout/interrupt semantics (W186):** `statement_timeout` is
  disabled before a normal commit (`finish_xact_command`, C behavior), so it
  cannot bound a normal synchronous commit wait — use
  `pg_cancel_backend`/`pg_terminate_backend`/client timeout or clear
  `synchronous_standby_names` and reload. For `COMMIT PREPARED`/
  `ROLLBACK PREPARED` the statement timer remains armed through portal
  execution, so it can fire during the SyncRep wait: PostgreSQL/pgrust emit
  WARNING `canceling wait for synchronous replication due to user request`
  and complete the prepared transaction locally (already-flushed local
  commit; not an ERROR abort). W186 fixed a pgrust lost timeout wakeup where
  a timeout posted before `ResetLatch` could hang the wait (repro:
  `COMMIT PREPARED` on a large prepared txn with `statement_timeout=1ms`);
  keep watch-queue cleanup (`SyncRepCancelWait`) and compare against native
  PG18.7 with the matrix in `docs/production/replication-live-results.md`
  (W186). W193 wires this matrix into the repeatable multi-container HA drill
  (`ha_multicontainer_drill.sh` `syncrep_timeout_semantics` stage:
  standby-container partition, `5x` 8000-savepoint 1ms `COMMIT PREPARED`
  iterations, cancel/terminate/disconnect, row/checksum/no-silent-ack checks)
  and requires the verified `syncrep_timeout` report block in the fail-closed
  validator; run it alongside the HA drill whenever SyncRep/latch code
  changes.
- After promoting a pgrust/native standby that inherited
  `synchronous_standby_names`, clear it and reload before new writes;
  `pg_stat_replication` should be empty (except any intentionally connected
  cascading standby) and `sync_state` no longer applies. Repeat the same clear
  on every subsequent promoted node in a multi-failover timeline chain.
- A cascading standby is **not** a synchronous candidate in PostgreSQL/pgrust
  (`am_cascading_walsender` forces `sync_priority=0`); listing it in
  `synchronous_standby_names` does not make commits wait for it. Only name
  direct standbys; a dead cascaded standby is async and must not gate primary
  commits, and cascaded WAL can lag or receive received-not-replayed WAL
  independently of the direct sync standby's replay.
- Monitor `pg_stat_replication.sync_state`/`sync_priority`, lag, and
  `pg_stat_activity` `SyncRep` waiters; alert on lost sync standbys.

## 4. Logical replication (native PG18 publisher -> pgrust subscriber)

### 4.1 When and caveats

Use logical replication when table-level selection or a separate target schema
is required and you have verified the pgrust subscriber path with a drill.
Requirements on the native publisher: `wal_level=logical` (postmaster change
requires restart), `max_wal_senders` and `max_replication_slots` sufficient,
and a replication-capable role. Requirements on pgrust subscriber: a
logical-capable pgrust binary with `max_logical_replication_workers >= 1`,
`max_sync_workers_per_subscription >= 1`, `max_active_replication_origins >= 1`
(postmaster GUCs in `tables.rs`; set before startup), and a superuser (or an
equivalently privileged role) to create subscriptions. Target tables must
already exist with matching column definitions; target DDL and sequence state
are not replicated. The drill verifies this explicitly.

### 4.2 Procedure outline

1. On native publisher, create the table/schema and publication:

   ```sql
   CREATE PUBLICATION app_pub FOR TABLE public.items;
   SELECT pubname, puballtables FROM pg_publication;
   ```

2. On pgrust subscriber, create the same schema/table (and any sequence, set
   independently), then create the subscription. Prefer a `passfile` path in
   the connection string; do not paste passwords into shell history:

   ```sql
   CREATE SUBSCRIPTION app_sub
     CONNECTION 'host=db-primary.example.internal port=5432 user=pgrust_sub dbname=appdb passfile=/etc/pgrust-sub/pgpass application_name=pgrust_sub'
     PUBLICATION app_pub
     WITH (slot_name = 'app_sub_slot', create_slot = true, copy_data = true,
           enabled = true, connect = true);
   ```

   `CREATE SUBSCRIPTION ... WITH (create_slot = true)` cannot run inside an
   explicit transaction block; `password_required = false` is superuser-only
   in `subscriptioncmds`. The subscription creates a logical slot on the
   native publisher (`pg_replication_slots`, slot_type `logical`). pgrust as
   a publisher is not the wedge and has snapshot-export refusals; keep the
   publisher native PG18.

3. Wait and verify:

   ```sql
   -- Subscriber:
   SELECT subname, subenabled FROM pg_subscription;
   SELECT srsubid, srrelid, srsubstate FROM pg_subscription_rel; -- 'r' = READY
   SELECT * FROM pg_stat_subscription;  -- view exists (system_views.sql:979); NEEDS-VERIFICATION
   -- Compare row counts/checksums against the native publisher.

   -- Native publisher:
   SELECT slot_name, active, confirmed_flush_lsn,
          pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn) AS lag_bytes
   FROM pg_replication_slots WHERE slot_name = 'app_sub_slot';
   ```

4. Apply source DML and wait for `pg_subscription_rel.srsubstate = 'r'` and
   matching row-level checksums. Run the disposable/guarded drill:

   ```bash
   scripts/replication/logical_drill.sh \
     --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
     --mode logical --target-flavor pgrust \
     --timeout 90 --report /tmp/pgrust-logical-report.json
   ```

   The drill creates a test schema `pgrust_drill_<UTCstamp>_<pid>` and table
   `items(id, note, val)` plus sequence `item_seq` on both sides, publishes
   the table, subscribes with `copy_data=true`, verifies initial copy
   checksums, applies INSERT/UPDATE/DELETE, verifies checksum catch-up,
   inserts a `nextval()`-generated row and records sequence-state divergence,
   then alters the source table to add `tag text`, confirms the target did not
   receive the DDL, manually applies the same DDL to the target, inserts a
   tagged row, and verifies it replicates. All progress goes to stderr; one
   JSON report is printed to stdout and written to `--report` (exit `0` PASS,
   `1` failure/validation, `2` usage).

### 4.3 Existing instances and destructive-action guards

The drill supports existing source/target instances via flags or environment
(`--existing-source`, `--source-host`, `--source-port`, `--source-user`,
`--source-db`, `--source-passfile`; `--existing-target`, `--target-host`,
`--target-port`, `--target-user`, `--target-db`, `--target-passfile`; env
`REPL_SOURCE_*`, `REPL_TARGET_*`). Guards enforced before any change:

- existing database names and the schema must start with `pgrust_drill_`
  (lower-case schema `[a-z0-9_]`; derived slot name must be lower-case);
- the script refuses if the schema, publication, or subscription already
  exists (fresh names only; never reuses or touches pre-existing objects);
- cleanup drops only the objects this run created (subscription/publication
  and its slot, then its schema; never drops a database), and cleanup failure
  is reported as a failure. `--keep` preserves only the local disposable run
  directory/logs; owned objects on existing instances are still cleaned up to
  avoid orphan slots retaining WAL. Always get change approval and run against
  a disposable cluster first; `--check` validates connectivity, versions,
  privileges and name guards without writing.

### 4.4 Documented snapshot fallback

If subscription execution is unavailable or fails validation on the pgrust
build in use, use the explicit non-replicating fallback documented and
exercised by `logical_drill.sh --mode snapshot-fallback`: create identical
schema/table/sequence DDL on both sides; take an official PG18
`pg_dump --data-only --no-owner --no-privileges --schema=<test schema>` from
the native source and restore it into pgrust via `psql`; verify checksums;
apply source INSERT/UPDATE/DELETE and verify the target stays at the old
snapshot (stale). Refresh by truncating the test table and restoring a new
dump, then verify checksums again; repeat the DDL caveat (manual target DDL,
then refresh) and record sequence behavior. This proves only a manual refresh
workflow: RPO is the refresh interval (not continuous replication), and
sequence state is carried only if `pg_dump` emits `setval` (when called).
Keep using native PG18 backups/PITR (`backup-restore-pitr.md`) for the source
of truth.

## 5. Monitoring replication lag and health

Use native primary views as the primary observability source, and pgrust
replica queries as a secondary check. All pgrust view fields are
NEEDS-VERIFICATION until the drill/staging run confirms them; if a view query
fails on pgrust, alert on the failure and fall back to application freshness
checks (e.g., `max(updated_at)` or periodic row checksums).

| Where | Query / signal | What to alert on |
|---|---|---|
| Native primary (physical) | `pg_stat_replication` (`state`, `sent_lsn`, `write_lsn`, `flush_lsn`, `replay_lsn`, `pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)`) | no walsender row; `state <> 'streaming'`; replay lag above agreed byte/time threshold |
| Native primary (physical slot) | `pg_replication_slots` (`active`, `restart_lsn`, `wal_status`, `safe_wal_size`, `confirmed_flush_lsn`) | slot inactive; `wal_status` not `reserved`; `safe_wal_size` low; disk/WAL growth; never leave orphan slots after decommission |
| Native primary (logical) | `pg_replication_slots WHERE slot_type='logical'` (`active`, `confirmed_flush_lsn`, `wal_status`), `pg_stat_replication` | slot inactive; `confirmed_flush_lsn` not advancing while writes occur; WAL retention growth |
| Native primary (base) | `pg_current_wal_lsn()`, archive/backup failure alerts (W3), disk usage, `archive_mode` if used | WAL/disk pressure; archive failure; backup age |
| pgrust replica (physical) | `pg_is_in_recovery()`, `pg_last_wal_receive_lsn()`, `pg_last_wal_replay_lsn()`, `pg_last_xact_replay_timestamp()`, `pg_stat_wal_receiver` (view `system_views.sql:945`) | not in recovery after restart/rebuild; receive/replay LSN stalled; receiver not streaming; replay delay/RPO breach |
| pgrust replica (logical) | `pg_subscription_rel` (`srsubstate`), `pg_stat_subscription` (`system_views.sql:979`), `pg_subscription.subenabled`, `pg_stat_subscription_stats` (`system_views.sql:1384`) | `srsubstate` not `r` after initial sync; `subenabled=false`; apply worker missing; conflict/error counters increasing; lag breach |
| Host/process | pgrust process alive, restart/OOM logs, crash artifacts, memory/disk, `RUST_MIN_STACK`/stack limit unchanged | process crash/restart loop; disk full; memory pressure; logs not advancing |

Measured lag in the physical drill is recorded in the JSON report
(`promotion.primary_lsn`, `promotion.replica_replay_lsn`,
`promotion.lag_bytes`, step `lag_observation`). Record actual RPO/RTO
measurements in the change/incident log rather than claiming targets from
defaults. Alert rules in `deploy/monitoring/` (W5) are owned separately; this
runbook defines the signals.

## 6. Failover, switchover, and data-loss boundary

### 6.1 Production rule

For the wedge, **native PostgreSQL 18 remains the source of truth**. A pgrust
analytical replica failure must never be "failed over to" as a primary, and a
pgrust data directory must not become the authoritative copy of production
data. Source-of-truth failover is native PG18 -> native PG18 (or restore from
verified backup/PITR per `docs/runbooks/backup-restore-pitr.md`). pgrust is
rebuilt/repointed as a read replica after the new native primary is verified.

### 6.2 Planned switchover / repoint

1. Announce maintenance; stop writes to the old native primary (or switch the
   application to read-only) and wait for the final WAL to reach the native
   standby/new primary using native PG18 procedures. For the pgrust read
   replica, wait until `pg_last_wal_replay_lsn()` (or logical apply/checksum)
   reaches the recorded final LSN and record any residual lag/RPO.
2. Promote the **native PG18** standby (or perform the planned native primary
   switch using native PG18 tooling) and verify application checks on it.
3. Preserve the old primary and pgrust replica data/logs. Repoint pgrust to
   the new native primary by performing a fresh rebuild (§7) — physical
   basebackup or logical resync. Do not promote pgrust.
4. Verify the rebuilt pgrust replica is in recovery / subscription READY,
   read-only, caught up, and returns matching row checksums; re-enable
   analytical queries; record timings and last applied LSN.

### 6.3 Unplanned failure

- **pgrust replica fails (process crash, host loss, lag/error):** native PG18
  source of truth is unaffected. Keep serving writes/authoritative reads from
  native PG18; preserve pgrust data dir, logs and crash artifacts; alert on the
  stalled receiver/subscription; rebuild pgrust (§7) after root cause is known
  or after a clean basebackup. Do not attempt to promote pgrust to recover
  availability.
- **native primary fails:** fence/preserve the failed primary; recover the
  source of truth using native PG18 standby promotion or the PITR/restore
  procedures in `backup-restore-pitr.md` (§5–§8). pgrust's replica is stale
  relative to whatever was lost and is not authoritative; do not point writes
  at pgrust. Once the new native primary is verified, preserve old pgrust data
  and rebuild/repoint the analytical replica (§7). Record measured RPO (gap
  between last verified recoverable point and failure) and RTO.
- **uncertain/unknown pgrust-specific corruption:** do not guess or repair in
  place; keep native PG18 serving, preserve artifacts, rebuild the pgrust
  replica from a verified basebackup/snapshot, and escalate.

### 6.4 Data-loss boundary (RPO)

Asynchronous physical streaming and logical replication are the default and
can lose committed transactions on an unplanned failure that were not yet
received/replayed (physical) or decoded/applied/confirmed (logical); a slot
protects WAL only while the primary's storage and slot survive. W140
live-validated synchronous mode (`synchronous_standby_names` set plus
`synchronous_commit=on/remote_write/remote_apply`): an acknowledged commit
had been flushed/applied by the synchronous standby and survived promotion of
that standby (RPO=0 for those acknowledged commits in the disposable drill).
This guarantee is conditional on the synchronous configuration remaining
healthy: if the required standby is lost, commits block (or an operator/cancel
explicitly releases them with the C warning/clear-config semantics, at which
point those commits are no longer synchronous). Synchronous mode does not add
automatic failover, fencing, quorum management, or offsite durability; keep
native PG18 WAL archiving, verified base backups, and PITR exercises per
`backup-restore-pitr.md` as the source-of-truth backup/recovery path. A pgrust
replica is not a backup.

### 6.5 Gated pgrust promotion drill

`physical_failover_drill.sh` with `--replica-flavor pgrust` runs the streaming
and read-only checks and then stops with exit code `3` and report status
`PASS_WITH_GATED_PROMOTE` unless `--experimental-pgrust-promote` is explicitly
passed on a disposable cluster. With that flag, it calls
`pg_promote(true, timeout)` on the disposable pgrust replica, verifies
`pg_is_in_recovery() = false`, data checksums (required `on` on both sides)
and a probe write, then verifies the timeline bump
(`pg_walfile_name()` TLI `N` -> `N+1`; report fields
`timeline_bumped`/`primary_timeline`/`promoted_timeline`), and marks the report
`experimental_pgrust_promote: true`, `production_supported: false`. It also
records replica `pg_stat_wal_receiver` fields on the success path. That is
characterization of the code in `xlogrecovery`/`pg_promote`, **not** production
failover evidence. W125 ran this path successfully on a fresh Linux aarch64
artifact (official PG18.7 primary; gate still exited 3 without the flag;
native reference drill remained PASS), plus bounded sustained/reconnect/crash
stress and manual TLS verify-full/SCRAM experiments. W127 validated the
automated `--tls-scram` variant (TLSv1.3 client/replica/walsender/post-promote,
self-signed cert + SCRAM passfile, non-SSL rejected) through experimental
pgrust promotion, and added `ha_splitbrain_drill.sh` (gated; live requires
`--experimental-split-brain`, otherwise exit 3 without creating temp dirs).
That drill promotes a pgrust standby while the old native PG18 primary stays
running/writable: the old primary accepts writes (no automatic fencing/
split-brain resolution), timelines diverge (old 1 vs promoted 2 with timeline
history), naive standby rejoin fails and loops on old-timeline WAL (rebuild
required), a fresh native standby rebuilt via official `pg_basebackup` from
the promoted pgrust node catches up, and a cascading native standby catches up
through it. Bounded RPO/RTO is measured with a small insert load and a
simulated replication gap. Do not rely on it for HA: there is no quorum,
fencing/STONITH, leader election, or automatic failover, async RPO remains
> 0, and production failover/RPO/RTO were not validated. For process
validation of promotion use the official PostgreSQL 18 reference path:

```bash
scripts/replication/physical_failover_drill.sh \
  --pg-bin "$PG_BIN" --replica-flavor native --timeout 90 \
  --report /tmp/pgrust-native-failover-report.json
```

## 7. Replica rebuild

### 7.1 Physical pgrust replica

1. Preserve the old data directory, logs, and any crash artifacts. Stop the
   old pgrust process with `SIGINT`/`SIGTERM` (no `pg_ctl`); verify it exited
   before reusing ports/mounts.
2. On the native primary, inspect `pg_replication_slots`; drop stale pgrust
   slots after confirming the old replica is gone (an orphan slot retains WAL
   and can fill the primary disk), or create a fresh slot. Avoid reusing a slot
   with divergent history.
3. Take a fresh official PG18 `pg_basebackup -X stream -c fast` into a **new
   empty** directory and verify it with `pg_verifybackup` (never overwrite the
   only copy; never reuse a diverged pgrust data dir without `pg_rewind`,
   which pgrust does not ship).
4. Add `standby.signal`, set `primary_conninfo` (and `primary_slot_name` if
   used), `hot_standby=on`, pgrust runtime baseline, start pgrust, and verify
   recovery, streaming LSNs, lag, read-only rejection, and row checksums as in
   §3.2. Re-run `scripts/replication/physical_failover_drill.sh --no-promote`
   in staging and archive the report.

**Old-primary rejoin / native standby rebuilt from promoted pgrust:** an old
primary that diverged after a promotion cannot simply be converted to a
standby of the new timeline—PostgreSQL stops at `End of WAL reached on timeline
<N>` / `new timeline <N+1> forked off ... before current recovery point` and
retries without catching up; rewind (`pg_rewind`, not shipped by pgrust) or a
fresh rebuild is required. When rebuilding a **native** PG18 standby from a
promoted pgrust node, start the native standby with the promoted node's
`max_worker_processes` (pgrust defaults to 16 while native PG18 defaults to 8)
or recovery aborts with `insufficient parameter settings`; W127 validated
official `pg_basebackup`/`pg_verifybackup` from the promoted pgrust node plus a
two-level native cascade using this setting.

### 7.2 Logical pgrust subscriber

1. Stop dependent reads/queries; preserve logs.
2. On the pgrust subscriber, disable and drop the subscription:

   ```sql
   ALTER SUBSCRIPTION app_sub DISABLE;
   DROP SUBSCRIPTION app_sub;
   ```

   `DROP SUBSCRIPTION` normally connects to the native publisher to drop the
   slot. If the publisher is unreachable, set `slot_name = NONE` on the
   disabled subscription, drop it, then drop the leftover logical slot on the
   native publisher after confirming no apply worker is active
   (`pg_replication_slots`). Never leave an orphan logical slot.
3. Recreate target schema/tables from reviewed DDL (native PG18 `pg_dump
   --schema-only` or manual DDL); target DDL is not replicated. Verify any
   pgrust-specific DDL/extension/columnar compatibility in a disposable target
   first; ordinary heap tables are the validated baseline.
4. Recreate the publication if needed and re-run `CREATE SUBSCRIPTION ...
   WITH (copy_data=true, create_slot=true, ...)`; wait for
   `pg_subscription_rel.srsubstate = 'r'`, verify row counts/checksums, and
   confirm the slot's `confirmed_flush_lsn` advances. Re-run
   `scripts/replication/logical_drill.sh` (or snapshot fallback) and archive
   the report.

## 8. Drill cadence, commands, and evidence

### 8.1 Commands

```bash
# 1. Preflight (always; read-only)
scripts/replication/preflight.sh --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" --for all

# 2. Logical drill (disposable native PG18 source + disposable pgrust target)
scripts/replication/logical_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --mode logical --target-flavor pgrust \
  --timeout 90 --report /var/log/pgrust-drills/logical-$(date -u +%Y%m%dT%H%M%SZ).json

# Harness self-check with native target (official PG18 only; not pgrust evidence)
scripts/replication/logical_drill.sh \
  --pg-bin "$PG_BIN" --target-flavor native \
  --mode logical --timeout 60 --report /tmp/logical-native-report.json

# Snapshot fallback (pg_dump/psql; non-replicating)
scripts/replication/logical_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --mode snapshot-fallback --target-flavor pgrust \
  --report /var/log/pgrust-drills/logical-snapshot-report.json

# Existing guarded instances (approved test DBs only; names start pgrust_drill_)
scripts/replication/logical_drill.sh \
  --pg-bin "$PG_BIN" --existing-source --source-host db-test --source-port 5432 \
  --source-user postgres --source-db pgrust_drill_app --source-passfile /etc/pgrust-drills/source.pgpass \
  --existing-target --target-host replica-test --target-port 5432 \
  --target-user postgres --target-db pgrust_drill_app --target-passfile /etc/pgrust-drills/target.pgpass \
  --target-flavor pgrust --report /var/log/pgrust-drills/logical-existing-report.json

# 3. Physical streaming stream-only check against pgrust replica (no promote, exit 0)
scripts/replication/physical_failover_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --replica-flavor pgrust --no-promote \
  --timeout 90 --report /var/log/pgrust-drills/physical-stream-report.json

# Gated default: pgrust promotion is NOT run; exits 3 with report explaining next steps
scripts/replication/physical_failover_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" --replica-flavor pgrust

# Optional disposable-only characterization of pg_promote() on pgrust (not production evidence)
scripts/replication/physical_failover_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --replica-flavor pgrust --experimental-pgrust-promote \
  --timeout 90 --report /tmp/pgrust-experimental-promote-report.json

# Official PG18 reference promotion drill (disposable native primary + native replica)
scripts/replication/physical_failover_drill.sh \
  --pg-bin "$PG_BIN" --replica-flavor native --timeout 90 \
  --report /var/log/pgrust-drills/native-physical-failover-report.json

# Automated disposable TLS verify-full + SCRAM promotion drill (default gate
# still applies: add --experimental-pgrust-promote for disposable pgrust runs)
scripts/replication/physical_failover_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --replica-flavor pgrust --tls-scram --experimental-pgrust-promote \
  --timeout 90 --report /tmp/pgrust-tls-experimental-promote-report.json

# GATED experimental HA split-brain/fencing characterization (disposable only;
# live run exits 3 unless --experimental-split-brain is passed)
scripts/replication/ha_splitbrain_drill.sh --check \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR"
scripts/replication/ha_splitbrain_drill.sh --experimental-split-brain \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --timeout 90 --report /tmp/pgrust-ha-splitbrain-report.json
```

All four scripts accept `--help` and `--dry-run`/`--check` (preflight is
always check-only). Drill scripts write progress/diagnostics to stderr and a
single JSON report to stdout plus `--report FILE`; `--keep` keeps the local
disposable run directory, logs, report copy and short `/tmp` socket directory
(servers are still stopped; existing-instance owned objects are still
cleaned up). Exit codes:

| Script | Exit codes |
|---|---|
| `preflight.sh` | `0` all required checks for `--for` scope PASS (WARN allowed), `1` any required FAIL, `2` usage |
| `logical_drill.sh` | `0` PASS, `1` runtime/validation error, `2` usage |
| `physical_failover_drill.sh` | `0` PASS (including `--no-promote` or completed native/experimental promotion), `1` error, `2` usage, `3` pgrust promotion GATED (default pgrust run without `--experimental-pgrust-promote`) |
| `ha_splitbrain_drill.sh` | `0` PASS (experimental characterization with `--experimental-split-brain`, or `--check`), `1` error, `2` usage, `3` GATED (live run without `--experimental-split-brain`) |
| `sync_replication_drill.sh` | `0` PASS (or `--check`), `1` failure, `2` usage/validation |
| `test_replication_drills.sh` | `0` all offline tests passed, `1` failure, `2` usage |

Existing-instance guardrails: logical drill requires existing source/target
database names and schema to start with `pgrust_drill_`; physical drill with
`--primary-mode existing` requires `--allow-primary-writes`, a primary
database/schema starting with `pgrust_drill_`, and any `--slot` starting with
`pgrust_drill_`. Both refuse pre-existing test schema/slot/publication/
subscription names and clean up only objects created by the run (owned
slots/schemas/publication/subscription), even with `--keep`. Use disposable
clusters by default; existing-instance runs need explicit change approval and
prefer an isolated test cluster.

Synchronous replication disposable drill (two pgrust standbys, ports
55452-55454, ~30 s):

```bash
scripts/replication/sync_replication_drill.sh \
  --pg-bin "$PG_BIN" --pgrust-bin "$PGRUST_BIN_DIR" \
  --pgrust-share-dir "$PGRUST_PGSHAREDIR" \
  --primary-port 55452 --replica1-port 55453 --replica2-port 55454 \
  --timeout 30 --work-dir /tmp --report /tmp/pgrust-sync-rep-report.json
```

`--check` validates tools/versions/ports/work dir and prints planned scenarios
without starting a server; `test_replication_drills.sh` runs offline tests.

### 8.2 Cadence

- Run `preflight.sh` before every drill and after any package/binary,
  `pg_hba.conf`, TLS, port, or GUC change.
- Run `logical_drill.sh` weekly in staging (or after any pgrust/PostgreSQL
  change, publication/subscription change, or replication incident); run both
  `logical` and `snapshot-fallback` where the fallback is part of the runbook.
- Run `physical_failover_drill.sh --replica-flavor pgrust --no-promote`
  weekly against the pgrust replica candidate, and after any pgrust version
  change; record lag/checksum results. Run `sync_replication_drill.sh`
  whenever `synchronous_standby_names`/`synchronous_commit` policies or
  standby names change (and periodically); record its JSON report and archive
  it with the failover drills (disposable sync semantics, not production HA).
  The weekly experimental workflow runs the trust and `--tls-scram` sync drill
  in the `sync-rep` job with `--cascade --promotion-chain` on trust/TLS/native
  runs (plus 34 offline replication tests); hosted dispatch is pending and
  this is not a production/PR gate.
- Run the native PG18 reference `--replica-flavor native` promotion drill at
  least quarterly and after PostgreSQL minor upgrades or failover-procedure
  changes (or monthly for critical services); record measured RPO/RTO and
  verify cleanup left no test objects on shared instances.
- Run `--experimental-pgrust-promote` and `--tls-scram` only on disposable
  clusters when tracking pgrust recovery/TLS fixes; label reports as
  experimental evidence, not production readiness. Run
  `ha_splitbrain_drill.sh --experimental-split-brain` only on disposable
  clusters for HA/fencing characterization (it intentionally creates
  split-brain/divergence while the old primary stays writable); it is not an
  automatic-failover procedure. Run `test_replication_drills.sh` offline as
  part of script changes. Re-run the native PG18 backup/restore/PITR drills
  (`scripts/ops/backup_logical.sh`, `restore_drill.sh`, `pitr_drill.sh`) on
  their own cadence from `backup-restore-pitr.md`.

## 9. Verification checklist

Copy into the drill/change record and mark each item:

- [ ] Scope and approval recorded: disposable cluster or approved existing
      test instances; database/schema/slot names use `pgrust_drill_`.
- [ ] Preflight PASS for the exact scope (`preflight.sh --for ...`); official
      PostgreSQL 18 tools and pgrust `postgres`/`initdb`/share tree versions
      recorded; work dir writable; drill ports free/distinct (non-5432).
- [ ] Source of truth confirmed native PostgreSQL 18 (`SELECT version()`;
      not pgrust), `wal_level` appropriate (`replica`/`logical` physical,
      `logical` logical), `max_wal_senders`/`max_replication_slots` sufficient.
- [ ] Replication role/pg_hba/TLS plan reviewed; credentials only via mode-0600
      passfile/secret store (no passwords in argv, logs, report, or SQL text
      where avoidable).
- [ ] pgrust runtime baseline: `RUST_MIN_STACK=33554432`, stack limit 65520,
      `io_method=sync`, `max_stack_depth=60000`, data dir 0700, non-root
      account, share tree readable.
- [ ] Physical path: official `pg_basebackup -X stream -c fast` into new dir,
      `pg_verifybackup` PASS, `standby.signal` created, `primary_conninfo`
      validated, `hot_standby=on`, optional physical slot monitored.
- [ ] Physical replica is in recovery (`pg_is_in_recovery()=true`), streams
      (receive/replay LSNs advance), and rejects writes (read-only error).
- [ ] Logical path: publication/publication table list correct; matching
      target DDL (including sequence setup) exists before subscription;
      `pg_subscription_rel.srsubstate='r'`; subscriber enabled; `pg_stat_subscription`
      workers present; publisher logical slot active/advancing.
- [ ] Initial snapshot checksum matches source; INSERT/UPDATE/DELETE
      replication checksum matches; sequence-state divergence observed and
      recorded; DDL non-replication confirmed; manually applied target DDL
      followed by replicated tagged row verified.
- [ ] Lag measured on primary and replica (`pg_stat_replication`/
      `pg_replication_slots`/replay LSN or logical confirmed_flush_lsn);
      thresholds/alerts and owner recorded; measured RPO/RTO recorded.
- [ ] Promotion decision recorded: production path keeps native PG18 as
      source of truth and does NOT promote pgrust; any pgrust promotion run is
      disposable and `experimental_pgrust_promote=true`/`production_supported=false`;
      data checksums reported `on` on both sides; native reference (and any
      experimental pgrust characterization) verified `pg_is_in_recovery()=false`,
      timeline bump `N` -> `N+1` (`promotion_timeline_bump`), matching checksum,
      and accepted probe write/read.
- [ ] If TLS/SCRAM was requested: `--tls-scram` report shows `tls.enabled=true`,
      `sslmode=verify-full`, `nonssl_rejected=true`, and TLS versions on
      client/replica/walsender/post-promote (sync drill: `tls` fields on
      primary/replica1/replica2 clients, both walsenders, and post-promote;
      `two_phase` SyncRep waits; `high_load` acked rows/checksum/sync state);
      no secret in report/logs/argv and cert/key/passfile removed with run dir. If
      split-brain/fencing characterization was run: report is
      `experimental_split_brain=true`/`production_supported=false`, records
      old-primary writability/no fencing, timeline divergence, RPO/RTO, and
      naive rejoin failure; it is never treated as automatic failover.
- [ ] Cleanup verified: disposable processes stopped and temp dir removed
      (unless `--keep`); no orphan slots/publications/subscriptions/schemas
      left on existing instances; JSON report archived with stdout/report paths.
- [ ] Follow-up actions/tickets recorded for any FAIL/WARN/NEEDS-VERIFICATION
      item; next drill date scheduled.

## 10. Open verification items

Until a passing drill report is attached for the exact binaries/environment,
the following remain **NEEDS-VERIFICATION** (not claims):

- pgrust physical standby end-to-end (basebackup start, streaming, hot
  standby read-only, replay catches up) on the deployed pgrust build — passed
  on a disposable macOS dev build (W25) and a Linux aarch64 fresh
  `fast-profile` artifact (W125, including bounded restart/reconnect and
  standby `SIGKILL` crash recovery stress; see
  `docs/production/replication-live-results.md`); still needs deployed-build,
  x86_64/release, high-load/long-duration, and scheduled-CI coverage;
- pgrust logical subscriber end-to-end (`CREATE SUBSCRIPTION`, tablesync,
  apply DML, manual DDL follow-up, sequence caveat) on the deployed build —
  passed for a plain table on the same disposable run (see
  `docs/production/replication-live-results.md`); advanced features and
  snapshot-mode sequence `setval` remain unverified. Note the stale
  `subscriptioncmds/src/lib.rs` header comment;
- pgrust monitoring view fields (`pg_stat_wal_receiver`,
  `pg_stat_subscription`, `pg_stat_subscription_stats`, and replica-side
  `pg_stat_wal_receiver` fields) versus native PG18 — W125 observed replica
  `pg_stat_wal_receiver` fields on success (status/host/port/slot/LSNs), while
  logical subscriber views and wider field parity remain unverified;
- pgrust logical publisher / snapshot export/use (contained refusal in
  `walsender/src/lib.rs:1141`); keep the publisher native PG18;
- pgrust promotion/failover (gated, experimental only; not a production path)
  — W125 characterized `pg_promote()`, timeline bump, post-promote writes,
  data checksums (`pg_checksums --check` clean on the promoted data dir) and
  bounded stress on one Linux artifact; W127 added gated split-brain/fencing
  characterization (unfenced old primary stays writable, timeline 1 vs 2
  divergence, rebuild from promoted pgrust node, two-level native cascade,
  injected-gap bounded RPO 20 rows/3048 bytes and ~126 ms RTO) plus automated
  TLS verify-full + SCRAM drill options. W140 added
  `scripts/replication/sync_replication_drill.sh` (+ 6 offline tests, now 19
  in `test_replication_drills.sh`) and live-validated synchronous replication
  on a fresh Linux aarch64 artifact: `FIRST` priority takeover, `ANY 1`/`ANY 2`
  quorum, `remote_apply` vs `on` with replay paused, `SyncRep` wait/cancel,
  dead sync standby blocking with no silent RPO>0 success, acked-commit RPO=0
  across promotion (timeline bump, empty `pg_stat_replication`, clearing
  copied sync config on the promoted node), and native PG18 primary -> pgrust
  synchronous standby. W142 added `--tls-scram` sync drill, 2PC
  `PREPARE TRANSACTION`/`COMMIT PREPARED` SyncRep waits + dead-standby
  boundary, bounded concurrent high-load commit sanity check, and experimental
  workflow `sync-rep` wiring (23 offline replication tests; live trust/TLS
  runs PASS on the reused W140 Linux artifact; see
  `docs/production/replication-live-results.md`). W148 added bounded
  sustained soak with pause/restart faults and cross-flavor pgrust primary ->
  official PG18.7 sync standby live validation (trust, TLS/SCRAM+2PC+soak,
  native standby; 30 offline tests; no Rust change/bug found). HA
  fencing/quorum manager/automatic failover/split-brain prevention,
  long-duration (hours/24-72h) soak, power-loss/fsync faults, real
  multi-host network/latency (W167 covers real single-host network
  namespaces/veth/netem/iptables only), repeated multi-failover timeline chains, pgrust
  cascading sync standbys, production high-load and x86_64/release evidence,
  and hosted `sync-rep` CI dispatch remain unverified;
- any pgrust columnar-table target or advanced logical features (row filters,
  partitioned tables, generated columns, binary COPY) beyond the tablesync
  subset;
- TLS-authenticated replication between native PG18 and pgrust — W125
  manually passed TLS verify-full + SCRAM streaming/promotion and an
  existing-primary passfile drill with pgrust server TLS; W127 added and
  live-validated `--tls-scram` on the disposable drill (self-signed cert,
  `verify-full`, SCRAM passfile, TLSv1.3 client/walsender/post-promote,
  non-SSL rejected). Default remains localhost trust unless `--tls-scram` is
  passed; existing-primary TLS still needs caller env; cert rotation/expiry,
  mTLS/CRL/hostname negatives, and credential stores remain unverified;
- pgrust PITR/basebackup recovery (W3 `pitr_drill.sh` pgrust path remains
  explicitly gated; use native PG18 PITR).

- **W245 multi-host lab note (experimental only):** a real 3-VPS x86_64 lab
  (fresh artifact from main `2e28f540c6`, TLSv1.3 + SCRAM, peer-restricted
  ports 56432/56440) validated cross-host sync replication, iptables high-port
  partition, local-only vs timed-out sync write behavior, fail-closed
  unreachable fence hook, remote SSH process-kill fence before `pg_promote`
  (timeline 2), TLS/SCRAM client retry, witness epoch2 reconcile/stale/NO_MAJORITY,
  official PG18 `pg_basebackup` rebuild/rejoin with new synchronous standby,
  and offline `pg_checksums --check` 0 bad; see
  `docs/production/replication-live-results.md` W245. This does not implement
  production consensus/STONITH or change `production_supported=false`.

- **W247 built-in HA lease fencing (code + offline/e2e tests only):**
  `pgrust.ha_lease_file` + `pgrust.ha_lease_safety_margin_ms` enforce a
  supervisor-written `pgrust-ha-lease-v1` lease file: aux polling (<=100ms),
  monotonic deadline with safety margin plus W255 wall-clock freshness
  (`updated_unix_ms` age/future check; stale file after crash-restart is
  expired immediately), fail-closed parse/permissions
  (regular non-symlink owner-only 0600), primary fencing on missing/invalid/
  expired/stale/standby lease (persisted `fenced`, SIGTERM sessions, write-
  gate rejection at statement entry and xact commit/prepare with SQLSTATE
  `57P03`), no auto-unfence on renewal (explicit `/v1/fence {"fenced":false}`
  required), status/role `term` reporting, and promotion `expected_term`
  validation against a fresh lease read. Standby promotion sequence: write
  `role=primary term=T remaining>margin` -> `POST /v1/promote expected_term=T`
  -> wait primary. `/v1/fence` epoch/incarnation admission and `no_term_source`
  behavior when HA is unset are unchanged. Production limits: this is a local
  lease file reader/enforcer, not an etcd client, consensus, watchdog, or
  STONITH provider; a real supervisor (W248), failure detector, external
  fencing, and multi-host live/soak qualification remain required and no
  production HA claim is made yet.
