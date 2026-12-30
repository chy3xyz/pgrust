# pgrust HA production qualification checklist

Status: **not qualified; pgrust HA is `production_supported=false`**. This
checklist separates what exists from what must still be demonstrated for any
production HA claim. Native PostgreSQL 18 remains the production source of
truth. Architecture and safety argument:
[`docs/architecture/ha-safety-adr.md`](../architecture/ha-safety-adr.md).

Legend: **YES** = implemented/validated with recorded evidence; **PARTIAL** =
code or lab evidence exists but production gate is not met; **OPEN** = not
implemented/validated; **OWNER/EXTERNAL** = cannot be closed by repository
code alone.

| Gate | Status | Evidence / remaining work |
| --- | --- | --- |
| In-tree lease gate + data-plane write rejection (W247) | YES (unit/e2e + W250 live) | `instaux/src/ha.rs`, commit/statement/admission gates, e2e 13/13; W250 live local fence at +5.79 s with no stale writes. |
| etcd v3 supervisor with term/CAS/lease/fail-closed (W248) | YES (offline tests + W250 live) | 33 offline integration tests (W258 adds acquisition keepalive/final re-verify); W250 real 3-node etcd bootstrap/failover/rejoin. |
| Acquisition lease keepalive + pre-`leader_ready` re-verify (W258) | PARTIAL (offline fake-etcd/mock-aux) | `engine.rs` background candidate-only `/v3/lease/keepalive` across fence/aux promote/poll + final synchronous keepalive/leader-term check; 5 new leadership regressions (leadership 16, total 33); **no new live slow-fence/slow-promote/etcd-partition/hardware run** and no separate steady-state leader keepalive thread. |
| Real 3-node etcd TLS/mTLS + auth/RBAC lab (W249) | YES (lab) | `docs/production/etcd-ha-lab.md`; 24/24 JSON gateway checks; one-member stop quorum test. |
| Live pgrust supervisor + lease gate failover/rejoin (W250) | YES (lab) | `docs/production/etcd-ha-live.md`; term 1→2, timeline 2→3, RPO 0 for acked row, 409 negative promote. |
| External fencing provider contract/adapters (W252) | PARTIAL (offline + W254 SSH live lab) | `scripts/ha/fence_provider_{redfish,ipmi,ssh}.sh` + fake-tool tests; W254 live-validated hardened `fence_provider_ssh.sh` (strict known_hosts/identity) fail-closed and confirmed fence in supervisor flow; **no real BMC/IPMI/Redfish hardware validation**. |
| Production systemd units/hardening/watchdog (W251) | PARTIAL | `deploy/ha/*`, validation/tests; real host/VM + hardware watchdog validation still required. |
| HA architecture/safety ADR + failure modes | PARTIAL | ADR proposed; external audit/ratification pending qualification. |
| Real BMC/IPMI/Redfish or cloud STONITH live fencing | OPEN / OWNER | Credentials/access/hardware absent; must test confirmed power-off and fence-failure/timeout/indeterminate negatives, idempotent re-fence, dual control/audit. |
| Live fence-failure/timeout fail-closed (no promotion) | PARTIAL (W254 lab) | W254 (2026-12-29/30) live firewall-blocked SSH fence failed closed (`FENCE_UNCONFIRMED`) through 7 terms with no promote; fixed a lease-expiry-during-fence `last_leader` bug found by the first run; W255 manual marker withheld/used after real cut; W258 adds offline fake-etcd/mock-aux keepalive-during-fence/promotion tests only; real BMC/cloud fence-failure live still OPEN. |
| Hardware watchdog + power-loss/VM reset | PARTIAL (W255 macOS lab) | W255 one real Mac mini unplug/hold-power cycle (native macOS/APFS, sync standby): crash recovery checksum 0 bad, acked rows RPO 0, found/fixed stale-lease startup split-brain window; still no hardware watchdog, Linux filesystem, repeated/stress matrix, BMC/cloud fence. |
| Independent failure domains (etcd vs data nodes, AZ/region) | OPEN / OWNER | W250/W249 shared the same 3 VPS; no separate witness/arbiter or cross-AZ/region deployment. |
| Network partition / latency / packet loss / clock skew | PARTIAL (W254 lab etcd isolation) | W254 isolated primary from etcd (stopped local etcd member + blocked egress 2379/2380): old primary fenced locally, standby took term+1 with confirmed fence; still no latency/packet-loss/clock-skew or full management-plane partition tests. |
| etcd 2-node loss / no-quorum / member replacement / restore | PARTIAL (W254 lab quorum loss) | W254 stopped 2/3 etcd members: primary fenced locally/rejected writes, standby failed closed `etcd_unavailable`, no promote; quorum restore re-acquired term+1; still no snapshot restore/member join/remove/cert rotation and lab only. |
| Clock/VM suspend (STW) safety validation | PARTIAL (W255/W256 wall-clock + data-plane gate) | W255 added wall-clock freshness/suspend-style wall-deadline checks + unit test; W256 publishes wall deadline into the connection/statement/commit/prepare data-plane gate with unit test; no live VM suspend/clock-skew injection yet. |
| HA write-load + 24–72 h soak | OPEN | W250 was short fixture failover; no sustained write/OLTP HA soak under failovers. |
| Sync replication RPO=0 HA combination | PARTIAL (W254 + W255 lab) | W254 `ANY 1 (vps1)` sync rows survived failover; W255 `ANY 1 (controller)` on macOS sync-acked rows 2..1091 survived a real hardware power cut (rows 1..1107 intact, missing 0) with RPO 0 for small fixture; no sync HA soak/large workload/upgrade drill. |
| Systemd boot/restart/reload/stop persistence | OPEN | No host/VM boot or systemd-managed live HA cluster test yet. |
| Cert rotation/CRL/revocation; auth token policy | OPEN | etcd simple tokens documented; no rotation/CRL/HSM/KMS; no JWT/config hardening drill. |
| Fencing/etcd credential custody/rotation/dual control | OPEN / OWNER | Operator-owned; needs secrets management, least privilege, audit trail, rotation/revocation. |
| Operator rejoin/runbook + failure drills | PARTIAL | W250 rejoin rebuilt via `pg_basebackup`; broader runbooks/W252/W251 docs; needs tabletop + fault drills. |
| Monitoring/alerts for HA term/lease/fence/etcd | PARTIAL | W257 ships instance aux `ha_lease_*` gauges + `PgrustHALeaseInvalid`/`PgrustHALeaseExpiring` rules/dashboard panels (unit/fixture/promtool validation only; no live HA scrape/alert drill); supervisor/etcd metrics and alert drills remain open. |
| Hosted CI | OPEN / OWNER | GitHub Actions disabled (HTTP 422) on fork; evidence is local/VPS only. |
| External security/safety audit + STONITH/SI certification | OPEN / OWNER | Not performed; required before production claim. |
| Backup/PITR + HA interaction; major upgrade while HA active | OPEN | Existing backup/PITR drills not combined with etcd/supervisor failover; upgrade procedure while HA active unvalidated. |
| Multi-client routing / LB primary discovery | OPEN / OWNER | No built-in proxy; clients depend on external router/LB keyed to role/term. |
| pgrust row-level/columnar compatibility under HA failover | PARTIAL | Small heap fixture in W250; columnar/DDL/prepared-xact failover consistency not drilled. |
| Native PG18 source of truth + rollback path | YES (policy) | Keep native PG18 for data you cannot afford to lose; pgrust remains beta/`production_supported=false`. |

Exit rule: all **OWNER/EXTERNAL** and **OPEN** safety-critical gates
(fencing hardware/credentials, watchdog/power-loss, fault domains, partition/
clock fault injection, soak, audit, hosted CI) must be closed with recorded
evidence before changing `production_supported` or making production HA/SLA
claims. Until then, this repository provides experimental/lab HA code and
evidence only.
