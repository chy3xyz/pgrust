# ADR: Production HA coordination, leader lease, and fencing safety

Status: **Proposed / experimental implementation, not production-supported**.
W247–W250 implemented the first production-shaped path (in-tree lease gate,
etcd-backed Rust supervisor, external fencing hook) and validated it on a
3-VPS lab. Ratification as a production HA architecture requires the open
qualification gates in
[`docs/production/ha-qualification-checklist.md`](../production/ha-qualification-checklist.md)
(real BMC/cloud fencing, independent failure domains, fault injection, soak,
audit, hosted CI). Native PostgreSQL 18 remains the production source of truth
and pgrust remains `production_supported=false`.

## Context

pgrust needs automatic primary/standby failover without inventing a new
consensus algorithm as the first production path. Requirements driving the
decision:

- A single writable primary per term, even if an old primary is slow, paused,
  partitioned, or its supervisor died.
- Fail-closed behavior: if leadership, lease validation, or fencing
  confirmation is uncertain, stop writes and do not promote.
- Operator-observable term/epoch and timeline transitions, explicit unfence,
  and a recovery path for a stale primary that does not silently rejoin.
- No new heavyweight dependency/consensus implementation inside pgrust; reuse a
  mature external DCS and an auditable fencing mechanism.
- Reuse the existing opt-in `pgrust.instance_aux` mTLS control plane for status,
  fence, and promote operations.

## Decision

Use an **external DCS (etcd v3 as the default/production backend) + a lightweight
Rust HA supervisor (`pgrust-ha`) + an operator-supplied external fencing
provider + in-tree pgrust lease/fencing enforcement**:

1. **etcd** stores monotonic `term`, lease-attached `leader`, and
   `last_leader` keys under an operator prefix and provides CAS/linearizable
   reads and lease expiry. `last_leader` is updated to the new candidate only
   after the previous leader is confirmed fenced (or was self/none) and the
   acquisition leader/term keys are still verified; the acquire transaction
   itself never overwrites it (W254 safety fix). etcd is a coordination
   dependency, not pgrust consensus. A Kubernetes Lease backend is a possible
   optional second backend later; Consul and self-built DCS are deferred.
2. **`pgrust-ha`** (`crates/bin/ha_supervisor`) acquires leadership with an
   etcd lease and CAS-incremented term, records `last_leader`, requires a
   confirmed external fence of any previous leader from another node before it
   promotes locally, calls `instance_aux` `/v1/fence` and `/v1/promote` with
   `expected_term`, and atomically writes an owner-only `0600`
   `pgrust-ha-lease-v1` state file. It fail-closes on ambiguous etcd
   transactions, unreachable/etc/quorum loss, fence failure/timeout, aux
   identity/incarnation mismatch, or promotion not confirmed. From the
   acquisition CAS through `leader_ready`, failure cleanup, or shutdown it
   keeps the candidate etcd lease alive on a dedicated background thread
   (candidate-only `/v3/lease/keepalive`, no lease-file/etcd-key writes); before
   writing the final primary lease state/`leader_ready` it stops/joins that
   thread and performs a final synchronous lease keepalive (TTL > 0) plus
   linearizable leader/term ownership check, failing closed on loss (W258;
   offline fake-etcd/mock-aux tests only, see
   [`docs/production/ha-acquisition-keepalive-w258.md`](../production/ha-acquisition-keepalive-w258.md)).
3. **Fencing provider** is an operator-owned command (direct argv, safe
   `PGRUST_FENCE_*` environment, bounded timeout, exit 0 only on confirmed
   removal of the old primary's write capability). Reference adapters and the
   contract are in
   [`docs/production/ha-fencing-providers.md`](../production/ha-fencing-providers.md)
   (W252). The W250 lab used an ad-hoc SSH `pkill postgres` helper and is not a
   production fencing mechanism.
4. **pgrust data plane** (`crates/backend/postmaster/instaux/src/ha.rs`,
   W247/W255) reads the lease file on each aux tick, validates wall-clock
   freshness against `updated_unix_ms` (future >1 s invalid; age >= remaining
   expired; subtract age), converts the effective remaining time into a local
   monotonic deadline minus `pgrust.ha_lease_safety_margin_ms`, checks a wall
   deadline on unchanged content (frozen/suspended monotonic clocks), publishes
   both deadlines to the data-plane gate so admission/statement/commit checks
   evaluate both clocks (W256), and fences the local primary when the lease is
   missing, malformed, expired, within the safety margin, from a stale term, or
   says `role=standby`.
   Session admission, statement entry, and `CommitTransaction`/
   `PrepareTransaction` gates check the lease so a delayed `SIGTERM` cannot
   allow a stale commit after expiry. Fencing is sticky; renewal never
   auto-unfences. Only an explicit authenticated `POST /v1/fence
   {"fenced": false, ...}` from the supervisor unfences.
5. **Systemd deployment** is provided under `deploy/ha/` with hardening and
   watchdog notification (`docs/runbooks/ha-production-deployment.md`, W251).
   A real hardware/systemd watchdog (`RuntimeWatchdogSec=`) and real
   power-controlling fence provider are qualification requirements, not
   optional extras.

Implementation references: [`docs/production/etcd-ha-supervisor.md`](../production/etcd-ha-supervisor.md),
[`docs/production/etcd-ha-live.md`](../production/etcd-ha-live.md),
[`docs/production/etcd-ha-lab.md`](../production/etcd-ha-lab.md).

### Alternatives considered

- **In-tree Raft/openraft/Xline or a custom DCS**: higher correctness/security
  burden and operational surface; rejected as the first production path, may
  be considered as an optional backend later.
- **Consul/Kubernetes Lease first**: deferred scope; etcd is the single
  production backend for now. Lease backends must preserve the same term/CAS/
  expiry and fencing-before-promote contract if added.
- **Dual-write / multi-primary / last-writer-wins**: rejected; violates the
  single-writer safety goal.
- **Rely only on PostgreSQL promotion + clients**: rejected; W250 explicitly
  shows a slow/partitioned primary must self-fence on lease expiry and a new
  primary must confirm fencing before promotion.

## Safety argument (under explicit assumptions)

Definitions:

- `term` is the monotonically increasing leadership epoch stored in etcd and
  copied into the lease file; `epoch` is the aux admission epoch (bumped on
  unfence/promote and persisted by `instance_aux`).
- A node is a **valid primary** only when it has a fresh
  `role=primary` lease with term `>=` every term it has observed, a local
  monotonic deadline still in the future after subtracting the safety margin,
  and aux state not fenced.
- **Fencing** means removing the old primary's ability to commit writes
  (power/network/process removal) and confirming that removal.

Invariants:

- **S1 (lease liveness bound).** A primary treats its writes as allowed only
  until the smaller of its local monotonic deadline
  (`last_lease_poll + effective_remaining_ms - safety_margin`, where effective
  remaining subtracts wall-clock age since `updated_unix_ms`) and the wall
  deadline (`updated_unix_ms + remaining_ms - safety_margin`). A stale file
  from before restart/power loss is expired immediately (W255), future
  timestamps fail closed, a static lease file does not extend the deadline,
  and only new content with a non-decreasing term and remaining time above the
  margin does.
- **S2 (no auto-unfence).** Any stale/invalid/missing/expired/standby lease
  transition on a primary sets the sticky fenced state and terminates sessions;
  renewal cannot clear it. A primary that starts without a valid lease fences
  itself.
- **S3 (fence before promote).** When a node acquires a term whose persisted
  `last_leader` is another node, it must obtain a confirmed fencing outcome
  for that old node before writing a primary lease state, unfencing, calling
  `/v1/promote`, or recording itself in `last_leader`. Fence failure/timeout
  yields `FENCE_UNCONFIRMED` with the old `last_leader` still intact, keeps the
  node standby, and never promotes; even if the acquisition lease expires
  during a slow fence, the next attempt still fences the real old leader
  (W254 regression fix/evidence).
- **S4 (term monotonicity).** Term updates use etcd compare-and-swap on the
  term/leader revisions; stale terms and ambiguous transactions fail closed
  and are read back before any promotion. A primary whose lease term regresses
  is fenced by S2.
- **S5 (promotion term match).** `POST /v1/promote` with `expected_term`
  re-reads the current lease and requires a valid `role=primary` lease with
  that term; a standby/harness cannot promote on a stale or standby lease.
- **S6 (aux identity/epoch).** The supervisor verifies aux cluster/incarnation
  identity and explicit unfence/status after fencing and before declaring
  `leader_ready`; promotion is not declared on roles/fences that contradict the
  lease state.

Safety conclusion (single active writer): assume (A1) each host's monotonic
clock advances and is not paused indefinitely while code can still commit
(clock-stop/VM-suspend is handled by lease expiry only if the clock advances or
the process is fenced by an external power/watchdog mechanism); (A2) etcd is
correct and linearizable with quorum and secure auth/TLS; (A3) the fencing
provider reliably removes all write paths of the old primary and returns exit
0 only when removal is proven; (A4) `lease_ttl` > renewal interval + safety
margin + scheduling/delivery delays, and hosts have bounded clock skew/ pause
within the configured safety margin; (A5) operators configure correct
permissions, TLS verification, unique node ids, and time sync. Then: if two
nodes were both valid primaries in overlapping wall-clock intervals, one must
have acquired a higher term while the other's lease was still valid or without
confirmed fencing of the other, contradicting S1/S3/S4/S5 or A2/A3.

### What the safety argument does **not** cover

- **Byzantine/faulty fencing or etcd**: a malicious/compromised fence provider,
  supervisor, etcd quorum, or operator can violate safety. No Byzantine
  consensus or SI/STONITH certification is provided.
- **Async replication RPO**: lease/fencing prevents stale writes after expiry
  and enables failover, but asynchronously replicated committed transactions
  can still be absent on a promoted standby (measured RPO > 0 under injected
  gaps). RPO=0 requires synchronous replication (`ANY 1`/quorum) and its own
  availability trade-offs.
- **Clock/VM suspend beyond assumptions**: a host paused longer than the lease
  deadline with a frozen monotonic clock could commit if it later resumes
  before observing expiry/fence unless external fencing/power control or the
  watchdog intervenes; hardware watchdog and real fencing are therefore
  required for qualification.
- **etcd minority/no-quorum**: fail-closed stops progress (no new leader) but
  availability is lost; operators need etcd quorum placement and monitoring.
- **Split-brain prevention alone is not HA**: liveness depends on fence
  provider availability, etcd quorum, and operator rejoin procedures.

## Failure-mode summary

| Failure | Expected behavior |
| --- | --- |
| Supervisor crashes/stops renewing | Lease deadline passes; old primary fences locally and rejects writes even before any remote action; peers acquire new term only after etcd lease expiry and confirmed fence. |
| etcd minority/unreachable | No new leadership; existing primary fails closed as its lease cannot be renewed before deadline; clients get write rejection; no split brain. |
| Old primary partitioned but running | Its local lease expires (S1/S2) and it stops committing; new leader fences it before promotion; when the partition heals it must not auto-rejoin as primary (rebuild as standby/verify term/timeline). |
| Fencing provider fails/times out/unknown output | No promotion (`FENCE_UNCONFIRMED`); `last_leader` stays the real old leader even if the acquisition lease expires during fencing, retries fence it again, node stays standby; operator investigates, no automatic bypass. |
| Aux unreachable or identity mismatch | Acquisition/promotion fails closed; no primary lease claim without aux status/unfence/promote confirmation. |
| Stale/tampered lease file or bad permissions/symlink | Parser rejects; primary fences; standby may serve reads but cannot promote. |
| Reboot/stale data dir | Primary starts without valid lease and self-fences; old primary must be rebuilt from the current primary (or verified) as standby; no automatic unfence. |
| Client reconnect | Clients must retry through a load balancer/coordinator that only routes to the current primary; pgrust does not provide client redirection. |

## Operational rules

- Never start an old primary writable without a valid current-term lease and
  explicit supervisor unfence; prefer rebuild via physical backup from the
  designated primary (TLS/SCRAM verified) and keep it standby under supervisor
  observation.
- Keep etcd member placement and fencing path independent from the pgrust
  data-node failure domain; do not run all roles on the same 3 hosts in
  production.
- Protect lease-state directories/files (`0600`, owner-only), config/TLS
  material, etcd auth credentials, and fencing credentials; rotate/revoke on
  node compromise.
- Treat fencing provider output/credentials as sensitive; logs must contain
  only safe summaries/reasons, not secrets.
- Monitor term/epoch, lease age/deadline, fence outcomes, aux term/fenced/role,
  etcd quorum/lease health, and fencing provider latency/errors.
- Keep native PostgreSQL 18 backups/restore/PITR as the source of truth until
  HA qualification completes.

## Open qualification gates

See [`docs/production/ha-qualification-checklist.md`](../production/ha-qualification-checklist.md)
for current status. At minimum: real BMC/IPMI/Redfish or cloud STONITH live
fence tests including fence-failure/timeout negatives, hardware watchdog and
power-loss/VM reset, separate AZ/region placement with etcd quorum fault
injection, network partition/latency/clock-skew tests, HA write-load and long
soak, cert rotation/CRL, systemd/reboot persistence, hosted CI, external
security/safety audit, and operator-readable runbooks/SLA. Until then pgrust
HA is `production_supported=false`.
