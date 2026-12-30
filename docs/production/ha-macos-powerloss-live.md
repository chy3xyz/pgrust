# macOS real hardware power-loss HA lab (W255)

Status: **lab live hardware power-cut evidence, not production HA**. W255 ran
the pgrust HA stack on a real Apple Silicon Mac mini (native macOS, no
battery) as primary and a MacBook Pro as controller/sync standby, with three
etcd containers on the controller and a lab-only operator-confirmed manual
fence marker (no smart plug/PDU). VPS4 was not touched (its separate W246
soak later completed; see `soak-linux-results.md`). pgrust HA remains
`production_supported=false`; native PostgreSQL 18 remains the production
source of truth. This validates pgrust behavior on **macOS/APFS** and real
hardware power removal, which is not equivalent to Linux production
filesystem / BMC / hardware-watchdog qualification. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w255-macos-powerloss/`.

## Topology / build

- Target: Mac mini `192.168.31.150` (Mac16,10, Apple M4 10 cores, 16 GB,
  macOS 27.2.1, AC only — no battery). Controller: local MacBook Pro
  (`192.168.31.170`, arm64 macOS 27.2.1, battery — not a power-cut target).
- DCS: three arm64 Linux containers on the controller
  (`quay.io/coreos/etcd:v3.5.37`, ports 2379/2381/2383), TLS/mTLS
  (`client-cert-auth`, `peer-client-cert-auth`, separate gateway empty-CN cert)
  and auth/RBAC (`pgrust` readwrite `/pgrust/`). All three members share one
  physical host; this is a coordination service for the drill, not an
  etcd failure-domain qualification.
- pgrust: native macOS arm64 debug build from `main = 3bb81cf` (pre-W255-fix
  binary for the power-cut phase). Builds on this host resolve OpenSSL 4
  dylibs at an absolute Homebrew path (`/Users/nx3/hb/opt/openssl@4/...`);
  for the remote Mac mini the dylibs were copied to `bin/lib`, install names
  patched to `@loader_path/lib/...`, and binaries re-signed ad hoc. The Mac
  mini also has an unrelated pre-existing Homebrew PostgreSQL service on
  `/opt/homebrew/var/postgresql@18`; it was not touched.
- macOS local-network behavior in this lab: ad-hoc custom binaries launched on
  the Mac mini via SSH received `No route to host (os error 65)` for outbound
  LAN connects (system `python3`/`curl`/`nc` worked). SSH reverse tunnels from
  the controller to Mac mini loopback (`2379/2381/2383`) were used for
  `pgrust-ha` etcd access, and a local forward (`15632 -> Mac mini 56432`) for
  client/replication traffic; after reboot the tunnel was re-established.
  This is a macOS/TCC-lab workaround, not server behavior.
- TLS/SCRAM replication cert SANs cover `127.0.0.1`, `localhost`,
  `192.168.31.150`, `192.168.31.170`; `instance_aux` mTLS on 127.0.0.1:9432;
  `synchronous_standby_names = 'ANY 1 (controller)'`.
- Fencing: no smart plug/PDU. `pgrust-ha` used a **lab-only** manual-confirm
  provider (`--marker /abs/file --node mac-mini`, waits up to 80 s, exit 0 only
  when the operator-created marker exists after physically cutting power).
  This is operator-attested, not production STONITH/BMC/Redfish; the marker
  was created only after the user reported physical power-off. Supervisor:
  30 s lease TTL, 3 s renew, 6 s request timeout, 90 s fence timeout.

## Power-cut cycle 1 (2026-12-30)

Pre-cut:
- Mac mini primary `term=23` timeline 2; controller sync standby
  `pg_stat_replication = controller|streaming|quorum`.
- Continuous writer on controller (TLS verify-full + SCRAM, acked log) wrote
  rows `seq 2..1091` (`seq 1` was seed); one transient pre-cut timeout retry
  for `seq=1084` succeeded before continuing.
- After physical power-off (unplug / power button; no graceful shutdown),
  writer at `seq=1092` failed continuously with `timeout expired` then
  `Connection refused`; no post-cut ack was logged.

Failover:
- Operator marker created at `unix_ms=1798601895586`.
- Controller supervisor:
  `acquired term=24 old_leader=mac-mini old_term=23` at `1798601900809`;
  `fence_old_leader confirmed` at `1798601901112`;
  `leader_ready epoch=24 term=24` at `1798601901387`.
- Controller pgrust selected timeline 3 and became ready at 11:38:21.427 CST;
  aux status primary term=24 epoch=24 timeline=3 fenced=false.
- New primary rows: `count=1107 min=1 max=1107`; missing in `1..1091` = 0;
  post-promote writer2 acked `1092..1107` with 0 failures.
- etcd: `term=24`, leader `{"node_id":"controller","term":24,...}`,
  `last_leader={"node_id":"controller","term":24}`.
- RPO for all 1091 pre-cut acked rows (seed + 1090 writer acks) = 0 in this
  small synchronous-replication fixture.

## Reboot, crash recovery, offline checksum, and safety bug

After the user re-powered the Mac mini:
- No pgrust process auto-started (no launchd unit; only the unrelated Homebrew
  PostgreSQL service ran). Old PGDATA had stale `postmaster.pid` (PID 86437,
  confirmed dead), `pg_controldata` state `in production`, old aux state
  `fenced 0`, and stale lease file `term=23 role=primary remaining=30000
  updated_unix_ms=1798601871193`.
- `pg_checksums --check` initially refused `cluster must be shut down` because
  the cluster was in crash recovery state; stale `postmaster.pid` was moved
  aside after verifying the PID was dead.
- Old pgrust was started for crash WAL recovery and immediately stopped
  cleanly; offline `pg_checksums --check` then reported **955 files /
  2844 blocks / 0 bad checksums / 0 bad columnar files**; old data had
  `count=1091 max=1091`, timeline 2, and did not contain unacked/new-primary
  rows 1092–1107.

### Safety bug found by real power-loss restart (fixed in W255)

- Starting the **pre-fix** pgrust alone on the rebooted Mac mini with the stale
  lease file (`remaining=30000`, old `updated_unix_ms`) treated the stale lease
  as valid for ~30 s: the old primary started unbounded/role=primary, accepted
  a client connection, returned `count=1091, max=1091`, and allowed
  `BEGIN; INSERT ...; ROLLBACK;` (rolled back, no data divergence) while the
  controller was already term 24 primary. Root cause: W247 `Tracker` derived
  its deadline only from local monotonic clock + `lease_remaining_ms` and did
  not use `updated_unix_ms`, so a process restart (monotonic clock reset) could
  not recognize the file as stale; a restart before supervisor fencing opened
  a split-brain write window.
- Fix (`crates/backend/postmaster/instaux/src/ha.rs` + `shared.rs`): use
  host wall clock (`pg_clock::wall_us`) with `updated_unix_ms` — reject
  timestamps >1 s in the future as invalid; treat `wall_age >= remaining` as
  Expired; subtract wall age from remaining before deriving the monotonic
  deadline; continue checking a wall deadline on unchanged content so a
  frozen/suspended monotonic clock cannot extend a lease. Added unit test
  `ha_tracker_wall_clock_rejects_stale_future_and_suspend_leases`; `instaux`
  lib tests **26 passed / 0 failed**, init_small lib 22 passed.
- Rebuilt/uploaded fixed macOS postgres to the Mac mini. With the **same stale
  lease file**, fixed startup immediately logged
  `instance aux: fenced by HA lease monitor: HA lease expired (term=0 epoch=0)`
  (term 0 because the stale lease is rejected before adopting its term),
  persisted aux `fenced 1` with HA reason, and rejected both read and write
  connections with `FATAL: the database system is fenced`; checksum again
  955 files / 2844 blocks / 0 bad.

## Rejoin (old primary rebuilt as standby)

- Old power-loss PGDATA preserved as `pgdata-powerloss-old` for evidence.
- Fresh `pg_basebackup` from controller primary timeline 3 was transferred to
  the Mac mini; fixed pgrust started as hot standby streaming from controller
  (`started streaming WAL ... timeline 3`), rows `1107|1107`.
- Standby rejects writes (`cannot execute INSERT in a read-only transaction`);
  aux status `role=standby fenced=false timeline=3 term=null`; supervisor
  observed term 24 leader controller, lease `role=standby term=24
  leader=controller remaining=0`; negative `POST /v1/promote expected_term=24`
  returned HTTP 409 `term_mismatch` (`HA lease remaining time is within the
  safety margin`). Controller remained primary term=24 timeline=3.

## Evidence files

`logs/controller-supervisor.log`, `logs/controller-server.log`,
`logs/controller-basebackup*.log`, `logs/controller-lease*.txt`,
`logs/controller-final-aux-status.json`, `logs/acks-*.log`,
`logs/fail-*.log`, `logs/phase1-summary.txt`,
`logs/mac-mini-stale-lease-bug.txt`,
`logs/mac-mini-stale-lease-start-pre-fix.log`,
`logs/mac-mini-stale-lease-start-fixed.log`,
`logs/mac-mini-pg_checksums-after-crash-recovery.log`,
`logs/mac-mini-rejoin-*.{log,txt,json}`,
sanitized supervisor configs and `fence_provider_manual_confirm.sh.sanitized`.
No passwords/private keys included.

## Honest limits

- One manual physical power-cut cycle only (not a stress matrix, not cuts
  during checkpoint/WAL segment rotation/large DB workloads; only ~1107 small
  rows). The manual gate cannot cut power remotely; it required a person to
  unplug/press power on the Mac mini and an operator-attested marker instead
  of a real PDU/BMC fence.
- macOS/APFS native data path, not Linux ext4/xfs production filesystem;
  debug/profile build with manually patched OpenSSL loader paths; no hardware
  watchdog, no BMC/IPMI/Redfish/cloud STONITH, no SI/STONITH certification.
- All three etcd members run in containers on one controller host (not real
  etcd failure domains); no packet loss/latency/clock-skew fault injection;
  Mac mini local-network permission needed SSH loopback tunnels; no Linux
  systemd boot/reboot persistence, HA load soak, cert rotation/CRL, hosted CI
  or external audit.
- pgrust HA remains `production_supported=false`; native PG18 remains source
  of truth.
