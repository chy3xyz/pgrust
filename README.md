<h1 align="center">pgrust</h1>

<p align="center">
  <strong>A Rust rewrite of Postgres.</strong>
</p>

<p align="center">
  <img alt="Postgres 18.6" src="https://img.shields.io/badge/Postgres-18.6-336791">
  <img alt="Version: v0.4-beta" src="https://img.shields.io/badge/version-v0.4--beta-blue">
  <a href="LICENSE"><img alt="License: AGPL-3.0" src="https://img.shields.io/badge/license-AGPL--3.0-blue"></a>
</p>

<div align="center">
  <a href="https://pgrust.com"><strong>Try pgrust in your browser →</strong></a>
  <span>&nbsp;&nbsp;|&nbsp;&nbsp;</span>
  <a href="https://discord.gg/FZZ4dbdvwU">Discord</a>
  <span>&nbsp;&nbsp;|&nbsp;&nbsp;</span>
  <a href="https://pgrust.com/#updates">Updates</a>
  <span>&nbsp;&nbsp;|&nbsp;&nbsp;</span>
  <a href="https://github.com/malisper/pgrust/issues">Issues</a>
</div>

<br />

> **New:** [Video of Michael's talk at PlanetScale on pgrust](https://www.youtube.com/watch?v=7L_nG3EBjck) — and the [slides](https://drive.google.com/file/d/1_wDk4HPE9-MuiPBo_X-QdJUmFtVV0p8p/view).
>
> [How AI Changes the Economics of JIT Compilers](https://malisper.me/how-ai-changes-the-economics-of-jit-compilers/)
>
> **v0.4-beta is out:** [the release post](https://pgrust.com/blog/pgrust-v0-4-beta/) and [what's new](#whats-new-in-v04-beta).

pgrust is a re-implementation of Postgres meant to show what Postgres would
look like if it was built in 2026. It is wire compatible and even SQL dialect
compatible with Postgres.

Every line is Rust, written to match the behavior of the C implementation.
Rust makes it easy to re-architect several core Postgres pieces. pgrust has:

- Gravity, a new vectorized push-based, JIT compiled query engine
- A thread based concurrency model
- A query scheduler designed to keep any individual query from taking down
  your database
- An automatic memory manager: one memory budget, sized from the machine,
  covers the buffer pool, the columnar caches and running queries, and gives
  pgrust control of what happens when you're running low on memory, greatly
  reducing the chance of your whole DB being taken down by the OS OOM killer

and many other really awesome pieces. The scheduler and the memory manager go
after two of
[the four horsemen behind thousands of Postgres outages](https://malisper.me/the-four-horsemen-behind-thousands-of-postgres-outages/).

## Quickstart

**In your browser:** <https://pgrust.com>, a full pgrust server compiled to
WebAssembly, no install.

**On your machine:** download a release tarball from
<https://pgrust.com/downloads/v0.4-beta/>. Each one is self-contained: it
carries pgrust's own `bin/postgres`, `bin/initdb`, `bin/psql`, the read-only
`bin/pg_controldata`, offline `bin/pg_checksums`, and offline read-only
`bin/pg_waldump` tools, plus the share files they read, so you do not need a
PostgreSQL install. Tarballs packaged after W260 also carry the operator
payload (`scripts/ops/`, `deploy/`, `docs/runbooks/`) used by the single-node
preflight, systemd/backup templates, and runbooks. The tarballs do not include
`pg_dump`, `pg_restore`, `pg_ctl`, `pg_basebackup`, or other official
PostgreSQL 18 server/backup tools. The Linux
binaries need glibc 2.34 or newer (Debian 12, Ubuntu 22.04, RHEL/Rocky 9 and
later); the macOS binaries need macOS 11 or newer.

| Tarball | Runs on |
|---|---|
| [`pgrust-0.4-beta-linux-x86_64.tar.gz`](https://pgrust.com/downloads/v0.4-beta/pgrust-0.4-beta-linux-x86_64.tar.gz) | any x86-64 CPU |
| [`pgrust-0.4-beta-linux-aarch64.tar.gz`](https://pgrust.com/downloads/v0.4-beta/pgrust-0.4-beta-linux-aarch64.tar.gz) | any 64-bit Arm CPU |
| [`pgrust-0.4-beta-linux-x86_64-znver3.tar.gz`](https://pgrust.com/downloads/v0.4-beta/pgrust-0.4-beta-linux-x86_64-znver3.tar.gz) | tuned for AMD Zen 3 and newer |
| [`pgrust-0.4-beta-linux-aarch64-neoverse-v2.tar.gz`](https://pgrust.com/downloads/v0.4-beta/pgrust-0.4-beta-linux-aarch64-neoverse-v2.tar.gz) | tuned for Neoverse-V2 (AWS Graviton4, NVIDIA Grace) |
| [`pgrust-0.4-beta-macos-arm64.tar.gz`](https://pgrust.com/downloads/v0.4-beta/pgrust-0.4-beta-macos-arm64.tar.gz) | macOS on Apple Silicon |
| [`pgrust-0.4-beta-macos-x86_64.tar.gz`](https://pgrust.com/downloads/v0.4-beta/pgrust-0.4-beta-macos-x86_64.tar.gz) | macOS on Intel |
| [`pgrust-0.4-beta-macos-universal.tar.gz`](https://pgrust.com/downloads/v0.4-beta/pgrust-0.4-beta-macos-universal.tar.gz) | macOS, either (both architectures in one binary) |

The Linux builds are profile-guided optimized. The tuned builds use
instructions only those CPUs (and newer ones) have; when in doubt, take the
generic build. Every tarball has a `.sha256` file next to it, and
[`MANIFEST.txt`](https://pgrust.com/downloads/v0.4-beta/MANIFEST.txt) lists
them all.

### Linux

```bash
# Pick your build: linux-x86_64, linux-aarch64, linux-x86_64-znver3 or
# linux-aarch64-neoverse-v2 (see the table above).
PLATFORM=linux-x86_64

# Download pgrust, verify the checksum and unpack it.
curl -LO "https://pgrust.com/downloads/v0.4-beta/pgrust-0.4-beta-$PLATFORM.tar.gz"
curl -LO "https://pgrust.com/downloads/v0.4-beta/pgrust-0.4-beta-$PLATFORM.tar.gz.sha256"
sha256sum -c "pgrust-0.4-beta-$PLATFORM.tar.gz.sha256"
tar xzf "pgrust-0.4-beta-$PLATFORM.tar.gz"
cd pgrust-0.4-beta-linux-*/

# Create a data directory with pgrust's initdb.
bin/initdb -D /tmp/pgrust-data --no-locale --encoding UTF8 -U postgres

# Start the server. It runs in the foreground and logs to this terminal.
ulimit -s 65520
RUST_MIN_STACK=33554432 bin/postgres \
  -D /tmp/pgrust-data \
  -k /tmp -p 5432 \
  -c listen_addresses= \
  -c io_method=sync \
  -c max_stack_depth=60000
```

Leave the server running and connect from a second terminal, in the same
directory:

```bash
bin/psql -h /tmp -p 5432 -U postgres -c "select version()"
```

You should see `PostgreSQL 18.6 (pgrust 0.4-beta, build <commit>) on ...`,
where `<commit>` is the short commit the binary was built from.
`bin/postgres --version` prints `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`.

### Docker

The prebuilt image on Docker Hub,
[`malisper/pgrust`](https://hub.docker.com/r/malisper/pgrust), is a drop-in
replacement for the official `postgres` image: same env vars
(`POSTGRES_PASSWORD`, `POSTGRES_USER`, `POSTGRES_DB`, `PGDATA`, ...), same
`/docker-entrypoint-initdb.d` init scripts, and the same PostgreSQL 18 data
layout: the declared volume is `/var/lib/postgresql` and the inherited default
`PGDATA` is `/var/lib/postgresql/18/docker` (mount `/var/lib/postgresql`, not
the pre-PostgreSQL-18 `/var/lib/postgresql/data` path). It carries the same
`postgres` and `initdb` binaries as the Linux release tarballs above, and
initializes the cluster with
pgrust's own `initdb`; the only C PostgreSQL component in the image is `psql`
for the init scripts. `malisper/pgrust:v0.4-beta` is multi-arch (amd64 +
arm64); `v0.4-beta-amd64` and `v0.4-beta-arm64` pin one architecture.

```bash
docker run -d --name pgrust -e POSTGRES_PASSWORD=secret -p 5432:5432 malisper/pgrust:v0.4-beta
```

Then connect, with your own `psql` or the one in the image:

```bash
psql -h localhost -p 5432 -U postgres
docker exec -it pgrust psql -U postgres
```

`malisper/pgrust:latest` still points at v0.3; use the `v0.4-beta` tag to get
this release. A data volume written by v0.3 holding columnar tables needs the
dump and restore described under
[Stopping, restarting, cleaning up](#stopping-restarting-cleaning-up).

### Building a fork image

The root `Dockerfile` builds the server from this checkout and packages it in
the official PostgreSQL 18 image shape. The stock server-side binaries are
removed and replaced by pgrust's `postgres` and `initdb`; the stock PostgreSQL
18 client tools (`psql`, `pg_dump`, `pg_restore`, `pg_isready`, ...) remain for
init scripts, operator access and logical backup drills. Because pgrust does
not use `pg_ctl`, `docker/entrypoint.sh` replaces the stock entrypoint with the
pgrust-compatible port of the official postgres image contract (including
`POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB`, `POSTGRES_INITDB_ARGS` and
`/docker-entrypoint-initdb.d`). The image inherits the pinned PostgreSQL 18
base's `PGDATA=/var/lib/postgresql/18/docker` and `VOLUME /var/lib/postgresql`.

```bash
# dist is the default because it matches the published artifact's fat-LTO profile.
scripts/build-image.sh

# A release-profile build is faster for a local compatibility experiment.
IMAGE_NAME=pgrust-fork:local PGRUST_CARGO_PROFILE=release scripts/build-image.sh
```

The script stamps the image with the checkout commit (`-dirty` when tracked
files are modified). `POSTGRES_BASE` and `RUST_IMAGE` can be overridden, but
pin production candidates by digest and record the exact image digest used in
the evaluation. Docker builds compile the full server inside the container;
use `CARGO_BUILD_JOBS` to limit parallelism on small machines.

### macOS

```bash
# Pick your build: macos-arm64 (Apple Silicon), macos-x86_64 (Intel) or
# macos-universal (both).
PLATFORM=macos-arm64

# Download pgrust, verify the checksum and unpack it. Download with curl: curl
# does not set the quarantine flag a browser download gets, so Gatekeeper stays
# out of the way (see the note below).
curl -LO "https://pgrust.com/downloads/v0.4-beta/pgrust-0.4-beta-$PLATFORM.tar.gz"
curl -LO "https://pgrust.com/downloads/v0.4-beta/pgrust-0.4-beta-$PLATFORM.tar.gz.sha256"
shasum -a 256 -c "pgrust-0.4-beta-$PLATFORM.tar.gz.sha256"
tar xzf "pgrust-0.4-beta-$PLATFORM.tar.gz"
cd "pgrust-0.4-beta-$PLATFORM"

# Create a data directory with pgrust's initdb.
bin/initdb -D /tmp/pgrust-data --no-locale --encoding UTF8 -U postgres

# Start the server. It runs in the foreground and logs to this terminal.
ulimit -s 65520
RUST_MIN_STACK=33554432 bin/postgres \
  -D /tmp/pgrust-data \
  -k /tmp -p 5432 \
  -c listen_addresses= \
  -c io_method=sync \
  -c max_stack_depth=60000
```

Leave the server running and connect from a second terminal, in the same
directory:

```bash
bin/psql -h /tmp -p 5432 -U postgres -c "select version()"
```

**A note on Gatekeeper:** the macOS binaries are signed ad hoc, not notarized
by Apple. Downloaded with curl as above, they are never quarantined and none
of this comes up. If you download with a browser instead, macOS refuses to run
them with "Apple could not verify ... is free of malware". Clear the flag with
`xattr -dr com.apple.quarantine pgrust-0.4-beta-$PLATFORM`, or approve each
binary under System Settings > Privacy & Security > "Open Anyway".

### Columnar tables

Columnar storage (`pgrcolumnar`) is a table access method. Register it once in
each database, then create tables with `USING pgrcolumnar`:

```sql
CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;

CREATE TABLE events (id bigint, kind text, val double precision, at timestamp)
  USING pgrcolumnar;
```

### Stopping, restarting, cleaning up

- **Stop the server** with Ctrl-C in its terminal, or `kill -INT <pid>`. That
  is Postgres' fast shutdown and it is safe.
- **Start it again** by rerunning the same server command with the same data
  directory. Your data is preserved across restarts.
- **Start over** by deleting the data directory: `rm -rf /tmp/pgrust-data`.
  This deletes all data in it.
- **If startup fails with** `FATAL: lock file "/tmp/.s.PGSQL.5432.lock"
  already exists`, another server, most likely an existing Postgres install,
  is already using port 5432. Start pgrust on a different port with `-p 5433`
  and connect with `psql -h /tmp -p 5433 -U postgres`. Whenever a regular
  Postgres is running on the same machine, check `select version()` after
  connecting; it is easy to silently connect to the wrong server and wonder
  why nothing behaves like pgrust.
- **If startup fails with** `could not open directory
  "/usr/local/pgsql/share/timezone"`, the server cannot find its share files.
  It reads them from the `share` directory beside the binary, so run
  `bin/postgres` from the unpacked tarball as is, without moving the binary
  away from `bin/share`. `PGRUST_PGSHAREDIR` and `PGRUST_TZDIR` point it
  elsewhere.
- **Columnar tables from v0.3** (`USING pgrcolumnar`) are refused with an
  error saying the table is in the v0.3.x columnar format. Dump them with the
  v0.3 binary (`pg_dump`) and restore them into v0.4-beta.

## Status

We don't recommend running pgrust in production (yet), but we are
successfully running it ourselves internally. Keep Postgres as the source
of truth for data you can't afford to lose.

pgrust still has a lot of bugs. Our #1 priority right now is testing and
reliability.

If you need production ready Postgres today, use Postgres.

PostgreSQL extensions don't work out of the box: there is no stable
extension ABI in pgrust yet (no C extension ABI / dlopen path). But pgrust
ships a large number of bundled in-tree extensions, including pgvector,
pg_cron, pg_stat_statements, pg_trgm, hstore, pgcrypto, postgres_fdw and most
of contrib. PL/Python, PL/Perl, PL/Tcl, PostGIS, TimescaleDB, Citus,
pg_partman and third-party `.so` extensions are not supported; see
`docs/production/extension-support-boundary.md` for the boundary and the
fail-closed extension preflight in `scripts/ops/logical_upgrade.sh` /
`scripts/ops/native_pg_migrate.sh`.

## Production readiness

**pgrust is still `v0.4-beta` and is not recommended for production use.**
The production-readiness program (goals G0–G4 and workstreams W1–W12) has
landed verification, runbook, security, monitoring, and release scaffolding,
but live pgrust deployments still have to be validated for backup/restore/PITR,
upgrades, replication/failover, soak, columnar, and performance gates.
Experimental gated self-PITR drills (W111/W116/W119/W126/W141) exercise
small-scale pgrust restore, extra-database/DDL, concurrent-writer,
`pgrcolumnar` by-reference archive-part, and multi-promotion timeline-history
plus archive-corruption scenarios, but they are not production PITR evidence.
W145 adds a bounded weekly+manual soak CI lane (`.github/workflows/soak-ci.yml`,
default 10m 1k idle + 64 active in a disposable `postgres:18` container); it is
locally validated only (hosted dispatch pending) and is **not** a 24–72h soak
replacement. W246 adds a separate clean 24h x86_64 3,000-idle VPS soak PASS
(fresh `2e28f540c6` `dist`/full artifact; 2,892 samples, 0 missed intervals,
0 errors/timeouts, 0.7264 MB/conn, slope −3.428 MB/h, 289 checkpoints; evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w246-vps-clean-soak/`), closing
that 24h idle leg but not the 72h G3/5k/active/hosted soak gates. W148 extends
the experimental synchronous-replication drill with a bounded 30s soak
(p50/p95/p99, acked-row verification, standby pause/restart
fault injection) and cross-flavor pgrust primary -> official PG18.7 standby
validation; W150 adds a cascading async-only sync standby scenario and a
repeated timeline 1->2->3 promotion chain (plus a 120 s bounded soak run); it
remains disposable safety/semantics evidence, not production HA or
long-duration soak evidence. W152 adds a disposable WALGEN lifecycle /
hot-standby / failover drill (`scripts/replication/walgen_lifecycle_drill.sh`)
covering multi-table DDL/TRUNCATE/rewrite/reclaim, clean + SIGQUIT crash
recovery, `pg_waldump` `TABLE_DIR_GEN` checks, hot-standby streaming,
pause/SIGKILL restart, four typed WALGEN recovery negatives, and gated
promotion; live Linux evidence passed, but fsync/power-loss fault injection and
scheduled CI wiring remain open. W155 adds deterministic one-shot `LD_PRELOAD`
WALGEN publish fault injection (`fsync` tmp EIO/ENOSPC, `rename` EIO, table-dir
`fsync` EIO, `open` tmp EACCES) and explicit offline
`pg_checksums --repair-walgen` (provable missing/corrupt/stale/tampered stamp
reconstruction; typed no-write refusals for ambiguous/missing chains); live
Linux evidence passed (5 fault cases, 4 repair positives, 4 refusals, W152
lifecycle regression), but true power-loss/ENOSPC filesystem labs, multi-node
fencing/partition, scale soak, x86_64/release, and CI wiring remain open.
W156 extends the experimental synchronous-
replication drill with a privilege-free TCP partition/delay proxy (freeze/drop/
reconnect, bounded latency) and disposable TLS CA/leaf + SCRAM credential
rotation (reload, new cert serial/fingerprint/not_after, old-session survival,
old password rejected); live Linux trust/TLS runs passed, but it remains
single-host experimental evidence (no fencing/quorum/auto-failover, long soak,
real multi-host network, power-loss, or external PKI/HSM/mTLS). W159 adds
`--partition-failover` (partition-triggered sync-replication failover,
unfenced split-brain characterization, old-primary rebuild/rejoin from promoted
timeline 2 via official pg_basebackup, second promotion timeline 3, and
inherited sync-config reset) with trust, TLS+cert-rotation, and manual
stop-policy live Linux PASS runs; still gated experimental single-host
characterization, not production HA/fencing.

Fresh W175 Linux Docker rerun of the 112-test SQL regression selection on
current main binary code confirmed **99 PASS / 13 known divergences / 0
unexpected**. A deterministic semantic verifier
(`scripts/regress/analyze_sql_divergences.py`, 23 offline tests wired into
`scripts/ci/verify-all.sh --lane script-dry-runs`) classified all 118 diff
hunks with **0 real result mismatches / 0 unclassified hunks** (tie/unordered
order, EXPLAIN plan shape, and explicit `aggregates`/`sysviews` deltas); owner
ratifications for plan-shape acceptance, parallel/Gather semantics, and the
`sysviews` carve remain pending (`docs/production/regression-divergence-policy.md`).

W176 adds local Linux x86_64 isolation validation plus digest-pinned CI wiring
for the full-feature Linux SQL/isolation lane; hosted Actions remain disabled
(HTTP 422), and macOS long-schedule reruns remain blocked by host wake guard
(battery/clamshell preflight). See
`docs/production/isolation-linux-results.md`.

W203 strengthens logical backup data safety in `scripts/ops/backup_logical.sh`,
`restore_drill.sh`, `backup_cadence.sh`, and new `rekey_backup_envelope.sh`
(details in [backup/restore/PITR](docs/runbooks/backup-restore-pitr.md)):
an operator-command `--encrypt kms-envelope` mode wraps a random 32-byte DEK
(DEK only on stdin/private pipe, wrapped DEK in `.meta`, passphrase AES-CBC
path preserved), atomic local DEK rekeying leaves ciphertext `.sha256`
unchanged, and `--offsite-immutable` publishes verified offsite backup/sidecars
as mode-0444 with an append-only `immutable-manifest.tsv`
(`--offsite-verify-immutable`, optional `--offsite-chattr`, prune refusal).
68 offline cases pass; a disposable native PG18 `postgres:18 --network none`
live run validated KMS+immutable backup, immutable verify, restore from 0444
offsite, rekey/restore, and 12 fail-closed negatives
(`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w203-backup-immutable-kms/`).
This remains a local operator hook/filesystem mode, not an external
KMS/HSM/AEAD or cloud object-lock/WORM transport; scheduled cadence is
unchanged and WAL/basebackup/globals encryption/offsite remain open.

W210 adds encrypted WAL archive and verified immutable offsite delivery in
`scripts/ops/wal_archive_crypt.sh` (`push`/`fetch`/`verify`, plus
`--verify-archive`; details in [backup/restore/PITR](docs/runbooks/backup-restore-pitr.md)
§5.1.1): `push` streams completed WAL segments, timeline history, and
PostgreSQL `.backup` history files through OpenSSL AES-256-CBC/PBKDF2
(passphrase file only, no plaintext temp) into `<name>.enc` with an fsynced
`wal-archive-manifest.tsv` (W226 `pgrust-wal-archive-manifest-v2`, plaintext
and ciphertext SHA-256/size, encryption/key metadata, `mac_alg` +
`ciphertext_mac` HMAC-SHA256 over authenticated record fields + ciphertext),
idempotent re-push, and
fail-closed conflict/symlink/traversal/partial-file refusal; `fetch` verifies
hashes and atomically decrypts to the exact `restore_command` target with
offsite fallback; `verify` is read-only fail-closed; `--offsite-dir
--offsite-immutable` publishes verified 0444 objects plus an append-only
`immutable-manifest.tsv` v2 with MAC fields (optional `--offsite-chattr`, prune
refused). Offline cases pass in `scripts/ops/test_wal_archive_crypt.sh`
(W226: 146); a disposable
`postgres:18 --network none` non-root arm64 live run validated real PG18.7
`archive_command`/`restore_command`, 5 encrypted archive/offsite objects with
mode-0444 offsite manifests, verify PASS, two time-target PITR restores
(marker inclusion/exclusion, promoted timeline 2, checkpoint), and
wrong-passphrase/corrupt/missing/offsite-writable fail-closed negatives
(`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w210-wal-archive-crypt/`).
Limits: passphrase-only (no KMS/HSM hook, no AEAD/GCM; W226 adds
encrypt-then-MAC HMAC-SHA256 keyed from the same passphrase, no separate KMS/
HSM MAC key or automatic WAL-archive key rotation), local 0444/append-only
manifests are not cloud WORM/remote
transport, and retention/transport/scheduled timer firing remain
operator-managed/open.

W214 adds encrypted basebackup + verified immutable offsite + end-to-end
encrypted WAL PITR in `scripts/ops/basebackup_crypt.sh`
(`backup`/`restore`/`verify`/`--verify-backup`, passphrase AES-256-CBC/PBKDF2,
manifest `pgrust-basebackup-manifest-v2` with W226 `mac_alg` +
`ciphertext_mac` encrypt-then-MAC HMAC-SHA256, optional 0444 append-only
`immutable-manifest.tsv` v2, stream-decrypting safe-tar restore with
`pg_verifybackup` before atomic publish; details in
[backup/restore/PITR](docs/runbooks/backup-restore-pitr.md) §5.1.2): 267
offline cases pass in `scripts/ops/test_basebackup_crypt.sh` (W226 adds
MAC/tamper/legacy-refusal cases), and a disposable
native PG18.7 `postgres:18 --network none` arm64 live run validated encrypted
24.66 MB basebackup + 0444 immutable offsite + no plaintext temp, verify PASS,
two PITR restores using `wal_archive_crypt.sh` restore_command (local and
immutable-offsite fallback, markers/timeline 2), and wrong-passphrase/corrupt/
missing/tampered/writable-immutable negatives with targets absent
(`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w214-encrypted-basebackup/`).
Limits: passphrase-only (W226 adds encrypt-then-MAC HMAC-SHA256 over
ciphertext + authenticated manifest fields keyed from the same passphrase; no
AEAD/GCM, separate KMS/HSM MAC key, or key rotation), local 0444/append-only is
not cloud WORM/remote transport, tablespace symlink layouts rejected, globals
not included, retention/scheduling operator-managed.

W219 validates the same encrypted WAL archive + encrypted basebackup + PITR
flow on a **pgrust 0.4 source** (W199 arm64 artifact, disposable
`postgres:18 --network none`), including pgrust by-reference `.pgrc` archive
parts (`wal_archive_crypt.sh` filename support, 134 WAL + 254 basebackup
offline cases): 27 encrypted WAL/offsite entries, encrypted 24.85 MB
basebackup + 0444 immutable offsite, local/immutable-offsite restore verified
by official PG18 `pg_verifybackup`, T1/T2 PITR pgrust target recovery with
expected markers/columnar rows/timeline 2/`pg_checksums --check` PASS, and 18
fail-closed negatives (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w219-pgrust-encrypted-pitr/`).
This remains small-scale arm64 experimental evidence (`production_supported=false`;
pgrust self-PITR gate unchanged, native PG18 remains the production PITR path);
passphrase-only AES-CBC/PBKDF2 without AEAD/KMS/HSM/key rotation, local
0444/append-only offsite is not cloud WORM/remote transport, and
x86_64/hosted CI/scale/cadence wiring remain open.

W222 adds the automated encrypted PITR cadence wrapper
`scripts/ops/pitr_encrypted_cadence.sh` (integrating W210
`wal_archive_crypt.sh` + W214 `basebackup_crypt.sh`, with W219 `.pgrc`
verify-only compatibility) plus offline `scripts/ops/test_pitr_encrypted_cadence.sh`
and hardened `deploy/backup/pgrust-pitr-encrypted-verify.service` and `deploy/backup/pgrust-pitr-encrypted-verify.timer` +
`PITR_ENCRYPTED_*` env knobs (details in
[backup/restore/PITR](docs/runbooks/backup-restore-pitr.md) §5.1.3):
`--check`/`--dry-run`, `--verify-only`, manifest age/RPO thresholds, separate
basebackup/WAL local immutable-style offsite dirs, encrypted basebackup restore
via `basebackup_crypt.sh restore` with `restore_command` calling
`wal_archive_crypt.sh fetch`, marker/row/checksum/SQL/timeline assertions,
wall-clock RTO, cleanup, atomic mode-0600 JSON/Markdown reports, and
append-only JSONL history (`pgrust-encrypted-pitr-cadence-report-v1` /
`-history-v1`). **209/209** offline cases pass; a disposable
`postgres:18 --network none` non-root arm64 live run validated verify-only and
full T1/T2 encrypted PITR (24.66 MB encrypted basebackup + 0444 immutable
offsites, 5 encrypted WAL entries, marker inclusion/exclusion, timeline 2,
RTO 2s each, 10 fail-closed negatives, secret sweep,
`systemd-analyze verify` PASS; evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w222-encrypted-pitr-cadence/`).
Limits: native PostgreSQL 18 encrypted path only (pgrust-source encrypted PITR
cadence remains gated/experimental; existing `pitr_drill.sh`/`pitr_cadence.sh`
unchanged), passphrase-only AES-256-CBC/PBKDF2 without AEAD/KMS/HSM/automatic
key rotation, separate local 0444/append-only offsites are not cloud WORM or
remote transport, reports/history local only, and the timer was statically
verified but not installed/fired on a host.

W226 adds encrypt-then-MAC HMAC-SHA256 authentication across encrypted backup
paths via shared streaming helper `scripts/ops/hmac_sha256_file.pl` (Perl core
`Digest::SHA`): `mac_key = HMAC-SHA256(passphrase-or-DEK,
"pgrust-encrypt-then-mac-v1")`, tag over canonical authenticated metadata +
ciphertext bytes (`mac_alg=hmac-sha256`, `ciphertext_mac=<64 hex>`; constant-time
verification). Logical `.meta`, `pgrust-immutable-offsite-manifest-v2`, WAL
`pgrust-wal-archive-manifest-v2`/`-immutable-manifest-v2`, and basebackup
`pgrust-basebackup-manifest-v2`/`-immutable-manifest-v2` carry the MAC;
restore/fetch/verify/offsite/cadence/rekey paths recompute it and refuse
missing/tampered MAC or legacy v1/unauthenticated artifacts fail-closed;
`pitr_encrypted_cadence.sh` reports `encryption.mac_alg=hmac-sha256`,
`authenticated=true` and JSONL `mac`; passphrase/key stays in file/private temp
only, never argv/logs/meta/report. Offline suites: 45 encryption + 73
immutable/KMS + 146 WAL + 274 basebackup + 300 PITR cadence + 50 backup cadence
all PASS. Disposable `postgres:18 --network none` arm64 live (PG18.7, OpenSSL
3.5.10, Perl 5.40.1): encrypted logical backup/restore + immutable verify,
encrypted WAL push/fetch/verify, encrypted basebackup verify/restore, encrypted
PITR T1 (`before_backup,before_target`, timeline 2), cadence verify-only PASS +
tampered-MAC FAIL, 24 fail-closed tamper/wrong-passphrase negatives with no
targets left, secret sweep PASS (evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w226-authenticated-encryption/`).
Limits: still AES-256-CBC/PBKDF2 (no AEAD/GCM), MAC key derived from same
passphrase/DEK (no separate KMS/HSM MAC key or automatic rotation), local 0444
immutable offsite is not cloud WORM/remote transport, globals/tablespace/gaps
from W203/W210/W214 unchanged; pre-W226 encrypted artifacts fail closed and
must be re-created.

W230 adds optional independent MAC key separation and an operator KMS/HSM
MAC-key unwrap hook for the W226 encrypt-then-MAC encrypted paths
(`backup_logical.sh`, `restore_drill.sh`, `rekey_backup_envelope.sh`,
`backup_cadence.sh`, `wal_archive_crypt.sh`, `basebackup_crypt.sh`,
`pitr_encrypted_cadence.sh`) via shared `scripts/ops/mac_key_lib.sh` and
`hmac_sha256_file.pl`: `--mac-key-file FILE` (raw >=32-byte owner-only
non-symlink; 0644/short/empty/symlink refused) or
`--mac-kms-unwrap-command CMD` (+ optional `--mac-kms-envelope-file`, env
`MAC_KEY_ID`; key only in private 0600 temp; never argv/logs/meta/report), plus
`--mac-key-id` or non-secret `sha256:<16hex>` fingerprint. Derived W226 v2
remains unchanged; independent keys use domain-separated
`mac_key=HMAC-SHA256(key,"pgrust-encrypt-then-mac-key-v2")` and tag prefix
`pgrust-etm-v3`, with authenticated `mac_key_source`/`mac_key_id` logical
metadata and explicit v3 WAL/basebackup/immutable manifests while derived v2
manifests stay compatible. Wrong/missing key, tampered source/id/ciphertext/
metadata/MAC, and v2/v3 source mismatch fail closed; rekey preserves/recomputes
MAC and can rotate an independent MAC key; cadence reports/history carry
`mac_key_source`, `mac_key_id`, `authenticated`, `mac_alg`. Offline suites:
70 encryption + 89 immutable/KMS + 175 WAL + 308 basebackup + 323 PITR cadence
+ 61 backup cadence all PASS. Disposable `postgres:18 --network none` arm64
live (PG18.7/OpenSSL 3.5.10/Perl 5.40.1): independent-MAC logical backup/
restore/immutable verify + KMS MAC hook, WAL push/fetch/verify + immutable v3,
basebackup verify/restore, cadence verify-only report/history MAC fields, 20
fail-closed negatives, secret sweep PASS (evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w230-separate-mac-key/`).
Limits: still AES-256-CBC/PBKDF2 (no AEAD/GCM), operator-supplied key/KMS
hook (no built-in external KMS/HSM client), no automatic key rotation, local
0444 not cloud WORM, prior gaps unchanged.

W235 closes the W222/W227 encrypted PITR systemd timer gap with a real
systemd PID1 live-fire in a disposable privileged arm64 `postgres:18`
container (systemd 257, `is-system-running=running`, 0 failed units):
native PG18.7 encrypted WAL/basebackup + immutable 0444 offsite fixture and
gated pgrust 0.4-source env (`--mode pgrust --experimental-pgrust-pitr`) both
fired timer-triggered full PASS runs (native PASS #1/#2 auto rerun + manual
`systemctl start` #3, wrong-passphrase and corrupt-basebackup timer runs
failed closed exit 1 with FAIL report/history, timer stayed active/rescheduled
#5, no mutation/secret leak; pgrust PASS #1/#2 with 22 `.pgrc` parts,
`experimental=true`/`production_supported=false`). Reports/history mode 0600;
`PITR_ENCRYPTED_ARGS` assertions and paths verified. Live fire found and fixed
a noexec-`/tmp` `PrivateTmp` bug: `restore_command` now invokes
`restore_wal.sh` via `/bin/sh` (`test_pitr_encrypted_cadence.sh` 325/325).
Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w235-systemd-pitr-timer/`.
Limits: disposable privileged container/systemd not a real host/VM,
container-only rapid-fire timer drop-in, single-host arm64, no
multi-host/x86_64/hosted CI; passphrase-only AES-256-CBC/PBKDF2 + W226
encrypt-then-MAC HMAC-SHA256 (no AEAD/GCM, built-in external KMS/HSM or
automatic key rotation), local 0444 offsites not cloud WORM/remote transport;
gated pgrust mode remains beta/experimental `production_supported=false`,
native PG18 remains the production PITR path.

W204 extends local continuous-verification tooling (hosted Actions still
disabled HTTP 422; no hosted run is claimed): sharded full-workspace
check/test lane (`scripts/ci/workspace-tests-full.sh`, `fuzzgen` excluded,
offline metadata enumeration, 8-shard nightly job), sanitizer/Miri wrapper
(`scripts/ci/sanitizers.sh`, ASan/TSan/pagepool TSan plus pinned Miri nightly;
UBSan explicit fail-closed GAP), x86_64+arm64 production/drill matrix
(`scripts/ci/live-drill-matrix.sh`; build/smoke/sql/isolation delegated;
upgrade/backup/soak live execution explicit GAPs), explicit crash-simulator/
fuzzgen live-mode GAP scaffold (`scripts/ci/live-crash-fuzz-modes.sh`), and a
workflow drift guard (`scripts/ci/test_workflow_matrix.py`). All additions are
locally dry-run/unit/actionlint-validated only; full-workspace compile and
sanitizer/live drills were not executed in this batch. See `docs/ci-matrix.md`.

W212 adds a deterministic non-gating extended SQL coverage lane
(`scripts/regress/run-extended-sql-regression.sh`, offline tests 88 passing)
covering 35 additional upstream 18.6 tests outside the unchanged 112-test
policy baseline; live arm64 Docker evidence is **29 PASS / 6 FAIL** extended
plus the known baseline `create_index` prerequisite, with failures limited to
output/plan-shape and unspecified-order fixtures and no new value bug (see
`docs/production/sql-regression-extended-results.md`).

W216 extends the same non-gating lane with a second curated batch and
`--profile {all,batch1,batch2}` selection: 5 new batches / 32 additional
upstream 18.6 tests (67 extended total, disjoint from the 112-test policy
baseline and W212), offline tests 130 passing. Live arm64 Docker evidence for
profile all: extended **53 PASS / 14 FAIL** (W212 29/6 + W216 24/8) plus
prerequisite 9 PASS / 3 FAIL (accepted baseline `create_index`/`geometry`
tie-order); new failures are plan/EXPLAIN shape, parallel/Gather carve,
hash-batching stats, or unspecified-order MERGE/rowtypes output with no new
value/error/unsupported bug (see
`docs/production/sql-regression-extended-results.md`). 39 of 233 upstream SQL
tests remain unselected at W216.

W221/W225 completed the non-gating extended lane through batch4: W221 added
20 tests (`--profile batch3`) and W225 added the final 14-test batch
(`--profile batch4`; `copy copyselect copydml copyencoding`, `copy2
largeobject`, `plpgsql`, `psql`, `event_trigger event_trigger_login`,
`publication subscription`, `numa tablespace`), for **101 selected extended
tests** total (112 baseline + 101 selected + 15 built-in harness exclusions + 5
explicit non-runnable exclusions = 233/233 upstream files, 0 unaccounted;
explicit exclusions are `collate.icu.utf8`, `collate.linux.utf8`,
`collate.windows.win1252`, `opr_sanity`, `select_views`). Offline tests now
**208 passed**. Live arm64 Docker profile all: extended **81 PASS / 20 FAIL**
plus prerequisite 14 PASS / 6 FAIL (accepted baseline `create_index`/`geometry`
tie-order); profile batch4: extended **12 PASS / 2 FAIL** (copy2 C-fixture gap
and plpgsql plan-shape) plus prerequisite 2/2 (`create_am` pass, `create_index`
tie-order), total 14 PASS / 4 FAIL. Details/hashes are in
`docs/production/sql-regression-extended-results.md` and evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w225-sql-extended-batch4/`.

- Start with the [production-readiness index](docs/production/README.md) and
  [goals/status](docs/production/GOALS.md).
- Operational runbooks: [operations](docs/runbooks/operations.md),
  [backup/restore/PITR](docs/runbooks/backup-restore-pitr.md),
  [upgrade](docs/runbooks/upgrade.md),
  [observability](docs/runbooks/observability.md), and
  [replication/failover](docs/runbooks/replication-failover.md).
- Replication plan apply health (W224): `scripts/ops/apply_replication_plan.sh`
  now supports opt-in `--wait-sync-timeout`, `--require-worker-healthy`, and
  `--max-lag-bytes` to fail closed on worker/initial-sync/lag timeouts with
  per-subscription `subscription_sync` report fields (native PG18.7 and
  pgrust 0.4 live small fixtures; 148 offline tests); see
  [upgrade runbook](docs/runbooks/upgrade.md) and
  [upgrade live results](docs/production/upgrade-live-results.md).
- Replication plan post-cutover cleanup (W233):
  `scripts/ops/cleanup_replication_plan.sh` safely cleans target plan
  subscriptions and stale publisher slots from the same redacted
  `pgrust-migration-replication-plan-v1` plan: strict parser, explicit scope +
  `--apply --confirm-cutover` destructive guard, preflight-before-mutation
  active worker/transaction/wal-sender refusal with bounded
  `--wait-timeout`, idempotent missing skips, DROP SUBSCRIPTION auto-slot
  handling/recheck, post-mutation verification, `--check`/`--dry-run`
  no-connection modes, atomic mode-0600 `--report-json`, and libpq
  env/`PGPASSFILE`/TLS support with `psql -w` and no argv/conninfo secrets
  (native PG18.7 TLS/SCRAM live small fixture + active/wrong-credential
  negatives; 134 offline tests). No automatic resync, publication/target-slot/
  WAL retention cleanup, or cutover; see
  [upgrade runbook](docs/runbooks/upgrade.md) and
  [upgrade live results](docs/production/upgrade-live-results.md) W233.
- Replication plan cleanup against pgrust 0.4 target (W240):
  live-validated `cleanup_replication_plan.sh` against a pgrust 0.4 TLS/SCRAM
  target with a native PG18.7 TLS/SCRAM publisher in a disposable
  `postgres:18 --network none` arm64 loopback container (official PG18 `psql`
  TLS client, `verify-full`, `PGPASSFILE`): pgrust catalogs and `ALTER
  SUBSCRIPTION DISABLE`/`DROP SUBSCRIPTION` auto-slot-drop compatible (no
  cleanup script change); apply synced/health + streamed row + idempotent
  rerun; cleanup check/dry-run; fail-closed no-confirm/active-sub/active-slot/
  bounded-timeout/wrong-CA/password/`sslmode=disable` negatives; simulated
  cutover -> cleanup all PASS (target subscription/publisher slots gone, rows
  retained) -> idempotent rerun; secret sweep; **136 offline tests** (2 new
  pgrust/PG18 catalog cases). Limits: single-container loopback small fixture,
  explicit `--confirm-cutover` guard, no auto resync/publication/WAL retention/
  backend termination, pgrust beta, no multi-host/DNS/production cutover/large
  scale/x86_64/hosted CI; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w240-pgrust-target-cleanup/`;
  see [upgrade live results](docs/production/upgrade-live-results.md) W240.

- AWS S3 Object Lock WORM provider adapter (W244): new
  `scripts/ops/offsite_worm_s3_provider.sh` implements the W243 provider
  contract (`put`/`stat`/`get`/`list`; single-line JSON schema
  `pgrust-offsite-worm-provider-result-v1`, provider `aws-s3-object-lock`)
  with fake `aws` fixture `scripts/ops/fixtures/fake_aws_s3api.pl` and
  `scripts/ops/test_offsite_worm_s3_provider.sh` **272 passed** host +
  container. Write-once `put` validates local SHA-256/bytes, checks
  `head-object` first (`exists` only when identical metadata/mode/adequate
  retention, otherwise fail closed no overwrite), conditionally creates with
  `--if-none-match '*'` + Object Lock mode/retain-until + checksum/metadata
  (+ optional SSE-KMS/storage class), and proves lock via post-put
  `head-object`; `stat` reports `worm_proven`; `get` verifies expected sha/
  bytes + metadata and publishes atomically to a private 0600 temp with
  no-overwrite/refusal of symlinks; `list` is bounded pagination. Config is
  mode-0600 non-symlink JSON/key=value (bash 3.2+ and Perl core JSON modules;
  official `postgres:18` has no python3/aws); credentials inherited only by
  `aws`, canary sweep clean. Live stub in disposable arm64 `postgres:18
  --network none` with a real 131104-byte OpenSSL-encrypted artifact passed
  put/idempotent/stat/get+decrypt/list+pagination and overwrite/missing-lock/
  expired/mismatch/missing-object negatives. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w244-offsite-s3-provider/`;
  see [offsite WORM S3 provider](docs/production/offsite-worm-s3-provider.md)
  and [backup runbook](docs/runbooks/backup-restore-pitr.md). **Limits: fake
  aws CLI/local store only — no real AWS S3/Object Lock/IAM/KMS validation
  (operator real-bucket drill required); no W243 manager live integration yet
  (`verify-all.sh` wires test into `script-dry-runs`); no credential provisioning/
  rotation/CRL, lifecycle/deletion/retention monitoring, multipart upload,
  retries, clock override; list does not fetch per-object head proof.**
- Scheduled local encrypted backup/WAL retention prune (W238): hardened
  `deploy/backup/pgrust-backup-prune.service` + `.timer` (weekly
  `OnCalendar=Sun *-*-* 05:15:00`, `Persistent=true`, `User=postgres`,
  `ProtectSystem=strict`, `PrivateTmp/PrivateDevices/NoNewPrivileges`,
  `RestrictAddressFamilies=AF_UNIX`, `ReadWritePaths` limited to local store
  dirs + report dir) invoke `scripts/ops/prune_backup_stores_systemd.sh`,
  which validates non-secret `PRUNE_*` env knobs
  (`PRUNE_BASEBACKUP_DIR`/`PRUNE_WAL_ARCHIVE_DIR`/`PRUNE_KEEP_LAST`/
  `PRUNE_MAX_AGE_SECONDS`/`PRUNE_WAL_SAFETY_MARGIN_SECONDS`/
  `PRUNE_PROTECT_LABEL(S)`/`PRUNE_REPORT_JSON`) and execs
  `prune_backup_stores.sh` with fixed `--apply --confirm-retention` (no
  eval/secret/env-expanded ExecStart; rejects `PRUNE_EXTRA_ARGS`/offsite/
  immutable/clock-override knobs fail closed). `PRUNE_BASEBACKUP_DIR`/
  `PRUNE_KEEP_LAST`/`PRUNE_REPORT_JSON` required; WAL dir empty = basebackup
  only. New `scripts/ops/test_prune_backup_systemd_units.sh` **206 passed**
  (host, incl. shellcheck; 202 in container without shellcheck), W236 suite
  still 121; live-fire in disposable privileged arm64 `postgres:18` real
  systemd 257 PID1 (0 failed units, container-only rapid-fire timer drop-in):
  timer-triggered unset/invalid env and immutable-offsite failures exited
  2/1 with service `failed`, timer `active/waiting`, no store mutation;
  valid timer pass pruned b1 + 4 old WAL, mode-0600 report, idempotent auto
  rerun `pruned=0`, retained verify + restore/PITR timeline 2 + secret sweep
  PASS (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w238-systemd-prune-timer/`),
  see [backup/restore/PITR](docs/runbooks/backup-restore-pitr.md) §5.1.4.
  Limits: disposable privileged container/systemd not real host/VM,
  container-only rapid-fire drop-in, local mutable stores only, no cloud
  WORM/remote transport/immutable retention/automatic key rotation, single
  arm64 fixture, no x86_64/hosted/multi-host CI.
- Local encrypted backup retention/prune (W236): new
  `scripts/ops/prune_backup_stores.sh` safely prunes local mutable
  `basebackup_crypt.sh` encrypted basebackups and `wal_archive_crypt.sh`
  encrypted WAL archives with report-only `--check`/`--dry-run` default and an
  explicit `--apply --confirm-retention` guard: strict v2/v3 manifest/schema
  checks + ciphertext SHA-256/byte verification before mutation, `--keep-last`/
  `--max-age-seconds`/`--protect-label(s)`, WAL restore-window protection from
  the oldest retained basebackup minus safety margin (default 1h; always keep
  `*.history`, newest `*.backup`, kept-segment `*.pgrc`; refuse all-WAL prune),
  quarantine-rename apply + atomic manifest rewrite + rollback/leftover fail
  closed, atomic 0600 `--report-json`, and refusal of immutable/offsite stores
  (`immutable-manifest.tsv`, 0444/read-only, `--offsite-dir`). 121 offline
  cases pass; arm64 `postgres:18 --network none` live validated real encrypted
  basebackup/WAL prune, retained verify, restore+PITR from the pruned archive,
  unchanged immutable offsite copies, tampered/offsite/WAL-only negatives, and
  secret sweep (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w236-backup-retention/`);
  see [backup/restore/PITR](docs/runbooks/backup-restore-pitr.md) §5.1.4. Limits:
  local mutable stores only, no cloud WORM/remote transport/lifecycle/timer
  firing, no MAC recomputation without key material, no logical dump pruning,
  single-host arm64 live, prior gaps unchanged.
- TLS/SCRAM migration/apply/backup validation (W228): live-validated
  `verify-full` TLS + SCRAM authentication across `logical_upgrade.sh`/
  `cutover_drill.sh`/`native_pg_migrate.sh` (native PG18.7 <-> pgrust 0.4),
  `apply_replication_plan.sh` (TLS/SCRAM target+publisher), and
  `basebackup_crypt.sh`/`pitr_encrypted_cadence.sh` (encrypted backup/WAL/PITR
  from TLS/SCRAM source, offsite immutable fallback) in a disposable
  `postgres:18 --network none` loopback container, with fail-closed wrong
  CA/password/`sslmode=disable` negatives and secret sweeps. Fixed
  `basebackup_crypt.sh` restore/verify rejecting inherited
  `PGHOST`/`PGPORT`/`PGUSER`; hardened `apply_replication_plan.sh` psql
  `-w` + target server env unset. Still single-container loopback: temporary
  migration/cutover/PITR targets remain private Unix-socket trust auth (no
  target TLS listener), pgrust-target TLS apply/outbound TLS worker and
  pgrust-source TLS encrypted backup/PITR are not separately run, and DNS/
  service switch, multi-host, production certification, large scale, x86_64,
  hosted CI, and external PKI remain open; PostgreSQL logs failed
  `CREATE SUBSCRIPTION` conninfo text under default
  `log_min_error_statement=error` (W228 evidence target log is
  password-redacted; restrict logs or use a target-owned `passfile=`
  conninfo in production); see
  [upgrade live results](docs/production/upgrade-live-results.md) W228 and
  [backup runbook](docs/runbooks/backup-restore-pitr.md) §5.1.2.
- pgrust 0.4 TLS/SCRAM follow-ups (W232): live-validated a pgrust 0.4
  TLS/SCRAM target for `apply_replication_plan.sh` with the pgrust outbound
  subscription worker connecting over TLSv1.3 + SCRAM to a native PG18.7
  TLS/SCRAM publisher (wait/health/lag synced, idempotent rerun, 6 fail-closed
  negatives), and a pgrust 0.4 TLS/SCRAM source for encrypted basebackup/WAL
  (W226 MAC manifests, 22 `.pgrc` parts) and gated experimental encrypted PITR
  (`experimental=true`, `production_supported=false`; T1/T2 with inherited TLS
  env, wrong CA/password/`sslmode=disable` and wrong-passphrase fail-closed).
  No script behavior changes (W228 fixes sufficient); offline suites 151/278/
  304; evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w232-pgrust-tls-followup/`;
  single-container loopback small fixture only, temporary targets remain
  private Unix-socket trust auth, no multi-host/DNS/service switch/cutover
  certification/large scale/x86_64/hosted CI/external PKI; passphrase-only
  AES-CBC/PBKDF2 + W226 MAC, no AEAD/KMS/cloud WORM.
- Independent MAC key + KMS MAC hook with pgrust 0.4 TLS/SCRAM and gated PITR
  (W241): live-validated pgrust 0.4 TLS/SCRAM source with encrypted WAL and
  basebackup using a random independent raw MAC key file (`--mac-key-file`/
  `--mac-key-id`, W230 v3 manifests, 22 `.pgrc` parts) plus KMS MAC-unwrap hook
  (envelope stdin + `MAC_KEY_ID`, key only stdout/private temp) through
  `basebackup_crypt.sh` backup/verify/restore and gated
  `pitr_encrypted_cadence.sh --mode pgrust --experimental-pgrust-pitr` with
  CLI and `PITR_ENCRYPTED_MAC_*` env: verify-only + T1/T2 PASS
  (`mac_key_source=independent`, `authenticated=true`, `mac_alg=hmac-sha256`,
  reports/history 0600, stopped pgrust `pg_checksums --check`, timeline 2/3s
  T1 + 4s T2 RTO, 30 final WAL entries incl. 22 `.pgrc`), 58
  fail-closed key/tamper/TLS/KMS/no-gate/wrong-passphrase negatives with no
  target publish, secret sweep clean. Offline suites 317 basebackup / 182 WAL
  / 341 cadence PASS. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w241-independent-mac-tls-pgrust/`.
  Limits: small arm64 single-container experimental gated pgrust
  (`production_supported=false`, native PG18 remains production PITR path);
  passphrase-only AES-256-CBC/PBKDF2 + W230 independent MAC/KMS hook (no
  AEAD/GCM, built-in external KMS/HSM/cloud WORM, automatic rotation);
  temporary restore target Unix-socket trust; independent-MAC verify-only does
  not decrypt (wrong passphrase fails at restore/fetch/full drill); no
  multi-host/DNS/x86_64/hosted CI/scale SLA.
- Offsite/WORM provider contract and manager (W243): added
  `docs/production/offsite-worm-provider-contract.md`,
  `scripts/ops/offsite_worm.sh`, reference local provider
  `scripts/ops/offsite_worm_local_provider.sh`, reusable fake WORM test/live
  fixture `scripts/ops/test_offsite_worm_fixture_provider.sh`, shared
  `scripts/ops/offsite_worm_lib.sh`/`offsite_worm_json.pl`, and offline
  `scripts/ops/test_offsite_worm.sh` **300 passed** host + container. The
  manager validates W203/W210/W214/W230 immutable offsite dirs and ships/
  verifies through a strict provider CLI/JSON contract (`put`/`stat`/`get`/
  `list`; mode-0600 config + credential refs/env only, no eval/argv secrets;
  write-once/idempotent/conflict; version/retention proof; append-only 0600
  journal/report; dry-run default; read-only verify; `--require-worm` rejects
  local 0444/non-WORM/expired/short proof). Local reference always reports
  `worm_proven=false` (local immutable is NOT WORM). Live disposable arm64
  `postgres:18 --network none --user postgres` generated real encrypted
  basebackup (24,606,752 B), WAL (5 objects) and logical (1,616 B) immutable
  offsites, shipped/verified them to the local reference and to a **local
  fake/stub WORM** COMPLIANCE provider, with tampered/missing/expired/short/
  false-proof/mode-none/malformed/overwrite-conflict/partial-failure negatives,
  modes 0600 and secret sweep clean
  (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w243-offsite-worm-contract/`),
  see [backup/restore/PITR](docs/runbooks/backup-restore-pitr.md) §3.4 and
  [offsite/WORM provider contract](docs/production/offsite-worm-provider-contract.md).
  Limits: contract + local reference + local fake/stub WORM only (no real
  cloud S3/Object Lock adapter/W244, owner credentials, live cloud run or
  cloud WORM certification); backup scripts still have no remote transport; no
  deletes/retention expiry/automatic re-upload rotation; prior gaps unchanged.

- KMS/HSM key rotation lifecycle for encrypted backup stores (W242): new
  `scripts/ops/backup_keyring.sh` + `scripts/ops/test_backup_keyring.sh`
  (**145 offline cases PASS**) provide a non-secret owner-only `0600`
  `pgrust-backup-keyring-v1` TSV keyring (refs-only key ids/roles/provider
  file or operator wrap/unwrap/MAC hooks/status active|retiring|retired; no
  command execution in `check`/`status`/dry-run), read-only `status`
  classification/ref/count reports, fail-closed `verify-all` over mixed key
  epochs (v2 passphrase trial, exact KMS/independent-MAC ids, existing
  basebackup/WAL/immutable-logical verifiers + read-only local logical
  verification, decrypt-to-`/dev/null` checks, atomic 0600 no-secret JSON),
  batch local logical `kms-envelope` `rekey-logical` via
  `rekey_backup_envelope.sh` (dry-run default, `--apply --confirm-rotation`,
  optional independent MAC key file/KMS hook rotation, immutable/offsite
  refused, idempotent, ciphertext/.sha256 unchanged, batch `.meta` rollback),
  and safe `retire` (refuses while refs remain or verification fails;
  `--apply --confirm-retire` atomically rewrites keyring status mode 0600
  fsync; never deletes key material/commands). Live-validated in a disposable
  arm64 `postgres:18 --network none --user postgres` container (PG18.7/OpenSSL
  3.5.10/Perl 5.40.1, no python3): real KMS-envelope logical, WAL
  `archive_command` and basebackup epoch1 (pass-1/mac-1 v3, immutable offsites)
  rotated to epoch2 (pass-2/mac-2/mac-hook-2); rekey apply/idempotent/immutable
  refusal PASS, `verify-all` **21/21** mixed artifacts PASS, retire refused
  for old refs + safe fixture PASS (key material retained), wrong/missing-key
  FAIL reports, 7 fail-closed negatives, secret sweep PASS
  (`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w242-keyring-rotation/`); see
  `docs/production/kms-hsm-key-rotation.md` and
  [backup runbook](docs/runbooks/backup-restore-pitr.md) §3.4. Limits: manual
  operator keyring/rotation (no automatic scheduler/`retire_after_utc`
  enforcement), no built-in external KMS/HSM/cloud client (operator hooks/key
  files only; keyring integrity not authenticated/HSM-backed),
  AES-256-CBC/PBKDF2 + W226/W230 HMAC-SHA256 (no AEAD/GCM), immutable/offsite
  WORM artifacts cannot be rekeyed in place (forward epoch rotation), WAL
  epoch dirs per MAC key id, no cloud WORM/remote transport/real HSM
  validation, single arm64 small container/no x86_64/hosted CI, prior gaps
  unchanged.
- Real 3-VPS multi-host HA/fencing/rejoin lab (W245): built a fresh x86_64
  pgrust artifact locally from main `2e28f540c6` (`dist`/`main_main/full`,
  `postgres` SHA-256 `826de9ed...`) and ran real multi-host pgrust over
  TLSv1.3/SCRAM on three dedicated KVM VPS (VPS1 primary + witness1, VPS2 sync
  standby + witness2, VPS3 coordinator/client + witness3; peer-restricted
  high ports 56432/56440). Observed PASS: sync replication `streaming|quorum`,
  real iptables high-port partition with coordinator SQL timeout + W1
  unavailable + W2/W3 epoch2 2/3 majority, local-only 902 committed and sync
  903 timed out rc124 with row absent, negative unreachable fence hook
  `FENCE_UNCONFIRMED` no promotion, real remote SSH process fence
  `FENCE_CONFIRMED` then `pg_promote` on VPS2 (timeline 2, acked 900/901
  preserved RPO 0, TLS/SCRAM client retry 904, 57.23 s operator-in-the-loop
  observation), epoch2 reconcile 3/3, stale epoch1 refused 3/3, NO_MAJORITY
  1/3 with W2/W3 stopped, VPS1 rebuilt via official PG18 `pg_basebackup`
  TLS/SCRAM as timeline-2 standby with new sync `ANY 1 (vps1)` and rows
  905/906 matching both nodes' checksum, offline `pg_checksums --check` 954
  files / 2882 blocks / 0 bad. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w245-vps-multihost/`.
  **Still experimental:** simplified Perl witness quorum (not Raft/Paxos/
  Byzantine consensus), remote SSH process kill fence (not STONITH/hardware/
  cloud fence), management SSH unpartitioned, small fixture, no HA soak/high-
  load/multi-region/power-loss/hosted CI; HA remains `production_supported=false`.
- Real 3-node etcd HA coordination lab (W249): installed official etcd
  v3.5.37 (`etcd-v3.5.37-linux-amd64.tar.gz` SHA-256 `0efac60d...` verified
  against release `SHA256SUMS`) on VPS1/VPS2/VPS3 as unprivileged
  `pgrustlab`, with TLS/mTLS CA + per-node server/peer certs (SANs
  localhost/127.0.0.1 + all three VPS public IPs), `client-cert-auth` and
  `peer-client-cert-auth`, auth/RBAC (`root`, `pgrust` role `pgrust-ha` rw
  prefix `/pgrust/`, no-password CN user `pgrust-controller`), random
  passwords stored only remote `/opt/pgrust-lab/etcd/secrets/*.pw` mode 0600,
  and firewall rules restricting 2379/2380 to the three peer IPs (VPS1/VPS2
  iptables `PGRUST_ETCD_GUARD`; VPS3 ufw six peer allows; non-peer probes
  dropped; SSH 22 unaffected). Validated from VPS3: JSON gateway **24/24
  PASS** (token auth, put/range, txn CAS create/mod revision success/failure,
  lease grant/keepalive/expiry deletion/revoke, watch PUT events, outside
  `/pgrust/` and `/pgrust2/` denied, no-token/wrong-password/no-cert/
  non-empty-CN negatives, root admin); documented etcd v3.5.37 auth+mTLS
  gateway behavior (empty-CN `gateway-client.crt` + token required;
  server cert needs `serverAuth,clientAuth` EKU; default simple tokens TTL
  300 s need re-auth on 401). gRPC/etcdctl auth matrix + TLSv1.3 client/peer
  verification PASS. Quorum test: stopped only VPS3 etcd process (SSH stayed
  up) -> VPS1+VPS2 2/3 quorum accepted linearizable write/read and lease
  grant/put/keepalive/revoke; stopped endpoint refused; restarted VPS3
  caught up and 3/3 healthy. Helpers
  `scripts/ha/etcd_lab_setup.sh`, `scripts/ha/etcd_lab_validate.sh`; doc
  `docs/production/etcd-ha-lab.md`; remote README
  `/opt/pgrust-lab/etcd/README.lab.md`; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w249-etcd-lab/`. Cluster left
  running for pgrust HA live integration; test keys deleted (`/pgrust/`
  empty). **Caveats:** lab-only/no systemd persistence (VPS1/2 iptables
  runtime-only; VPS3 ufw rules persist until cleanup), only one-node stop
  tested (no 2-node no-quorum/firewall-partition test), simple unsigned
  tokens/no JWT, no cert rotation/CRL/HSM/KMS, no multi-region/24 h soak;
  supervisor/pgrust integration with this cluster not yet run.
- Live pgrust HA lease gate + etcd supervisor integration (W250): fresh
  x86_64 artifact from `main = 770d52d88d` (`postgres` SHA-256 `08a2f2ad...`,
  `pgrust-ha` `4272101f...`) on VPS1/VPS2 against the W249 3-node etcd cluster
  (VPS4 soak untouched): bootstrap term 1 epoch 1 promote timeline 2 row 902;
  standby join via PG18 `pg_basebackup` TLS/SCRAM; `SIGKILL` vps2 supervisor ->
  local W247 lease gate rejected stale writes at +5.79 s
  (`FATAL: the database system is fenced`, no stale writes), vps1 acquired
  term 2 (+6.60 s), ssh-pkill fence confirmed (+8.30 s), aux promote timeline 3
  (+8.83 s), etcd term=2 leader vps1 last_leader vps2 term1, row 903 preserved
  with rows 900–903 intact (RPO 0); vps2 rebuild/rejoin as standby observed
  term 2 leader vps1, read 4 rows, write rejected read-only, negative
  `POST /v1/promote expected_term=2` returned 409 `term_mismatch`. Doc
  `docs/production/etcd-ha-live.md`; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w250-ha-etcd-live/`; **not
  production_supported**: lab SSH pkill fence (not STONITH/cloud/hardware
  watchdog), shared 3-VPS placement/no separate witness, no partition/clock
  skew/2-node etcd loss, no fence-failure live run, no systemd/reboot/cert
  rotation/CRL/HA soak/hosted CI.
- Live HA fault injection on real 3-node etcd (W254, 2026-12-29/30): ran the
  W247/W248 pgrust HA stack with W252 hardened SSH fencing adapter against a
  fresh real 3-node etcd v3.5.37 cluster. etcd quorum loss (2/3 members
  stopped): primary supervisor lost leadership and fenced locally, aux fenced,
  writes `FATAL: the database system is fenced`, standby failed closed
  `etcd_unavailable` with no promotion; quorum restore reacquired term+1.
  Firewall-blocked SSH fence negative first exposed a real safety bug (acquire
  transaction wrote `last_leader=self`; a ~13 s fence outlived the 8 s lease
  TTL, restore CAS failed and the next higher term skipped remote fencing);
  fixed so `last_leader` is CAS-updated only after confirmed fencing and
  lease/term/aux verification, with a lease-expiry-during-fence regression
  test; fixed rerun kept terms 2–8 `FENCE_UNCONFIRMED` on the real old leader
  and never promoted, then term 9 confirmed fence/promoted timeline 3 with
  sync-acked rows preserved (RPO 0 small fixture). Isolating the primary from
  etcd only made the old primary self-fence at +5.18 s while the standby took
  term 10 timeline 4 with confirmed fence and row 923 (rows 900–923 intact).
  Doc `docs/production/ha-fault-injection-live.md`; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w254-ha-fault-injection/`.
  **Not production_supported:** lab SSH process fence (not BMC/IPMI/Redfish/
  cloud STONITH), shared 3-VPS placement, no hardware watchdog/power-loss/
  disk-loss/restore/cert rotation/CRL/clock-skew/HA load soak/hosted CI.
- Real macOS hardware power-loss HA lab (W255, 2026-12-30): Apple Mac mini
  (M4/16 GB, macOS 27.2.1, no battery) ran native macOS pgrust primary with a
  sync standby on a MacBook Pro controller plus three arm64 etcd v3.5.37
  Docker containers and a lab-only operator-confirmed manual fence marker (no
  smart plug). A real unplug/power-button cut while syncing acked seq 2..1091
  failed over: controller acquired term 24, fence confirmed, promoted timeline
  3; rows 1..1107 intact (missing 0), sync-acked RPO 0; etcd term 24. Reboot
  recovery passed offline `pg_checksums --check` 955 files/2844 blocks/0 bad
  and old data held 1091 rows. The drill exposed a real stale-lease restart
  safety bug (pre-fix binary trusted an old lease file for ~30 s after reboot,
  accepting a read and rolled-back write probe while another primary existed);
  fixed the W247 tracker to enforce `updated_unix_ms` wall-clock freshness and
  wall deadlines (unit test added, instaux 26 passed); fixed binary immediately
  fenced on the same stale lease and rejected read/write. Old Mac mini was
  rebuilt via `pg_basebackup` timeline 3 as standby, rejected writes, negative
  promote returned 409 `term_mismatch`. Doc
  `docs/production/ha-macos-powerloss-live.md`; evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w255-macos-powerloss/`.
  **Not production_supported:** one manual power-cut cycle only, no
  smart plug/PDU/BMC/STONITH or hardware watchdog (operator-attested marker),
  macOS/APFS not Linux production FS, debug build + manually patched OpenSSL
  dylibs, all etcd containers on one host, no stress/soak/audit/hosted CI.
- HA data-plane/supervisor hardening (W256): publishes monotonic + wall
  lease deadlines into the connection/statement/commit/prepare data-plane gate
  (clock jump/frozen monotonic clock covered before next aux tick); parser
  bounds (`lease_ttl_ms <= 3_600_000`, `updated_unix_ms >= 0`); stale primary
  lease reports parsed term/epoch in fence reason while standby `remaining=0`
  keeps term null; new stale-lease startup e2e; `pgrust-ha check` flags
  fencing timeout potentially outliving lease TTL; pre-`record_last_leader`
  failure paths skip redundant restore CAS. Tests: instaux lib 26, init_small
  lib 22, ha_supervisor 28 integration, instaux e2e 14/14; code/e2e only, no
  new hardware test; long-fence runtime keepalive still open;
  `production_supported=false`.
- HA observability (W257): instance aux exposes the leader-lease snapshot via
  `/v1/status` `ext.ha_lease_*` and native `/metrics`
  `pgrust_instance_aux_ha_lease_*` (7 optional gauges, emitted only when
  `pgrust.ha_lease_file` is configured) plus the Python aux bridge; new alerts
  `PgrustHALeaseInvalid` (valid=0 for 1m) and `PgrustHALeaseExpiring`
  (remaining_ms<2000 for 30s) bring the rule set to 41; dashboard row/panels
  65-67 (67 panels, 112 targets, 36 native aux contract). Tests: instaux lib
  27, monitoring unittest 17, dashboard validator/self-test,
  `test_observability_live_drill.sh` 13, promtool 3.17.0 check/test rules
  SUCCESS; fixture/static only, no new live scrape/drill/hardware; supervisor/
  etcd metrics and long-fence keepalive still open; `production_supported=false`.
- HA acquisition lease keepalive + pre-`leader_ready` re-verify (W258):
  `pgrust-ha` runs an acquisition-scoped background thread (own `EtcdClient`,
  candidate-only `/v3/lease/keepalive`) across blocking external fencing, aux
  status/unfence, `POST /v1/promote`, and promotion poll wait; it never writes
  lease state/etcd keys or calls aux, and is stopped/joined before failure
  cleanup, final `leader_ready`, and shutdown (RAII Drop fallback). After
  stopping it, a final synchronous keepalive (TTL > 0) and linearizable
  leader/term ownership check must pass before writing final primary lease
  state/`leader_ready`; loss fails closed (`lease_lost_before_leader_ready`/
  `leader_key_lost_before_leader_ready`/etc) with local fence, standby state,
  and lease revoke. Tests: ha_supervisor 33 integration (**leadership 16**,
  five new W258 regressions), fmt/clippy `-D warnings`/doc-paths/script-lint/
  workspace-deps/security-ratchet clean; offline fake-etcd/mock-aux only, no
  new live slow-fence/promote/etcd-partition/hardware run; steady-state leader
  keepalive, supervisor/etcd metrics, `pgrust-ha status` still open;
  `production_supported=false`.
- Clean 24 h 3,000-idle Linux x86_64 VPS soak (W246, 2026-12-30): fresh
  local `dist`/`main_main/full` artifact from `2e28f540c6` (`postgres` SHA-256
  `826de9ed...`), Ubuntu 24.04.3 VPS (2 vCPU, ~3.8 GiB RAM, unprivileged
  `pgrustlab`), fresh data-checksum `initdb`, default `soak_long.sh` workload
  (3,000 idle / 0 active, 10×30s ramp, 24h hold, 30s samples, 300s checkpoints,
  thresholds unchanged). **PASS** all 7 checks: 2,892 samples / 86,676 s,
  cadence `max_gap_s=31.0` / `missed_intervals=0`, 289 checkpoints, server
  alive with 0 errors/timeouts/cancels/sampler/server errors, RSS baseline
  387.121 / peak 3,154.344 / steady 2,566.438 / end 2,187.988 MB, **0.7264
  MB/conn** (peak-delta 0.9224, limit 1.0), slope **−3.428 MB/h** (R² 0.0860),
  clean shutdown; local `soak_report.py` re-analysis matches `summary.json`.
  Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w246-vps-clean-soak/`,
  details `docs/production/soak-linux-results.md`; temporary VPS4 data/key
  cleaned. **Limits:** single 24h idle/loopback run, not 72h G3/5k/active/
  OLTP/multi-run/native-PG18/hosted CI/signed release.
- Release tarball operator payload (W260): `scripts/release/build_release.sh`
  now stages `scripts/ops/`, `deploy/`, and `docs/runbooks/` with deterministic
  modes (0755 dirs/executables, 0644 other files), fails closed on payload
  symlinks or missing required preflight/systemd/backup/runbook files, and
  records `payload_dirs` plus the extended layout in `BUILD_INFO.json`.
  `smoke_release_tarball.sh` and both inline `release.yml` smoke steps check
  the payload/key files, checksum entries, official PG18 tool absence, and
  run the packaged `single_node_preflight.sh --help` plus a missing-tree
  `--json` check whose default `deploy_dir` resolves the unpacked tarball's
  `deploy/`; `assemble_release_assets.sh`, container fixtures, workflow
  preflight, and tests were updated; new `scripts/release/test_build_release.sh`
  **87 passed / 0 failed** offline fixture cases wired into
  `verify-all.sh --lane script-dry-runs`. W260's own verification was offline
  fixture packaging.
- Real W260-layout tarball rebuild + packaged smoke (W261, macOS arm64 only):
  on clean `32d7a0a702` built all six binaries natively with `dist`
  `main_main/full` (`cargo build --profile dist --locked --offline --target
  aarch64-apple-darwin ... --features main_main/full`, `PGRUST_BUILD_ID=32d7a0a`,
  6m 46s / `real 406.52 s`, static RE2 prefix + local `pkg-config` shim,
  target dir seeded from W166 cache so not cold), packaged twice with
  `scripts/release/build_release.sh` (`dirty: false`) into a byte-identical
  `pgrust-0.4-beta-macos-arm64.tar.gz` (**35,358,482 B**, SHA-256
  `b21b44effc6c5dcead761f4ea8672defc6ae4dc374ffd8086edd36f33f8c8e94`) with
  1,012 verified `SHA256SUMS` entries, 124 operator payload files, and no
  official PG18 tools; packaged `smoke_release_tarball.sh` passed (`SMOKE_OK`,
  fresh `initdb` + live SQL/columnar + `pg_controldata`/`pg_checksums`/
  `pg_waldump`); extracted `scripts/ops/single_node_preflight.sh` against
  host PG 18.7 tools passed default `deploy` resolution (22 PASS / 2 WARN /
  0 FAIL). Details: `docs/release/release-artifact-validation.md` §13.
- Real W260-layout tarball rebuild + packaged smoke (W262, Linux):
  from clean `cacf4547c7` in digest-pinned Debian 12 builders with
  `--network none` and isolated caches (target seeded from W157/W160, so not
  cold), rebuilt `linux-aarch64` (native container, `real 552.84 s`) and
  `linux-x86_64` (`linux/amd64` emulation, `real 803.84 s`) all six ELF64
  binaries with max `GLIBC_2.34`, packaged byte-identical `dirty: false`
  tarballs: `pgrust-0.4-beta-linux-aarch64.tar.gz` **36,739,563 B** (SHA-256
  `24cb35ca7f46d4b63ef4684fa054bba3547f255689d256000da1ce0e0b19c131`) and
  `pgrust-0.4-beta-linux-x86_64.tar.gz` **39,590,690 B** (SHA-256
  `4ceead49ded71b13d98e1a1081b95a981ab0e4fb36b4f0aa5cc74bb2f480048b`).
  Fresh source SBOM (`cargo-cyclonedx 0.5.10`, 1,046 components) and
  `assemble_release_assets.sh` + `--verify-only` passed. Packaged
  `smoke_release_tarball.sh` passed (`SMOKE_OK`) in official `postgres`
  containers (`--user postgres`, `--network none`) and root→`runuser`
  mode; extracted preflight against real official PG18.7 tools at
  `/usr/lib/postgresql/18/bin` exited 0 with 22 PASS / 2 WARN / 0 FAIL (all 9
  official tool checks PASS). Details:
  `docs/release/release-artifact-validation.md` §14.
  **Limits (W261/W262):** local runs on an arm64 host (W262 x86_64 emulated),
  target caches seeded; macOS binaries linker ad-hoc signed (not Developer ID
  / notarized); no upload/tag/release/hosted run; prior W57/W157/W160/W166
  tarballs predate W260; official PostgreSQL 18 tools, `docs/production/`,
  and repo-only trees still are not packaged; pgrust remains `v0.4-beta` and
  not production recommended.
- Packaged operator-payload standalone audit (W263): extracted the W262
  `linux-aarch64` tarball and audited the W260 payload in a `--network none`
  Debian 12 builder as non-root. Fixed minimal standalone blockers without
  changing payload counts (still 124 files: 74 `scripts/ops` + 43 `deploy` + 7
  `docs/runbooks`): `preflight_upgrade.sh` no-hint share fallback now checks
  packaged `<root>/bin/share` before repo share (new `share-fallback` case);
  `test_wal_archive_crypt.sh` uses a `mawk`-compatible 64-hex check (182/0);
  `deploy/ha/pgrust-ha.service` `Documentation=` references only the packaged
  runbook; repo-only Python contract tests (`test_memory_views.py`,
  `test_monitoring_dashboards.py`, one `deploy/monitoring/tests/test_dashboards.py`
  case) emit explicit SKIP (exit 77/`skipTest`) in a packaged layout while
  repo checkouts keep full checks; `live_observability_drill.sh` requires
  `--artifact-dir`/`PGRUST_ARTIFACT_DIR` for `--check`/`run`. Re-verification:
  29/29 packaged shell test suites PASS (`test_single_node_preflight.sh`
  238/0, `test_observability_live_drill.sh` 13/0), packaged Python SKIP
  semantics + `--self-test` 10/0 + monitoring unittest `OK (skipped=1)`;
  `scripts/release/test_build_release.sh` extended **87→93 passed / 0 failed**
  with packaged standalone assertions. Details:
  `docs/release/release-artifact-validation.md` §15. **Limits:** no tarball
  rebuild (W261/W262 artifacts retain pre-W263 payload), no upload/tag/hosted
  run or signing; official PG18 tools, `docs/production/`,
  `scripts/replication/`, `scripts/ci/`, `crates/` still unpackaged and some
  helpers remain repo-only.
- Rebuilt operator-payload tarballs + standalone audit helper (W264): added
  repo-only `scripts/release/check_packaged_payload.sh` (layout, in-tarball
  checksums, payload counts, HA unit docs, relative links in
  `docs/runbooks`/`deploy`, all 29 packaged `scripts/ops/test_*.sh` suites,
  Python repo-only SKIP semantics; `--skip-shell-suites` optional) with
  `test_check_packaged_payload.sh` 6/0 and `test_build_release.sh` **94/0**;
  neutralized repo-only links in packaged runbooks; and rebuilt all three
  tarballs from clean `755441d3c7` (`dirty: false`, byte-identical reruns):
  `pgrust-0.4-beta-macos-arm64.tar.gz` **35,361,001 B** (SHA-256
  `9630049794d1bfc094eab7e15ee452b9bf9f04f8ccfecbdd762d79611b48668d`),
  `pgrust-0.4-beta-linux-aarch64.tar.gz` **36,740,222 B** (SHA-256
  `46c968b9873dfc7a6fb9e48febe4d5498c7d91b52bb01482d142bac5e8dc2ac0`),
  `pgrust-0.4-beta-linux-x86_64.tar.gz` **39,596,524 B** (SHA-256
  `272aae36809d89626528de43dcdb24b95c01f229ac1086dd0532084cee344788`).
  Fresh source SBOM (`cargo-cyclonedx 0.5.10`, 1,046 components) and Linux
  `assemble_release_assets.sh`/`--verify-only` passed; packaged smoke
  `SMOKE_OK` and extracted preflight 22 PASS / 2 WARN / 0 FAIL on all three;
  new audit helper passed full Linux aarch64 **41/0** and x86_64
  **41 passed / 0 failed** (emulated), macOS static **12/0**. Details:
  `docs/release/release-artifact-validation.md` §16. **Limits (W264):**
  local host/Docker evidence (x86_64 emulated, seeded target caches, macOS
  linker ad-hoc only), no upload/tag/release/signing/notarization/provenance/
  hosted run; official PG18 tools, `docs/production/`, and repo-only trees
  remain unpackaged; preflight/smoke/audit do not prove production readiness;
  pgrust remains `v0.4-beta`, `production_supported=false`.
- Online single-node preflight + real systemd PID1 single-node live drill
  (W265): `scripts/ops/single_node_preflight.sh` adds opt-in `--online`
  (one read-only `SELECT` batch via official PG18 `psql`, nine `online.*`
  checks: version banner, server_version 18.6/180006, UTF8 + zero non-UTF8
  databases, checksums on, not in recovery, `io_method=sync`,
  `max_stack_depth=60000`, HA lease unset; no password on argv or credential
  output) and corrects the `data_dir.pg_version` expectation to the major
  marker `18` (`pg_compat_version=18.6` is in `PGRUST_FORMAT`; W259 wrongly
  expected `18.6`); `test_single_node_preflight.sh` **317 passed / 0 failed**.
  New repo-only `scripts/ci/single_node_systemd_drill.sh` (+
  `test_single_node_systemd_drill.sh` **74 passed / 0 failed**, wired into
  `verify-all.sh --lane script-dry-runs`) installs a tarball under
  `/opt/pgrust` in a root Linux systemd-PID1 container/VM, runs `initdb`,
  installs the service/env, runs offline strict + online preflight, creates
  heap + pgrcolumnar tables, takes official PG18 `backup_logical.sh
  --encrypt none` + `restore_drill.sh --mode local`, and measures systemd
  SIGHUP reload, `kill -9` crash-restart RTO, and stop/start RTO before
  `pg_checksums --check`, writing a JSON report. Local disposable privileged
  arm64 Debian 13 container (systemd 257.13, `--network none`, official
  PG18.7) with the W264 Linux aarch64 tarball (`build 755441d`, pre-W265
  payload) plus a W265 preflight overlay: **18 PASS / 0 FAIL** (offline
  preflight strict 37/0/0, online 45 PASS/1 expected WARN/0 FAIL with 9/9
  online checks, start 222 ms, backup 6,179 B/139 ms, native PG18 restore
  `RESTORE_DRILL_OK` 3,871 ms, crash restart 5,709 ms `NRestarts=1`,
  stop/start 39 ms + 224 ms, `pg_checksums` 0 bad). Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w265-single-node-live/`,
  details `docs/production/single-node-support-matrix.md` §3. **Limits
  (W265):** one local privileged arm64 container run (not real host/VM,
  x86_64, or hosted CI); the W264 tarball is a pre-W265 payload and W265
  preflight was supplied via `--preflight-script` overlay (W264 tarballs do
  not contain W265 changes); restore is native PG18 logical restore only
  (not pgrust; no PITR/WAL archive/encryption/offsite); small fixture, no
  power-loss/fsync, workload/soak, HA/fencing, signing, audit, or production
  readiness; `v0.4-beta`, `production_supported=false`, G0/G1/G2/G4 open.
- Rebuilt release tarballs with the W265 payload + overlay-free systemd
  single-node drill (W266): rebuilt all three platform tarballs from clean
  commit `ebf0b68864` (`dirty: false`, `PGRUST_BUILD_ID=ebf0b68`,
  `source_date_epoch=1798786486`, isolated `CARGO_HOME`, no host `~/.cargo`;
  seeded target caches): macOS arm64 35,367,295 B SHA-256
  `b01583251b1422fb9b79e0707d2d300e68cc7af431d3995c450afc7274499df1`,
  Linux aarch64 36,748,607 B SHA-256
  `bbe24693be5219b2736ff8f585992b21cd1bddaa0f26c21399abac2e16cea2d6`,
  Linux x86_64 39,598,129 B SHA-256
  `1cec903c4db7219e7d548fad24d6cdf189e5493479074d12f89b2a621de8cd65`
  (all: 1,056 members, 124 payload files = 74/43/7, 1,012 in-tarball
  `SHA256SUMS`, 0 official PG18 tools; `SMOKE_OK` on all three; extracted
  preflight 22 PASS / 2 WARN / 0 FAIL; Linux payload audit **41 passed / 0
  failed** on both Linux builds incl. the 317-case packaged
  `test_single_node_preflight.sh`, macOS static **12 passed / 0 failed**;
  W265 payload files verified blob-identical to build commit in every
  tarball). Repo-only `scripts/ci/single_node_systemd_drill.sh` then reran
  in a disposable privileged arm64 Debian 13 container (`--network none`,
  systemd 257.13, official PG18.7) against the W266 Linux aarch64 tarball
  with **no `--preflight-script`** (`preflight_script_overlay: ""`,
  `preflight=bundled`): **18 PASS / 0 FAIL**, offline preflight strict
  37/0/0, online 45 PASS / 1 expected WARN / 0 FAIL (9/9 online checks),
  start 221 ms, backup 6,179 B/180 ms, native PG18 restore
  `RESTORE_DRILL_OK` 3,289 ms, crash restart 5,671 ms `NRestarts=1`,
  stop/start 117 ms + 228 ms, `pg_checksums` 0 bad; bundled preflight SHA
  matched repo and bundled 317-case suite ran **317 passed / 0 failed** as
  `postgres`. Evidence
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w266-rebuild-payload/` and
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w266-single-node-live/`,
  details `docs/release/release-artifact-validation.md` §18. **Limits
  (W266):** local host/Docker evidence only (x86_64 emulated, seeded target
  caches, macOS linker ad-hoc only); no upload/tag/release/registry/signing/
  notarization/provenance/hosted run; official PG18 tools and repo-only
  trees remain unpackaged; the drill is one local container small fixture
  (not real host/VM, power-loss/fsync, workload/soak, HA/fencing, or
  production proof) and restore is native PG18 logical restore only;
  `v0.4-beta`, `production_supported=false`, G0/G1/G2/G4 open.
- Extension boundary and cutover drill (W205/W211):
  [extension support boundary](docs/production/extension-support-boundary.md),
  `scripts/ops/cutover_drill.sh` (experimental small-scale cutover drill,
  `production_supported=false`; W211 adds pgrust->native live validation with
  `--convert-columnar-to-heap`, pgrust-target plan apply live validation, and
  extension preflight `extensions_preflight_missing` refusal counter), and live
  results in [upgrade-live-results](docs/production/upgrade-live-results.md).
  Both cutover directions are locally live on arm64 Docker small fixtures;
  large scale, TLS/DNS, production certification, x86_64 and hosted CI remain
  open.
- Security: [SECURITY.md](SECURITY.md),
  [threat model](docs/security/threat-model.md), and
  [hardening guide](docs/security/hardening.md).

Keep native PostgreSQL 18 as the source of truth for data you can't afford
to lose until those gates are verified and closed.

## Performance

Measured on `c8g.4xlarge` (AWS Graviton4), pgrust with pgrcolumnar, its
builtin columnar layout, runs ClickBench's analytical queries up to 1,600x
faster than PostgreSQL (per query, cold runs, against PostgreSQL's published
results on the same instance type).

For a code-level walkthrough of one part of that speedup, read
[how batching, operator fusion, and SIMD speed up the query engine](https://malisper.me/how-we-made-postgres-hundreds-of-times-faster-the-query-engine/).

## Writing

- [How AI Changes the Economics of JIT Compilers](https://malisper.me/how-ai-changes-the-economics-of-jit-compilers/):
  building a copy-and-patch ARM64 JIT in Rust.
- [pgrust: Rebuilding Postgres in Rust with AI](https://malisper.me/pgrust-rebuilding-postgres-in-rust-with-ai/):
  why we started the project.

## Testing

The most common question we get about pgrust is: how can anyone trust it?
Passing a test suite doesn't mean our code is correct.
Getting to the point where people can trust pgrust is our number one priority
today.

To achieve that goal, we're taking several different approaches:

1. Of the 3,400 user facing Postgres functions, we've formally verified
   that 1,397 have identical behavior in pgrust with
   [Kani](https://github.com/model-checking/kani); 466 more are tested
   against Postgres. The ledger is
   [`proofs/USER_FACING_FUNCTIONS.tsv`](proofs/USER_FACING_FUNCTIONS.tsv).
2. We're engaging with [Antithesis](https://antithesis.com) to do simulation
   testing of pgrust to battle test pgrust.
3. We're doing aggressive differential fuzz testing to ensure pgrust's
   behavior is identical to Postgres's.

## Unsafe Code

pgrust uses unsafe code, but only for the specific things that need it.
Postgres represents every internal value as a Datum, an untyped 8 byte
value, and Rust has no safe equivalent, so the code that packs and unpacks
internal values is unsafe. The same goes for the places where pgrust must
match Postgres' memory layouts byte for byte.

If there are particular unsafes that are not necessary and removing them
would not have an impact on performance, let us know, as we would love to
remove more unsafes.

## Building from source

You need the Rust toolchain (any [rustup](https://rustup.rs) install works;
`rust-toolchain.toml` pins the build to Rust 1.96.0 and rustup fetches it
automatically) and the RE2 regex library:

- Debian/Ubuntu: `sudo apt-get install -y build-essential pkg-config libre2-dev`
- macOS: `brew install re2 pkg-config`

```bash
cargo build --release --locked -p main_main -p initdb --features main_main/full
```

`main_main/full` is the shipped feature set: the East-Asian encoding conversions (`cjk-encodings`), the `pgcrypto`
extension, the Snappy and Brotli Parquet codecs (`parquet-codecs`), every Snowball stemmer language
(`snowball-languages`), 46 other contrib extensions (`contrib`: hstore, ltree, postgres_fdw, pg_trgm, amcheck,
pageinspect, ...) and the pool allocator (`pagepool-global`). A plain `cargo build -p main_main` skips the first
five so development builds compile less (the Snowball stemmers alone are about 218k lines): the server then answers
`CREATE EXTENSION pgcrypto` and the CJK conversions as a C install without those modules, a Parquet page that uses
Snappy or Brotli is refused with an error, and text search dictionaries only have the English stemmer
(`no Snowball stemmer available for language "..."` for the rest). Add `--features main_main/pgcrypto`,
`main_main/cjk-encodings`, `main_main/parquet-codecs`, `main_main/snowball-languages` or `main_main/contrib` to turn
one back on; a single contrib extension is `--features seams_init/hstore` (the names are in `seams_init/Cargo.toml`). To keep
only some stemmers, depend on `dict_snowball` with `default-features = false` and its `lang-<name>` features.

`main_main/native-code` (on by default, so `full` and plain builds have it) is the TPDE machine-code compiler of the
query executor (about 50k lines): `--no-default-features --features pagepool-global` leaves it out. That build compiles
every program through tier 0's interpreter instead and fails a statement the interpreter refuses (`gravity_tpde: mapping
refused on this platform`), so it is for platforms or checks that give up native code on purpose, not for general use.

`select version()` names the build: a build in a git checkout prints its short
commit (`PostgreSQL 18.6 (pgrust 0.4-beta, build 1a2b3c4) on ...`); set
`PGRUST_BUILD_ID` at build time to choose the id, or build outside git for none.
`postgres --version` prints `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`;
`postgres -V` prints `postgres (PostgreSQL) 18.6`, the line PostgreSQL's own
`pg_ctl`, `initdb` and `pg_upgrade` check.

The server binary lands at `target/release/postgres`, pgrust's `initdb` beside
it, and the share tree it needs (`postgres.bki`, the setup SQL, `timezone`,
`timezonesets`, tsearch data, extension files) is staged at `target/release/share/`. No C
PostgreSQL is involved in creating or running a cluster:

```bash
target/release/initdb -D /tmp/pgrust-data --no-locale --encoding UTF8 -U postgres
ulimit -s 65520
RUST_MIN_STACK=33554432 target/release/postgres -D /tmp/pgrust-data \
  -k /tmp -p 5432 -c listen_addresses= -c io_method=sync -c max_stack_depth=60000
```

The time zone database is PostgreSQL 18.6's own compiled tzdata, read from
`share/timezone` beside the binary (never the host `zoneinfo`, like C built
without `--with-system-tzdata`). To use the system zoneinfo instead, build with
`PGRUST_SYSTEM_TZDATA=/usr/share/zoneinfo` (C's `--with-system-tzdata`);
`PGRUST_TZDIR` and `PGRUST_PGSHAREDIR` remain runtime overrides, not
requirements. A data directory made
by stock PostgreSQL 18 `initdb` still works too (same on-disk format).
Release builds refuse to compile without RE2 on purpose: a
build with only the fallback regex engine is drastically slower on regex
heavy workloads. The binaries we publish additionally use `--profile dist`,
which turns on fat LTO; it produces a faster binary but takes much longer to
compile.

## What's new in v0.4-beta

- **Gravity, a new query engine.** Gravity runs every query and every kind
  of statement (DML with ON CONFLICT and RETURNING, triggers, row locks,
  cursors, PL/pgSQL and SPI, COPY) with PostgreSQL's semantics, on columnar
  tables and on the ordinary row store alike. It replaces our previous
  engine and runs analytical queries as much as 3x faster than ClickHouse. Its JIT
  was rewritten around a new low-level IR: it compiles each plan to AArch64
  or x86-64 machine code, and to WebAssembly in the browser build, or
  interprets it when compiling would not pay off.
- **pgrcolumnar grows up.** `pgrcolumnar` stores compressed, immutable parts
  with zone maps, delete vectors and background compaction. Reads see
  PostgreSQL MVCC snapshots, and writes are transactional: they roll back
  with the transaction. Small inserts land in a row-store front that is
  folded into columnar parts in the background, and UPDATE and DELETE mark
  rows in delete vectors instead of rewriting parts (MERGE and ON CONFLICT
  DO NOTHING are supported on columnar tables; ON CONFLICT DO UPDATE needs
  a unique arbiter index, which columnar tables do not have yet). Columnar tables take
  non-unique B-tree, hash, GiST, SP-GiST and GIN indexes, are written to
  WAL, so they survive crashes and replicate to standbys, and support row
  locks and a `sorted_by` table option.
- **One memory budget** covers the buffer pool, the columnar caches and
  running queries. Near the memory limit pgrust cancels the statement holding
  the most memory instead of letting the OS kill the server.
- **jsonb statistics.** `ANALYZE` collects statistics on the keys and values
  inside `jsonb` columns, and the planner uses them for `->`, `->>`, `#>`,
  `#>>` and `?`, `?|`, `?&`, so it estimates jsonb filters instead of
  guessing. On by default (`pgrust.jsonb_path_stats`).
- **The condition cache.** Filter results on columnar tables are reused
  across statements over the same immutable data. `full` is the default
  (also spelled `on`) and stores match counts too. `rows` keeps row
  selections and per-dictionary-code filter tables without counts;
  `granule` keeps only empty-granule verdicts; `off` disables predicate
  reuse. `pgrust.dict_filter_cache` and `pgrust.zone_store` turn off the
  per-dictionary-code filter tables and the zone-map result store on their
  own. Sizing feedback, data caches, and startup prewarm have separate
  controls.
- **pgrust's own `initdb`**, and `pg_cron` 1.6 is included.
- **Upgrading:** columnar tables from v0.3 must be dumped and restored. UTF8 is
  the only server encoding.

v0.4-beta is a beta: it shows what is coming in v0.4 while we finish
stabilizing the rest.

## Developing in the open

Up to v0.3 we developed pgrust privately and published it in large monthly
releases. Starting with v0.4-beta, development happens in this repository:
features, optimizations and bug fixes are pushed here as soon as they are
ready, instead of being held back for the next release.

## Implementation

**Executor**

- Gravity, a vectorized, push-based executor that compiles plans to machine
  code (AArch64 and x86-64) with a JIT that emits code directly.

**Parallelism**

- Threads instead of processes, for both connections and parallel query.
- A query scheduler, new to Postgres. Queries get a priority, and
  long-running queries have theirs lowered, so heavy queries interfere less
  with fast ones.
- Parallel query rebuilt around work stealing: idle threads are assigned
  dynamically to speed up queries already in flight.

**Storage**

- `pgrcolumnar`, a column-oriented format with dictionary encoding and
  several other compression schemes, WAL-logged.
- Pipelined `fsync`. A worker releases its locks after calling `fsync` but
  before it completes. This is safe because the query is not acknowledged,
  and none of its effects are observable, until the `fsync` finishes.

**Other**

- The automatic memory manager. Near the machine's memory limit, pgrust
  cancels the statement holding the most memory, so that one query dies and
  the server itself can keep running.

## Roadmap

Next we're working on testing and battle testing pgrust and making it so
people can trust pgrust with their data.

Beyond that we want to add:

- Instant forking
- Autoscaling including scale to zero
- Planner support for JSON
- Undo log support for a no-vacuum design
- Adaptive planner to prevent bad plans
- A mini version of pgrust designed for testing and being embedded

## Contributing

We are not actively accepting pull requests right now. If you want to help
out with the project, reach out on [Discord](https://discord.gg/FZZ4dbdvwU).

Please do still open an issue if something breaks, if setup is confusing, or
if there is a Postgres behavior you want matched.

## License

pgrust is licensed under [AGPL-3.0](LICENSE). Portions derived from
PostgreSQL remain under the PostgreSQL License. The JIT's code generator
(`crates/tpde/`) is ported from TPDE (Apache-2.0 WITH LLVM-exception) and
Fadec and Disarm (BSD-3-Clause). See [`NOTICE`](NOTICE).

Acknowledgements: the research and other systems whose ideas pgrust uses are
credited in [`ACKNOWLEDGEMENTS.md`](ACKNOWLEDGEMENTS.md).

## Contact

- Discord: <https://discord.gg/FZZ4dbdvwU>
- Email: maintainers@pgrust.com
- Twitter/X: [@pgrustdb](https://x.com/pgrustdb)
- Updates: <https://pgrust.com/#updates>
