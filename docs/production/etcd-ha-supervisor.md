# etcd-backed HA supervisor (`pgrust-ha`)

Status: **experimental / not production-supported yet**. The supervisor is a
production-oriented Rust integration of etcd v3 leases, the external fencing
command hook, the `pgrust.instance_aux` mTLS control API, and the
`pgrust-ha-lease-v1` lease state file contract. It has offline unit/integration
coverage and JSON-shape validation against etcd v3.5.17, but it has **not** been
validated with real hardware/cloud fencing, safety-integrity (SI) certification,
multi-node live pgrust failover, or a production soak. Treat pgrust HA as
`production_supported=false`.

## Crate and CLI

- Workspace crate: `crates/bin/ha_supervisor` (`pgrust_ha_supervisor`)
- Binary: `pgrust-ha`
- No external DCS server code; etcd v3 is used directly through its HTTP/JSON
  gateway.
- Dependencies are existing workspace/lockfile entries only: `openssl`,
  `serde_json`, `pg_b64`, `libc`, `libpq_pqsignal` (the latter adds a minimal
  safe SIGINT/SIGTERM stop-handler helper for cooperative shutdown loops).

```text
pgrust-ha --help
pgrust-ha check --config /etc/pgrust/ha-supervisor.json
pgrust-ha run   --config /etc/pgrust/ha-supervisor.json
pgrust-ha run   --config /etc/pgrust/ha-supervisor.json --once   # test only
```

`check` validates the config, file permissions, TLS materials, fencing
executable and lease-state path, and prints a `pgrust-ha-check-v1` JSON plan.
It makes **no network/aux calls and no mutations**. `run --once` performs one
loop iteration and shuts down cleanly (test helper). `run` is the long-running
loop.

## Configuration

`--config` must be an absolute path to an owner-only (`0600`), non-symlink
regular JSON file (max 1 MiB). Unknown or missing fields are rejected. Secrets
are only referenced by file path.

```json
{
  "schema": "pgrust-ha-supervisor-config-v1",
  "cluster_id": "prod-main",
  "node_id": "prod-main-1",
  "etcd": {
    "endpoints": ["https://127.0.0.1:2379", "https://127.0.0.2:2379"],
    "ca_file": "/etc/pgrust/tls/etcd-ca.crt",
    "cert_file": "/etc/pgrust/tls/ha-client.crt",
    "key_file": "/etc/pgrust/tls/ha-client.key",
    "auth_user": null,
    "auth_password_file": null,
    "request_timeout_ms": 3000,
    "allow_insecure_http": false
  },
  "key_prefix": "/pgrust/prod-main/ha",
  "lease_ttl_seconds": 10,
  "renew_interval_ms": 2000,
  "fencing_command": ["/usr/local/bin/pgrust-fence-provider", "--node"],
  "fencing_timeout_seconds": 10,
  "aux": {
    "url": "https://127.0.0.1:9432",
    "ca_file": "/etc/pgrust/tls/aux-ca.crt",
    "cert_file": "/etc/pgrust/tls/ha-aux-client.crt",
    "key_file": "/etc/pgrust/tls/ha-aux-client.key",
    "incarnation": "1"
  },
  "lease_state_file": "/var/lib/pgrust/pgrust-ha-lease.state",
  "poll_interval_ms": 500,
  "watchdog_notify": true
}
```

Validation highlights:

- `cluster_id`, `node_id`, `aux.incarnation` are safe identifiers
  (`[A-Za-z0-9._-]`, bounded lengths; `.`/`..` rejected).
- `key_prefix` is an absolute lowercase slash path with safe components, no
  empty/`.`/`..` segments and no trailing slash.
- All file paths are absolute, contain no `.`/`..` components, and are bounded.
- `lease_ttl_seconds` is `2..=3600`; `renew_interval_ms` is strictly less than
  `lease_ttl_ms/2`; `etcd.request_timeout_ms` is `50..=60000` and `<=`
  `lease_ttl_ms/2`; `poll_interval_ms` is `1..=60000` and `<= lease_ttl_ms`;
  `fencing_timeout_seconds` is `1..=600`.
- `etcd.endpoints` must be non-empty `https://` origins unless
  `allow_insecure_http` is explicitly `true` (tests/development only). Plain
  HTTP is never accepted for `aux.url`; auxiliary control is always HTTPS mTLS.
- `etcd.auth_user` and `etcd.auth_password_file` are both null or both set. The
  password file must be a non-symlink regular `0600` file; the first line is
  loaded and never logged or placed in errors. Authentication uses
  `POST /v3/auth/authenticate` and `Authorization: <token>` headers; a 401/403
  triggers at most one re-authentication/retry.
- `fencing_command` is null or a non-empty argv array: first element absolute,
  all elements non-empty with no NUL. Execution is direct argv (`Command`),
  never a shell. `check`/`run` verify the program exists and is executable.
- TLS materials must be readable/loadable: client CA, client certificate and
  matching private key, minimum TLS 1.2, peer verification and hostname/IP
  verification enabled; there is no verification-bypass mode.
- `lease_state_file` must have an existing, non-symlink parent directory; an
  existing target must be a non-symlink regular `0600` file. Existing state is
  parsed in `check` when present.

The supervisor targets the pgrust aux listener configured as in
`docs/runbooks/observability.md` §1.4 (`pgrust.instance_aux=on`, mTLS listener,
`pgrust_instance_aux_admin_identities` allowing the supervisor client
identity for mutating `/v1/fence` and `/v1/promote` calls).

## Lease state file contract (`pgrust-ha-lease-v1`)

The supervisor atomically writes mode `0600` (temp file in the same directory,
`fsync` file, `rename`, `fsync` parent directory), rejecting symlink targets,
symlink/non-directory parents and wrong modes. No secrets are written.

```text
schema=pgrust-ha-lease-v1
term=<u64 >= 1>
epoch=<u64 >= 1>
role=primary|standby
leader=<node id [A-Za-z0-9._-]{1,128}>
renew_seq=<u64>
lease_ttl_ms=<u64>
lease_remaining_ms=<u64 <= lease_ttl_ms>
updated_unix_ms=<i64>
```

- `role=primary` requires `lease_remaining_ms > 0`; every renewal rewrites the
  file with an incremented `renew_seq` and fresh `updated_unix_ms`.
- `role=standby` always writes `lease_remaining_ms=0`; when not leader/fenced,
  the supervisor writes standby/invalid state so pgrust's lease gate fences and
  denies promotion.
- `epoch` is `max(term, aux status epoch, previously observed epoch)` so it is
  never below the local pgrust epoch; `term` tracks the persisted etcd term.

## etcd v3 HTTP/JSON protocol

Keys under `key_prefix`:

| Key | Value / lease |
|---|---|
| `<prefix>/term` | persistent decimal/JSON `u64` term, strictly monotonic (`>=1`) |
| `<prefix>/leader` | JSON `{"node_id","term","lease_id"}` bound to the etcd lease |
| `<prefix>/last_leader` | persistent JSON `{"node_id","term"}` |

### Minimal HTTP client

- std `TcpStream` + rust-openssl `SslConnector` (CA/client cert/key, TLS 1.2+,
  peer + hostname/IP verification).
- HTTP/1.1 request/response with `Content-Length` or chunked decoding, bounded
  request/response bodies and response head, read/write timeouts and request
  deadlines, and endpoint failover across the configured list (transport
  failures and 5xx move to the next endpoint; 4xx errors are surfaced).
- Endpoints used: `POST /v3/lease/grant`, `/v3/lease/keepalive`,
  `/v3/lease/revoke`, `/v3/kv/range` (linearizable by default),
  `/v3/kv/txn`, `/v3/auth/authenticate`.
- JSON int64 fields accept decimal strings or numbers; malformed/truncated JSON,
  invalid base64 or unexpected field types fail closed.

### Election, renewal and term model

1. Standby performs linearizable range reads of `term` and `leader`.
2. If `leader` exists, the node remains follower. If absent, it grants an etcd
   lease (TTL = `lease_ttl_seconds`), reads `term` (value + mod_revision) and
   `last_leader`, then issues one CAS transaction:
   - compare `leader` `CREATE == 0`;
   - compare `term` `CREATE == 0` (absent) or `MOD == observed mod_revision`;
   - success puts `term = observed+1` (persistent) and `leader = {node_id,
     term, lease_id}` with the lease. It deliberately does **not** overwrite
     `last_leader` yet: the previous `last_leader` must stay intact until the
     old leader is confirmed fenced so a failed/expired acquisition can never
     make a retry think the old leader was self.
3. A conflict returns to the follower loop. A transport/ambiguous transaction
   result triggers a best-effort linearizable readback of leader/term for
   logging only: the node **never** assumes leadership or promotes, revokes the
   lease (releasing any leader key that may have been created), writes
   standby/invalid state and remains follower. Next acquisition increments from
   the persisted term again; terms are never reused or lowered.
4. A leader renews with `/v3/lease/keepalive` every `renew_interval_ms`, then
   verifies linearizably that `term` still equals its term and `leader` is still
   its own `{node_id, term, lease_id}`. On success it writes the primary lease
   state with remaining TTL capped to `lease_ttl_ms`. Keepalive failure, TTL 0,
   lost/changed leader/term, aux status failure or local-not-primary/fenced
   causes immediate step-down.

### Fencing and promotion sequence

Before promotion, the supervisor reads the persisted `last_leader` from before
its acquisition transaction (still untouched by that transaction):

- Old leader node != self: run `fencing_command` directly with safe env only:
  `PGRUST_FENCE_NODE`, `PGRUST_FENCE_TERM`, `PGRUST_FENCE_NEW_TERM`,
  `PGRUST_FENCE_CLUSTER`, `PGRUST_FENCE_REASON`. stdin/stdout/stderr are
  discarded (raw output never reaches logs); only exit status/timeout summary is
  logged. Exit 0 within `fencing_timeout_seconds` = confirmed. Nonzero, timeout,
  missing command or spawn failure = `FENCE_UNCONFIRMED`: fail closed without
  changing `last_leader`, revoking the lease, writing standby/invalid state,
  logging, and retrying later. No aux promote call is made. Even if the
  acquisition lease expires during a slow fence (so a restore CAS would fail),
  the old `last_leader` remains recorded and every retry fences the real old
  leader again.
- Old leader == self with local aux already `primary`: write primary lease
  state, unfence (`POST /v1/fence` with `fenced:false`), verify status, no
  external fence/promote needed.
- Local aux is already `primary` while old leader is other/absent: fail closed,
  fence local pgrust (`fenced:true`), restore `last_leader`, revoke lease, write
  standby, never unfence or promote.
- Confirmed fence (or self-old-leader handling): re-validate lease with
  keepalive, verify leader/term ownership and aux status/identity, then CAS
  `last_leader = {node_id, term}` only while the `leader` value (exact bytes)
  and `term` value still match this acquisition; if that CAS is rejected or
  ambiguous the node fails closed with no promotion. Pick
  `epoch = max(term, aux status epoch, observed epoch)`, write primary lease
  state, call aux `POST /v1/fence` with `fenced:false` + `epoch` + incarnation,
  then call aux `POST /v1/promote` with `epoch`, `incarnation`,
  `expected_term=term`, `wait_seconds` and poll `GET /v1/status` until
  `role=primary` and `fenced=false` within the bounded deadline. Any unfence,
  promote or status failure/timeout writes standby/invalid state, fences local
  pgrust, restores `last_leader` where applicable, revokes the lease and stops
  leading.

During the whole acquisition phase after the acquisition CAS succeeds and
before `leader_ready` (or failure cleanup), the supervisor runs a dedicated
background acquisition keepalive thread (W258). It uses its own `EtcdClient`
and only calls `/v3/lease/keepalive` for the candidate lease every
`renew_interval_ms`; it never writes the lease-state file, calls aux, or
mutates etcd keys. It covers blocking external fencing, aux status/unfence,
`POST /v1/promote`, and the aux promotion poll wait. The thread is stopped and
joined before any failure cleanup, final `leader_ready` validation, and
shutdown (with an RAII `Drop` fallback). If spawning or client initialization
fails, `acquire_keepalive_unavailable` is logged and the existing fail-closed
synchronous checks still apply. When acquisition stops the background thread
after at least one renewal/failure attempt, `acquire_keepalive` logs
`renewals`, `failures`, `last_ttl_seconds`, and an optional bounded
`last_error` (no secrets or fence output). See
`docs/production/ha-acquisition-keepalive-w258.md`.

After stopping the background thread and immediately before writing the final
primary lease state/`leader_ready`, the supervisor performs a final synchronous
`/v3/lease/keepalive` (requires returned TTL > 0) and linearizable
`verify_leader_and_term` ownership check; the final lease-state remaining TTL
is derived from the returned keepalive TTL (capped to `lease_ttl_ms`). Failure
goes through `fail_acquired` (`lease_expired_before_leader_ready`,
`lease_lost_before_leader_ready`, `leader_key_lost_before_leader_ready`, or
`leader_verify_failed`), writes standby/invalid state, fences local pgrust,
and revokes the lease instead of publishing `leader_ready`.

If etcd is unreachable/partitioned or lease renewal fails during a blocking
fence/promotion wait, the etcd acquisition lease can still expire. During
fencing the failure occurs before `record_last_leader`, so `last_leader` still
points at the old leader and the next higher-term attempt fences the old
leader again. After `record_last_leader`, the final pre-`leader_ready`
keepalive/leader-term verification fails closed and fences local aux;
`last_leader` restoration remains best-effort when its CAS is still valid.
External fence timeout/nonzero still produces `FENCE_UNCONFIRMED` regardless
of keepalive. Size `lease_ttl_seconds` above expected etcd/fence/promote delays
plus margin so renewal can succeed (liveness, not safety);
`pgrust-ha check` still reports `fencing_timeout_may_outlive_lease_ttl` and the
plan warning when `fencing_timeout_seconds >= lease_ttl_seconds`. The W254 lab
intentionally exercised a fence longer than the 8 s TTL and verified repeated
`FENCE_UNCONFIRMED` fail-closed retries until fencing was allowed to succeed
(`docs/production/ha-fault-injection-live.md`); background acquire keepalive
was added later in W258 and has offline fake-etcd/mock-aux tests only.

On leader loss the supervisor writes standby/invalid lease state, queries aux
status for the current epoch, sends aux `POST /v1/fence` with `fenced:true` and
the epoch/incarnation, revokes its etcd lease best-effort, and clears leadership
before returning to the follower loop.

Followers poll leader/term linearly; on an observed term increase they write
standby state with the observed term/epoch and remaining 0, and fence a stale
local `primary` via aux `POST /v1/fence` (`fenced:true`). If etcd is unreachable
or keys are corrupt/malformed, they write standby/invalid state and fence a
stale local primary. No promotion can happen without an acquired lease and
confirmed fence.

### aux API usage

- `GET /v1/status` — role, fenced, epoch, identity.incarnation (+ optional term);
  status/epoch/incarnation are required/validated so malformed responses fail.
- `GET /v1/role` — supported by the client (role, term, timeline, fenced,
  incarnation).
- `POST /v1/fence` — JSON `{"fenced": bool, "epoch": u64, "incarnation": str,
  "reason": str}`; non-2xx/malformed/mismatched response is failure.
- `POST /v1/promote` — JSON `{"epoch": u64, "incarnation": str,
  "expected_term": u64, "wait_seconds": u64}`; only `promoted:true` plus a
  subsequent status showing `role=primary`/`fenced=false` counts as success.

## Signals, shutdown and logging

SIGTERM/SIGINT set a cooperative stop flag (async-signal-safe handler). On exit
the supervisor: revokes the etcd lease if leader, fences local pgrust via aux
`fenced:true` if primary/leader, writes standby/invalid lease state
(`lease_remaining_ms=0`), sends watchdog `STOPPING=1`, logs a structured JSON
summary and exits 0. Shutdown is idempotent.

Logs are JSON lines to stderr with `ts_unix_ms`, `level`, `component`,
`cluster_id`, `node_id`, `action`, and relevant `role`, `term`, `epoch`,
`leader`, `fence_result`, and bounded error text. Auth passwords/tokens, TLS
key material and raw fencing command stdout/stderr are never logged.

## systemd watchdog deployment example

`watchdog_notify=true` with `NOTIFY_SOCKET` set sends `READY=1` after initial
standby-state setup and client/tool validation, `WATCHDOG=1` after each loop
iteration, and `STOPPING=1` on exit. Filesystem notify sockets and Linux `@`
abstract sockets are supported (abstract sockets require Linux).

```ini
[Unit]
Description=pgrust etcd-backed HA supervisor
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
NotifyAccess=main
ExecStart=/usr/local/bin/pgrust-ha run --config /etc/pgrust/ha-supervisor.json
Restart=on-failure
RestartSec=2
# WATCHDOG=1 is sent on each poll loop; keep this > poll_interval_ms + jitter.
WatchdogSec=5s
TimeoutStopSec=20s
# Optional hardening (adjust TLS/lease-state paths):
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=full
ProtectHome=yes
ReadOnlyPaths=/etc/pgrust
ReadWritePaths=/var/lib/pgrust

[Install]
WantedBy=multi-user.target
```

This watchdog only observes the supervisor process loop. It is **not** a
hardware watchdog and does not power-cycle a node. Production-grade HA still
requires a real operator-supplied fencing provider (IPMI/PDU/cloud instance
fence or equivalent STONITH/out-of-band mechanism) behind `fencing_command`;
the in-tree command runner is only the execution/timeout/fail-closed seam.
No SI or safety-integrity claim is made.

## Validation and tests

- `cargo test --locked --offline -p pgrust_ha_supervisor`: **33 integration
  tests** (config/lease 5, etcd client 4, fencing/watchdog 4, leadership 16,
  aux TLS/CLI 4). Coverage includes strict config validation and permissions,
  atomic mode-0600 lease state and symlink rejection, fake etcd JSON shapes
  including chunked keepalive and string int64s, auth token reuse/re-auth,
  endpoint failover/timeouts/malformed responses, CAS conflict, monotonic term
  across lease expiry, follower term observation/fencing, keepalive and lost
  leader-key step-down, ambiguous txn fail-closed, FENCE_UNCONFIRMED no-promote
  with `last_leader` ordering/fail-closed retry under lease expiry during
  fencing, local-primary/old-leader cases, promotion
  failure/timeout fencing, acquisition lease keepalive during blocking
  fence/promotion wait with final `leader_ready` lease/leader re-verification
  and fail-closed lease/lost-leader-key regressions (W258), shutdown
  idempotence, direct-argv fencing env/timeout
  with secret-free logs, watchdog notify (filesystem + Linux abstract), real
  mTLS aux client handshake/hostname/client-cert rejections, and CLI
  `check`/`run --once`/SIGTERM graceful shutdown over a real TLS aux server.
- `cargo clippy --locked --offline -p pgrust_ha_supervisor --all-targets -- -D
  warnings` and `cargo fmt --check` pass.
- `cargo xtask check workspace-deps --enforce` passes; `security-ratchet`
  passes with no increase for the new crate (and one net `unsafe` reduction in
  `libpq_pqsignal`).
- JSON field shapes for lease grant/keepalive (chunked `{"result":...}`),
  revoke, range, CAS txn, and auth authentication were checked against a real
  disposable etcd **v3.5.17** container over its HTTP/JSON gateway, including an
  authenticated client smoke of the committed `EtcdClient`; automated tests are
  offline against a fake etcd server with the observed shapes.

## W257: HA lease observability in instance aux metrics/alerts

- `instaux/src/ha.rs` exposes a read-only `LeaseStatus` snapshot (`valid`,
  `block`, `role`, `term`, `epoch`, `remaining_ms`, `wall_remaining_ms`) for
  `/v1/status` `ext.ha_lease_*`, native `/metrics`
  `pgrust_instance_aux_ha_lease_*`, and the Python aux bridge; emitted only
  when `pgrust.ha_lease_file` is configured.
- Two new optional alert rules (`PgrustHALeaseInvalid`, `PgrustHALeaseExpiring`)
  and dashboard panels 65-67 cover the lease; supervisor/etcd metrics remain
  TODO. See `docs/production/ha-observability-w257.md`.

## W256: fencing/lease liveness note and pre-update cleanup

- `pgrust-ha check` now reports `fencing_timeout_may_outlive_lease_ttl` and
  adds a plan warning when `fencing_timeout_seconds >= lease_ttl_seconds`:
  a slow fence can outlive the acquisition lease (safety remains fail-closed
  higher-term retries, but liveness suffers). Runtime background keepalive
  during a blocking fence was not yet implemented in W256; it was added later
  in W258 (`docs/production/ha-acquisition-keepalive-w258.md`, offline
  fake-etcd/mock-aux tests only).
- Acquisition failure paths before `record_last_leader` (pre-update aux,
  local-primary, keepalive/verify failures) no longer attempt a redundant
  `last_leader` restore CAS (`restore=false`); pre-update `last_leader` is
  unchanged after the W254 ordering fix. Post-update failures still restore.

## Honest limitations / remaining gaps

- Not production-supported (`production_supported=false`); W250 and W254 did
  live multi-node lab failover/fault injection against a real 3-node etcd
  cluster with a hardened SSH process-fence adapter, but there is still no real
  IPMI/cloud/STONITH hardware fence integration, no SI certification, no
  long-duration HA soak, no hardware watchdog/power-loss qualification, and no
  hosted CI run recorded for this crate.
- Real etcd v3.5.17 JSON shapes were validated manually/with a local probe; the
  committed test suite uses a fake etcd server and does not spin up Docker/etcd.
  Real etcd TLS cluster / auth-enabled cluster failover is not exercised by the
  offline suite.
- W254 fixed the acquisition ordering so `last_leader` is **not** written by
  the acquire transaction; it is CAS-updated to the new candidate only after
  fencing is confirmed (or old leader was self/none) and leader/term/aux status
  are still valid. A `FENCE_UNCONFIRMED` leaves the real old leader in
  `last_leader`, so even if the acquisition lease expires during a slow fence
  (making a restore CAS moot) retries keep fencing the old leader and never
  promote. A post-update failure still restores `last_leader` best-effort when
  the leader/term CAS is still valid; operators should treat etcd
  durability/quorum and the fencing provider as part of the safety case.
- Fencing command correctness, credentials, audit logging and provider
  availability are operator responsibilities; the supervisor only enforces
  direct argv, safe env, timeout and fail-closed status handling.
- External fencing provider contract and reference Redfish/IPMI/SSH adapters
  (W252, offline fake-stub tests only) are documented in
  `docs/production/ha-fencing-providers.md`; no real BMC/hardware or cloud
  provider was live-validated.
- `pgrust-ha` requires the pgrust lease-gate/lease-state consumer (W247
  contract) in pgrust; it does not itself accept SQL or write WAL.
