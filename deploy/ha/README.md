# pgrust HA deployment artifacts (W251)

Status: **experimental / not production-supported** (`production_supported=false`).
These files deploy the existing W247/W248/W250 HA stack: the pgrust built-in
lease gate (`pgrust.ha_lease_file`), the `pgrust-ha` etcd supervisor, and an
operator-provided external fencing command. They do not implement an etcd
cluster, a fencing provider, consensus, or a hardware watchdog. See the
packaged runbook
[`docs/runbooks/ha-production-deployment.md`](../../docs/runbooks/ha-production-deployment.md).
Repo-only design and live-lab records (`docs/production/etcd-ha-supervisor.md`,
`docs/production/etcd-ha-live.md`, `docs/production/etcd-ha-lab.md`) are not
included in release tarballs; consult a repository checkout for those.

| File | Purpose |
|---|---|
| `pgrust-ha.service` | Hardened systemd `Type=notify` unit for `/opt/pgrust/bin/pgrust-ha run --config /etc/pgrust/ha-supervisor.json`; `WATCHDOG=1`/`READY=1`/`STOPPING=1`, `WatchdogSec=45s`, `Restart=on-failure`, owner-only state/config assumptions. |
| `pgrust-ha-supervisor.json.example` | Placeholder `pgrust-ha-supervisor-config-v1` JSON (all required fields, no secrets; auth password referenced by path only). Install as `/etc/pgrust/ha-supervisor.json`, mode 0600 owner `postgres`, replace hosts/paths, then run `pgrust-ha check --config /etc/pgrust/ha-supervisor.json`. |
| `pgrust.ha.conf.example` | pgrust GUC fragment (`pgrust.instance_aux=on` mTLS, cluster/instance/incarnation, `pgrust.ha_lease_file`, safety margin) with required permissions/ownership notes and `include_if_exists` guidance. Install as `/etc/pgrust/postgresql.ha.conf` (root:postgres 0640) and include from `postgresql.conf`. |
| `../../scripts/ha/check_ha_units.sh` | Static validation, installed-state permission/config checks, and dry-run-friendly install helper for these artifacts. |
| `../../scripts/ha/test_ha_systemd_units.sh` | Offline tests (host/container) plus optional disposable real-systemd live drill (`--live-container --pgrust-ha-bin FILE`). |

## Quick install order

1. Provision a 3+ member etcd cluster (TLS/mTLS + auth/RBAC; see the W249
   runbook in `docs/production/etcd-ha-lab.md` for a lab reference, not a
   production etcd guide). Ensure the supervisor's etcd gateway client cert
   is an **empty-CN** cert when auth + `client-cert-auth` are enabled (etcd
   v3.5 rejects non-empty CN on `/v3/` gateway requests), and issue the
   `pgrust.instance_aux` mTLS server/client certs with client identity
   `pgrust-controller` (or set `pgrust.instance_aux_admin_identities` to the
   client cert SAN).
2. Create the `postgres` account and `/opt/pgrust` release tree including
   `/opt/pgrust/bin/pgrust-ha`. Create `/etc/pgrust/tls` and
   `/etc/pgrust/secrets` with the permissions described in
   `pgrust.ha.conf.example`.
3. Install the `pgrust` unit, `/etc/pgrust/postgresql.ha.conf` (unique
   `cluster_id`/`instance`/`incarnation`/lease path per node) and the
   supervisor config `/etc/pgrust/ha-supervisor.json` (owner `postgres`,
   mode 0600). Install the external fencing provider executable at the
   configured absolute path.
4. If using systemd units, run
   `scripts/ha/check_ha_units.sh --install --apply` (or copy the three files
   manually per the unit header) and `pgrust-ha check --config
   /etc/pgrust/ha-supervisor.json` on each node. Start `pgrust.service`
   first, then `pgrust-ha.service`. Check `systemctl status`, `journalctl -u
   pgrust-ha` JSON logs, `pgrust-ha-lease-v1` state file, and aux `/v1/status`
   before allowing client traffic.
5. Configure host watchdog hardware/systemd (`RuntimeWatchdogSec=`,
   `RebootWatchdogSec=`) and a real out-of-band fencing provider (below).

## Fencing command contract and example usage

`pgrust-ha` executes `fencing_command` as a direct argv array (`Command`, no
shell) with a cleared environment containing only:

- `PGRUST_FENCE_NODE` — old leader node id to fence
- `PGRUST_FENCE_TERM` — old leader term
- `PGRUST_FENCE_NEW_TERM` — new term being acquired
- `PGRUST_FENCE_CLUSTER` — cluster id
- `PGRUST_FENCE_REASON` — e.g. `failover`

The provider's stdin/stdout/stderr are discarded (raw output never reaches
logs). Exit `0` within `fencing_timeout_seconds` means **confirmed**; nonzero,
signal, timeout, missing/non-executable path, or spawn failure is
`FENCE_UNCONFIRMED`, and the supervisor fails closed (does not promote, tries
to restore `last_leader`, revokes the lease, writes standby state). The unit
runs the provider as `User=postgres` with `NoNewPrivileges=true` and empty
capabilities, so the provider must be a normal unprivileged executable (for
example an IPMI/Redfish/cloud API client reading an owner-only credential file
or an already-authenticated BMC CLI). Do not put credentials in argv, the JSON
config, the unit, or environment files.

A provider (owned outside this worker by W252 under `scripts/ha/fence_provider_*`)
must be idempotent for an already-powered-off/absent node, must actually
remove the old node's ability to reach shared storage or accept writes
(power-off/STONITH/instance stop/quorum fence, or a verified network/storage
isolator), and must fail nonzero if unconfirmed. Example invocation contract:

```bash
# Placeholder contract only; install a real provider executable and point
# fencing_command[0] at it in /etc/pgrust/ha-supervisor.json.
# pgrust-ha invokes: /opt/pgrust/bin/pgrust-fence-provider --node
# with PGRUST_FENCE_NODE/TERM/NEW_TERM/CLUSTER/REASON in the environment;
# exit 0 only after the old node is confirmed fenced/off.
```

**Not production fencing:** the W250 lab used an SSH command to a peer running
`pkill -KILL -u pgrustlab -x postgres`. That relies on shared SSH keys and
management-network reachability, kills only a userspace process (storage can
still be writable by a hung/kernel-stuck node), and is not STONITH/IPMI/cloud
fencing. Do not deploy it as a production fencing provider.

## Hardware/systemd watchdog guidance

The `pgrust-ha.service` `WatchdogSec=45s` only observes the supervisor's poll
loop; if it fires, systemd restarts the supervisor unit, it does **not**
reboot or power-cycle the node. For production, configure the host watchdog
separately (requires a supported `/dev/watchdog` device/driver):

```ini
# /etc/systemd/system.conf.d/10-pgrust-watchdog.conf
[Manager]
RuntimeWatchdogSec=30s
RebootWatchdogSec=10min
# ShutdownWatchdogSec=10min
```

Verify with `systemctl show -p RuntimeWatchdogUSec,RebootWatchdogUSec` and
`ls -l /dev/watchdog*`. The kernel watchdog must be loaded and fed by PID 1;
`softdog` is useful for lab only. Hardware watchdog reboot is still not a
substitute for an independent fencing decision: the new leader must confirm
the old node is fenced via `fencing_command` before promotion, because a node
can hang with interrupts disabled, lose power without rebooting, or retain
access to shared storage/IPs.

## Validation

```bash
scripts/ha/check_ha_units.sh
scripts/ha/test_ha_systemd_units.sh
# Optional disposable privileged Docker systemd 257 live drill (works with a
# Linux amd64/arm64 pgrust-ha binary matching the container platform):
scripts/ha/test_ha_systemd_units.sh --live-container --pgrust-ha-bin /path/to/pgrust-ha
```

These checks are static/offline plus an optional local disposable container
drill. They do not validate real BMC/cloud fencing, hardware watchdog
power-off, multi-fault-domain etcd placement, SI certification, or production
soak; pgrust HA remains `production_supported=false`.
