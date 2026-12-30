# Live pgrust HA lease gate + etcd supervisor (W250)

Status: **live lab integration evidence, not production HA**. This run connected
the W247 in-tree lease gate and W248 `pgrust-ha` supervisor to the real W249
three-node etcd v3.5.37 cluster on VPS1/VPS2/VPS3. pgrust HA remains
`production_supported=false`; native PostgreSQL 18 remains the production
source of truth. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w250-ha-etcd-live/`.

## Build and topology

- Source `main = 770d52d88d` (W247+W248+W249), locally built x86_64 `dist` +
  `main_main/full` artifact in the cached Docker builder (`w160-x86-builder:rust1.96`,
  803 s): `postgres` SHA-256 `08a2f2ad...`, `pgrust-ha` SHA-256 `4272101f...`
  (all binaries in `art/bin/SHA256SUMS`).
- etcd: W249 3-node TLS/mTLS + auth/RBAC cluster, prefix `/pgrust/`,
  endpoints `https://66.154.104.206:2379`, `https://203.88.126.217:2379`,
  `https://113.20.7.141:2379`.
- pgrust nodes: VPS1 + VPS2, TLSv1.3 + SCRAM-SHA-256, PG port 56432,
  `pgrust.instance_aux=on` mTLS on `127.0.0.1:9432`,
  `pgrust.ha_lease_file=/opt/pgrust-lab/ha-live/lease/<node>.state`,
  `pgrust.ha_lease_safety_margin_ms=500`.
- `pgrust-ha`: owner-only 0600 JSON config, etcd JSON gateway (empty-CN
  gateway cert + `pgrust` token), lease TTL 8 s, renew 2 s, fencing command
  ssh to peer running `pkill -KILL -u pgrustlab -x postgres` and verifying
  no postgres remains. Official PG18.7 `psql`/`pg_basebackup` clients used
  for SQL and rebuilds. The rejoin basebackup initially copied the primary's
  `postgresql.conf` (including aux identity and lease path); VPS2 was
  corrected to `instance=vps2` and `lease/vps2.state` before the checks below.

## Live sequence and measurements (UTC epoch ms)

1. **Bootstrap term 1.** VPS2 was initialized from a basebackup (rows 900/901)
   as standby with HA config and no lease file; it remained readable
   (`fenced=false`, `term=null`). `pgrust-ha` acquired term 1 epoch 1
   (`no_previous_leader`), atomically wrote mode-0600
   `pgrust-ha-lease-v1` primary state (leader `vps2`, ttl 8000, remaining
   8000), unfenced via aux, and promoted with `expected_term=1`. Aux reported
   `role=primary term=1 timeline=2 fenced=false`; a TLS/SCRAM client inserted
   `id=902 note=term1-vps2`.
2. **Standby join.** VPS1 was wiped and rebuilt with `pg_basebackup` from VPS2
   (TLS verify-full + SCRAM, timeline 2). It streamed WAL; its supervisor
   observed term 1 leader `vps2` and stayed standby, writing lease
   `role=standby leader=vps2 lease_remaining_ms=0`; aux `role=standby
   fenced=false`.
3. **Failover.** VPS2 `pgrust-ha` was `SIGKILL`ed at T0 `1798536877894`
   (postgres left running). A local VPS2 write probe (every ~0.2 s) succeeded
   until `1798536883430`, then received `FATAL: the database system is
   fenced` from `1798536883680` (~5.79 s after T0, before etcd lease expiry
   and before remote fence), and later `Connection refused` from
   `1798536885632` after the remote fence killed VPS2 postgres. VPS1:
   `acquired term=2 old_leader=vps2` `1798536884492`,
   `fence_old_leader fence_result=confirmed` `1798536886198`,
   `leader_ready epoch=2 leader=vps1 term=2` `1798536886719` (~8.83 s after
   T0). The VPS1 server log shows aux fence/unfence, promote request,
   timeline 3 selection, and archive recovery completion.
4. **Post-failover.** etcd keys: `/pgrust/ha-live/ha/term=2`,
   `leader={"node_id":"vps1","term":2,...}`,
   `last_leader={"node_id":"vps2","term":1}`. Aux on VPS1:
   `role=primary term=2 timeline=3 fenced=false epoch=2`. A TLS/SCRAM client
   inserted `id=903 note=term2-vps1`; rows 900–903 were intact (acknowledged
   row 902 preserved, RPO 0 for acked data) and timeline 3 was in use.
5. **Rejoin.** VPS2 was wiped, rebuilt by `pg_basebackup` from VPS1 timeline 3,
   and restarted as hot standby with a fresh supervisor. Supervisor observed
   term 2 leader `vps1`; lease file `role=standby term=2 leader=vps1`; aux
   identity `vps2`, `role=standby fenced=false`; it read all 4 rows (max
   903), rejected writes as `read-only transaction`, and a negative
   `POST /v1/promote` with `expected_term=2` returned HTTP 409
   `term_mismatch` because the standby lease is not valid primary state.
   VPS1 continued renewing primary term 2 timeline 3.

## Limits

- Fencing provider is a lab SSH `pkill postgres` with a shared root key on
  peers, not a cloud/IPMI/Redfish/STONITH device or hardware watchdog; no live
  fence-failure scenario was run (offline `FENCE_UNCONFIRMED` tests only).
- pgrust nodes and etcd share the same 3 VPS; no separate witness, no
  rack/AZ/region separation, no network partition/loss, clock-skew or 2-node
  etcd loss fault injection.
- No systemd persistence/reboot test, no cert rotation/CRL, no HA write-load
  soak, no hosted CI. VPS4 24 h 3000-connection clean soak remained untouched
  and running during W250; it later completed separately as W246 (clean 24 h
  3,000-idle PASS, `docs/production/soak-linux-results.md`) and its temporary
  VPS4 run data/key were removed.
- Standby aux status reports `term=null` while only standby lease state
  (`remaining=0`) exists; this is fail-closed by design.
- pgrust HA remains `production_supported=false`; real cloud/STONITH fencing,
  multi-fault-domain placement, fault-injection/soak/audit and hosted CI are
  still required before any production claim.
