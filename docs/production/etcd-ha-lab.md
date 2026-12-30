# Real 3-node etcd HA lab (W249)

Status: **lab infrastructure evidence, not a production HA claim**. A real
three-member etcd v3.5.37 cluster was installed on three dedicated x86_64 KVM
VPS (VPS1/VPS2/VPS3), secured with TLS/mTLS + etcd auth/RBAC and
peer-restricted firewall rules, validated from VPS3, failure-tested by
stopping one etcd process, and left running for subsequent pgrust HA live
integration. VPS4 (active soak) was not touched; the separate W246 soak later
completed as a clean 24 h 3,000-idle PASS (`soak-linux-results.md`); no
existing `/opt/pgrust-lab/{art,pg18}` data or services were modified.

Evidence (no passwords/private keys; public certs only):
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w249-etcd-lab/`.
Repo helpers: [`scripts/ha/etcd_lab_setup.sh`](../../scripts/ha/etcd_lab_setup.sh)
(node-local parameterized reference), [`scripts/ha/etcd_lab_validate.sh`](../../scripts/ha/etcd_lab_validate.sh)
(JSON gateway/auth/lease/txn/watch validation producing sanitized transcripts).
Both pass `bash -n` and `shellcheck`.

## Topology, version and hashes

| Node | Public IP | OS | etcd name | Client / peer |
| --- | --- | --- | --- | --- |
| VPS1 | 66.154.104.206 | Ubuntu 22.04.1 x86_64 | `vps1` | `https://66.154.104.206:{2379,2380}` |
| VPS2 | 203.88.126.217 | Ubuntu 24.04 x86_64 | `vps2` | `https://203.88.126.217:{2379,2380}` |
| VPS3 | 113.20.7.141 | Ubuntu 24.04 x86_64 | `vps3` | `https://113.20.7.141:{2379,2380}` |

- Official release: **etcd v3.5.37** (`etcd-io/etcd`, GitHub tag `v3.5.37`,
  published 2026-12-16), tarball `etcd-v3.5.37-linux-amd64.tar.gz` size
  23,437,162 B, SHA-256
  `0efac60d0d5546b1745a52856fd7d3317b1485a2b5f4abbed0f45a2d39cd8974`,
  matching the official release `SHA256SUMS` (verified before install; no
  unverified binary).
- Built version output: `etcd Version: 3.5.37`, Git SHA `2f2d50f`, Go
  `1.26.12` linux/amd64; `etcdctl 3.5.37`, API 3.5.
- Installed binaries identical on all three nodes under
  `/opt/pgrust-lab/etcd/bin/`: `etcd` SHA-256
  `03446c3e0c651037de66628ad174b684d247f64c50e93d861bb084f87fa949ef`,
  `etcdctl` SHA-256
  `d06209fcf50a3076b825e4b0821030707a377059c2aad63dacedc1ccefdd7b3a`.
- `initial-cluster-token: pgrust-etcd-ha-lab-w249-20261229`,
  `initial-cluster-state: new`, all three members voting (no learners);
  cluster ID `13619485818383021850`, leader `vps1`
  (`1357569876026101849`), raft term 5 at handoff. No apt/system service
  installs; etcd runs as unprivileged `pgrustlab` via `setsid`/`runuser`
  with data under `/opt/pgrust-lab/etcd/{data,logs}`.
- Handoff PIDs: vps1 `310500`, vps2 `229892`, vps3 `103581` (check
  `pgrep -u pgrustlab -x etcd`; PIDs change on restart).

## TLS / certs and auth model

CA (`CN=pgrust-etcd-lab-ca`, RSA-2048, 825 days, expires 2029-04-02 UTC)
signed per-node server and peer certs plus client certs. SANs on server and
peer certs: `DNS:localhost`, `IP:127.0.0.1`, and all three VPS public IPs.

Per-node files under `/opt/pgrust-lab/etcd/certs/` (owned `pgrustlab`, certs
0644, keys 0600; CA key only on vps1 under `secrets/ca.key` 0600):

| File | Subject / EKU | Use |
| --- | --- | --- |
| `ca.crt` | `CN=pgrust-etcd-lab-ca` | trusted CA for client + peer TLS |
| `server.crt/key` | `CN=etcd-vpsN`, EKU `serverAuth,clientAuth` | client port 2379 TLS (`--client-cert-auth=true`); `clientAuth` also needed for gateway self-dial |
| `peer.crt/key` | `CN=etcd-peer-vpsN`, EKU `serverAuth,clientAuth` | peer port 2380 mTLS (`--peer-client-cert-auth=true`) |
| `client.crt/key` | `CN=pgrust-controller`, EKU `clientAuth` | gRPC/etcdctl mTLS CN identity (etcd user `pgrust-controller`, `--no-password`, role `pgrust-ha`) |
| `gateway-client.crt/key` | **empty CN**, EKU `clientAuth` | JSON gateway `/v3/*` mTLS; identity comes from bearer token |
| `probe.crt/key` | `CN=w249-probe` | valid mTLS cert with no etcd auth user (negative probe only) |

Auth/RBAC enabled (`Authentication Status: true`, AuthRevision 11):
- `root` user / `root` role (admin; full access including outside `/pgrust/`),
  random password in `/opt/pgrust-lab/etcd/secrets/root.pw` (0600
  `pgrustlab`, present on all 3 nodes, never printed/logged/evidence).
- `pgrust` user with random password
  `/opt/pgrust-lab/etcd/secrets/pgrust.pw` (0600 `pgrustlab`, all 3 nodes),
  role `pgrust-ha` with readwrite prefix permission on `/pgrust/`
  (`[/pgrust/, /pgrust0)`). `/pgrust2/...` and `/pgrust` without slash are
  not allowed.
- `pgrust-controller` (`--no-password`) also has role `pgrust-ha`, mapped
  from `client.crt` CN over gRPC.
- Both password token (`/v3/auth/authenticate`, `Authorization: <token>` or
  `Authorization: Bearer <token>`) and mTLS CN auth work over gRPC. Root
  password token + mTLS gives admin. Unauthenticated/no-client-cert requests
  fail closed.

### etcd v3.5.37 auth + mTLS + JSON gateway findings (adjusted, documented)

1. **Non-empty CN rejected by `/v3/` gateway:** with auth + client-cert-auth
   enabled, `/v3/` requests whose mTLS client cert has a non-empty Subject CN
   are rejected with HTTP 400 `CommonName of client sending a request against
   gateway will be ignored and not used as expected` — even with a valid
   token. We therefore issue and use the separate **empty-CN**
   `gateway-client.crt/key` for JSON gateway; `client.crt` remains the
   gRPC/etcdctl CN identity and is intentionally rejected by the gateway.
2. **Gateway self-dial needs `clientAuth` EKU on server cert:** etcd's
   gateway dials the local gRPC endpoint using the client TLS server config.
   With server cert EKU `serverAuth` only, gateway calls returned HTTP 503
   `tls: bad certificate`. Per-node `server.crt` was reissued with EKU
   `serverAuth,clientAuth` and the cluster was rolling-restarted one node at
   a time (all healthy after each). Server cert CNs (`etcd-vpsN`) are not
   etcd auth users.
3. **Tokens:** default `--auth-token=simple` (TTL 300 s, not
   cryptographically signed). Tokens were accepted across all three members
   in tests; a single etcdctl run immediately after vps3 restart saw a
   transient `invalid auth token` during catch-up, so clients must
   re-authenticate on HTTP 401 / gRPC `Unauthenticated`. Production should
   configure JWT tokens with a shared signing key.

Remote runbook (all nodes): `/opt/pgrust-lab/etcd/README.lab.md`.

## Firewall (peer-restricted 2379/2380, SSH 22 unaffected)

- VPS1/VPS2 (default INPUT ACCEPT): iptables chain `PGRUST_ETCD_GUARD`
  jumped at INPUT rule 1 for `tcp dports 2379,2380`, containing
  `ACCEPT -i lo`, `ACCEPT -s` each of the three VPS public IPs, then `DROP`.
  Existing VPS1 `IN_BT` chain and all other ports untouched. Runtime-only
  (not persisted).
- VPS3 (ufw active, default deny incoming): six added rules allow
  `2379/tcp` and `2380/tcp` from each of the three VPS IPs
  (`comment pgrust-etcd-w249`); existing ufw rules untouched. These rules
  persist in `/etc/ufw/user.rules` until deleted.
- Verified from peer VPS3 to all three nodes on 2379/2380 (TCP + TLS); local
  non-peer probes timed out at TLS handshake and VPS1/VPS2 DROP counters
  incremented (4->10 / 2->8) across six probes; SSH 22 worked on all nodes.

Cleanup exact commands (also in remote README):
```bash
# VPS1 and VPS2
iptables -D INPUT -p tcp -m multiport --dports 2379,2380 -j PGRUST_ETCD_GUARD
iptables -F PGRUST_ETCD_GUARD
iptables -X PGRUST_ETCD_GUARD
# VPS3
for ip in 66.154.104.206 203.88.126.217 113.20.7.141; do
  for p in 2379 2380; do
    ufw --force delete allow proto tcp from "$ip" to any port "$p"
  done
done
```

## JSON gateway / auth / lease / txn / watch validation

Run from VPS3 as `pgrustlab` via `etcd_lab_validate.sh` against
`https://113.20.7.141:2379` with `gateway-client.crt/key` + `pgrust.pw`
(root token for admin probe only); **24/24 PASS**:
- `/v3/auth/authenticate` -> token; `/v3/kv/put` + `/v3/kv/range` base64
  key/value exact match; token works raw and `Authorization: Bearer`.
- `/v3/kv/txn` CAS: create leader with `create_revision=0` on existing key
  fails (`succeeded` omitted/false) with current leader in failure range;
  create on fresh key succeeds; term-2 update with `mod_revision` succeeds;
  stale `mod_revision` fails and returns term 2 unchanged.
- `/v3/lease/grant` + lease-attached put + `/v3/lease/keepalive` refresh;
  after 8 s wait attached key deleted (count 0); TTL 300 lease +
  `/v3/lease/revoke` deletes attached key (count 0).
- `/v3/watch` bounded 6 s stream got `created:true` then two PUT events with
  correct key/value/revisions (`json-api/18-watch-events.jsonl`).
- Negatives: put/range outside `/pgrust/` HTTP 403; `/pgrust2/` boundary
  403; empty-CN cert with no token HTTP 400 `user name is empty`; wrong
  password HTTP 400 without token; no client cert TLS failure (curl rc56);
  non-empty CN via gateway HTTP 400; root token admin outside `/pgrust/`
  succeeds.
- gRPC/etcdctl matrix: cert-only CN identity allowed inside `/pgrust/`,
  denied outside; cert + pgrust password inside OK/outside denied; wrong
  password `invalid user ID or password`; unregistered probe cert denied;
  no client cert TLS `certificate required`; root password CRUD outside OK.
- Cross-node: token from vps3 worked via all three public endpoints;
  response member IDs confirm each endpoint served requests.
- Hashes, full transcripts, TLS cert inspection and auth-negative logs are
  in the evidence directory (`version-hashes.txt`, `tls/`, `logs/`,
  `json-api/`, `auth-negatives/`, `SUMMARY.txt`).

Quick supervisor use (paths only; no secrets in docs):
- gRPC/etcdctl: endpoints all three `https://IP:2379`, CA `certs/ca.crt`,
  mTLS client `certs/client.crt` + `certs/client.key` (user
  `pgrust-controller`, rw `/pgrust/`); or add username `pgrust` + password
  from `secrets/pgrust.pw` (token over mTLS). Admin: `root` + `secrets/root.pw`.
- JSON gateway: CA `certs/ca.crt`, `certs/gateway-client.crt` +
  `gateway-client.key` (empty CN), obtain token from
  `/v3/auth/authenticate` with `pgrust.pw`, use keys under `/pgrust/`.
- `/pgrust/` is empty at handoff (test keys deleted); cluster 3/3 healthy,
  auth enabled, firewall active.

## Quorum / failure test

Stopped only the vps3 etcd process (SIGTERM, old pid 100990); SSH remained
operational and ports 2379/2380 had no listener. On remaining vps1+vps2:
`etcdctl endpoint health` healthy rc0 (`--cluster` rc1 reporting vps3
unhealthy/deadline), linearizable JSON put via vps1 HTTP 200 and read via
vps2 returned exact value; lease grant via vps1 + attached put via vps2 +
keepalive via vps1 + revoke via vps2 all HTTP 200 and key absent after
revoke; etcdctl to stopped vps3 rc2 connection refused; gateway curl rc7
connection refused. Restarted vps3 (new pid 103581); all 3 healthy, member
list 3/3 started; vps3 read the key written while it was down and its new
write was read from vps1 and vps2. Only one-node process failure tested; no
2-node/no-quorum or firewall-partition quorum test.

## Reusable helpers and cleanup

`scripts/ha/etcd_lab_setup.sh` (node-local, no embedded IPs/passwords/keys;
override `--prefix/--owner/--group` and pass peers/paths/token as flags;
supports `--dry-run`) implements install (SHA-256 checksum verification
against official `SHA256SUMS`), CA/cert issuance (including `--empty-cn`),
config rendering, start/stop/status, iptables/ufw apply/cleanup, idempotent
auth bootstrap (creates secret files mode 0600 without printing), and
cleanup. Verified offline: `bash -n`, `shellcheck`, and dry-run/CA/cert/
config/idempotence checks in a temp directory (see evidence).

`scripts/ha/etcd_lab_validate.sh` runs the 24-check JSON gateway/auth/lease/
txn/watch validation and writes sanitized transcripts; `--help` documents
flags. Neither script was wired into CI lanes.

Remote cleanup (only after integration is done): delete firewall rules above,
`kill -TERM "$(pgrep -u pgrustlab -x etcd)"` on all three nodes, then
optionally `rm -rf /opt/pgrust-lab/etcd` on each node (never touch
`/opt/pgrust-lab/art` or `/opt/pgrust-lab/pg18`). iptables rules are
runtime-only; VPS3 ufw rules persist until deleted. No systemd unit was
installed; reboots leave etcd stopped.

## Caveats / open gaps

- Lab only: one VPS per member, no multi-region/latency/DNS switchover, no
  24h soak/high-load, no reboot/power-loss persistence (no systemd unit; VPS1/2
  iptables runtime only; VPS3 ufw persistent).
- Quorum: only one-node process stop tested; no two-node-loss/no-quorum test
  and no separate firewall partition test.
- Auth tokens default `simple` (unsigned, 300 s TTL, re-auth on 401);
  no JWT config, cert rotation/CRL/revocation, HSM/KMS; CA key lives on VPS1
  filesystem.
- JSON gateway requires empty-CN client cert + token and server cert with
  `clientAuth` EKU under auth+mTLS in v3.5.37; documented and configured.
- pgrust supervisor/pgrust live integration against this cluster is not part
  of W249; cluster is left running for that follow-up. etcd is a coordination
  dependency, not pgrust consensus; pgrust HA production status unchanged.
- VPS4 untouched; no existing VPS services/data modified.
