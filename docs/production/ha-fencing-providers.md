# External Fencing Provider Contract and Adapters (W252)

Status: **contract v1 + reference adapters, offline-stub validated only**.
`pgrust-ha` remains experimental / `production_supported=false`. No real
Redfish BMC, IPMI BMC, power distribution unit, cloud API, or STONITH hardware
was validated in W252; all adapter tests use local fake `curl`, `ipmitool`, and
`ssh` stubs. Fencing-provider correctness, authorization/dual control, audit
retention, management-network isolation, credential lifecycle, and any safety
integrity (SI) / STONITH certification are operator-owned and are **not**
provided or claimed by this repository.

## 1. Supervisor hook contract

The `pgrust-ha` supervisor (`crates/bin/ha_supervisor/src/fence.rs`) executes
`fencing_command` as a direct `argv` list (`std::process::Command`), never via
a shell, with `env_clear()` and **only** these environment variables:

| Variable | Meaning |
|---|---|
| `PGRUST_FENCE_CLUSTER` | cluster identifier from supervisor config |
| `PGRUST_FENCE_NODE` | old-leader node identifier to fence |
| `PGRUST_FENCE_TERM` | old term (unsigned decimal) |
| `PGRUST_FENCE_NEW_TERM` | new term being acquired (unsigned decimal) |
| `PGRUST_FENCE_REASON` | bounded reason string (for example `failover`) |

Provider stdin is `/dev/null`; stdout and stderr are discarded by the
supervisor. A provider must therefore:

- Accept its config path in `argv`, for example
  `["/opt/pgrust/scripts/ha/fence_provider_redfish.sh", "--config", "/etc/pgrust/ha/fence-providers.json"]`.
  The supervisor validates that `fencing_command[0]` is an executable regular
  file at an absolute path; the config path and any provider script paths must
  also be absolute.
- Read the five `PGRUST_FENCE_*` variables and fail closed if any is missing,
  malformed, or contains control characters/unsafe identifiers. Unknown
  node/cluster mappings fail closed without contacting a BMC/host.
- Exit `0` **only after confirmed fencing** (target power state confirmed off,
  or process confirmed absent). Nonzero, signal, or timeout produces
  `FENCE_UNCONFIRMED` in the supervisor and no promotion.
- Be idempotent when the target is already off/absent: return `0` only after
  verifying that state rather than treating an already-off reset/power action
  error as failure.
- Use bounded internal timeouts (`request_timeout_seconds`,
  `verify_timeout_seconds`, polling intervals, native tool timeouts) that stay
  inside the supervisor's `fencing_timeout_seconds` budget. Recommended:
  configure `fencing_timeout_seconds` greater than
  `request_timeout_seconds + verify_timeout_seconds` plus margin (for example
  supervisor `45`, provider request `10`, verify `30`). The supervisor kills a
  timed-out provider and treats it as unconfirmed.
- Emit no secrets on stdout/stderr and ideally no output on success. Raw
  provider output is never logged by the supervisor; the adapters in
  `scripts/ha/` print only sanitized error text to stderr.
- Never rely on ambient environment for paths, tools, or credentials beyond
  the config file. Under the supervisor's `env_clear()` environment,
  `scripts/ha/fence_provider_lib.sh` sanitizes `PATH` (drops empty/`.` entries
  and supplies a safe default when unset). Optional tool overrides are config
  fields (`curl_bin`, `ipmitool_bin`, `ssh_bin`) accepting a command name or an
  absolute executable path; missing tools fail closed.

Exit codes used by the reference adapters: `0` confirmed fence/help, `1`
unconfirmed fence or config/runtime/validation failure, `2` CLI usage error.
The supervisor treats any nonzero as `FENCE_UNCONFIRMED`.

## 2. Config schema and file security

The config file is a regular non-symlink file owned by the running user with
mode exactly `0600`, size `1..=65536` bytes, at an absolute path with no
empty/`.`/`..` components. Both a JSON object and simple `key=value` lines are
accepted. Unknown fields, duplicate `key=value` fields, control characters,
wrong JSON types, unknown providers, and missing/unknown cluster/node mappings
fail closed. Secrets are referenced **only by file path**; raw password/token/
private-key fields are unknown fields and are rejected.

JSON schema (`pgrust-ha-fencing-providers-v1`); see
`scripts/ha/fence-providers.example.json` for placeholders across all three
providers:

```json
{
  "schema": "pgrust-ha-fencing-providers-v1",
  "providers": {
    "redfish": {
      "username": "fence-bot",
      "password_file": "/etc/pgrust/ha/secrets/redfish-password",
      "ca_file": "/etc/pgrust/ha/tls/bmc-ca.crt",
      "insecure_tls": false,
      "reset_type": "ForceOff",
      "request_timeout_seconds": 10,
      "verify_timeout_seconds": 30,
      "poll_interval_seconds": 2,
      "clusters": {
        "prod-main": {
          "nodes": {
            "prod-main-1": {
              "endpoint": "https://bmc1.example.invalid",
              "system_id": "/redfish/v1/Systems/1"
            }
          }
        }
      }
    }
  }
}
```

`key=value` format (`scripts/ha/fence-providers.example.conf`): one provider
per file with `schema=`, `provider=`, provider settings as flat keys, and node
mappings as `node.<cluster>/<node>.<field>=<value>`:

```text
schema=pgrust-ha-fencing-providers-v1
provider=redfish
username=fence-bot
password_file=/etc/pgrust/ha/secrets/redfish-password
ca_file=/etc/pgrust/ha/tls/bmc-ca.crt
insecure_tls=false
reset_type=ForceOff
node.prod-main/prod-main-1.endpoint=https://bmc1.example.invalid
node.prod-main/prod-main-1.system_id=/redfish/v1/Systems/1
```

### 2.1 Provider settings and node fields

| Provider | Settings (defaults) | Node mapping fields |
|---|---|---|
| `redfish` | required `username`, `password_file`; optional `ca_file` (system trust if omitted), `insecure_tls` (`false`), `reset_type` (`ForceOff` or `PowerOff`, default `ForceOff`), `request_timeout_seconds` (default `10`, range `1..=60`), `verify_timeout_seconds` (default `30`, range `1..=300`), `poll_interval_seconds` (default `2`, range `1..=30`), `curl_bin` (default `curl`) | required `endpoint` (`https://` origin only, no userinfo/path/query/fragment/whitespace), required `system_id` (`/redfish/v1/Systems/...`, safe path segments, no traversal) |
| `ipmi` | required `username`, `password_file`; `interface` must be `lanplus` (default/only accepted value), `cipher_suite` (default `17`, range `0..=17`), `power_action` must be `off` (default/only accepted value), `request_timeout_seconds` (`10`, `1..=60`), `verify_timeout_seconds` (`30`, `1..=300`), `poll_interval_seconds` (`2`, `1..=30`), `ipmitool_bin` (default `ipmitool`) | required `host` (hostname/IPv4/IPv6, safe allowlist; no leading `-`) |
| `ssh` | required `user`, `identity_file`, `known_hosts_file`, `process_user`, `process_name`; `request_timeout_seconds` (`10`, `1..=60`), `connect_timeout_seconds` (`5`, `1..=60`), `verify_timeout_seconds` (`30`, `1..=300`), `poll_interval_seconds` (`2`, `1..=30`), `ssh_bin` (default `ssh`) | required `host` (hostname/IPv4/IPv6, no leading `-`), optional `port` (`22`, `1..=65535`) |

Identifiers (`cluster`, `node`, remote `user`, `process_user`, `process_name`,
SSH `user`) are restricted to `[A-Za-z0-9._-]` with bounded lengths, no
control characters, and no leading `-` for command-line/remote identifiers.
Redfish `system_id` segments are allowlisted and reject `.`/`..`.

### 2.2 Credential and trust files

- **Password files** (`redfish.password_file`, `ipmi.password_file`) and SSH
  **identity files** must be absolute, non-symlink, regular, owned by the
  current effective user, mode exactly `0600`, non-empty, and bounded (max
  64 KiB). Password files are read for their first line (CRLF stripped,
  non-empty, no NUL/control characters, max 4096 bytes). SSH identity file
  content is never read or logged by the adapter; only its path is passed to
  `ssh`.
- **Trust files** (`redfish.ca_file`, `ssh.known_hosts_file`) must be
  absolute, non-symlink, regular, non-empty, bounded, owned by the current user
  or root, and not group/world writable. A permissive (`0666`) or symlinked
  trust file fails closed.
- Config, password, and identity files are re-validated on every invocation.
  Rotation is therefore a file replacement followed by the next fence call; no
  provider daemon caches secrets. Operators should rotate atomically (write a
  new `0600` non-symlink temp file in the same directory, fsync, rename, and
  remove old material) and keep BMC/SSH audit trails for credential changes.
  The adapters do not rotate or provision credentials themselves.

## 3. TLS, host-key, and transport requirements

### 3.1 Redfish (`fence_provider_redfish.sh`)

- The endpoint must be `https://` only (plain HTTP is rejected). `curl` is
  invoked with `--proto "=https"`, `--tlsv1.2`, `--max-time`/
  `--connect-timeout`, `--max-filesize`, `-g`, and no redirect following.
- Certificate verification is on by default: with `ca_file` configured,
  `--cacert <file>` is passed; with no `ca_file`, curl's system trust store is
  used. There is no blanket verification bypass.
- `insecure_tls=true` is an explicit **lab-only opt-in** (`false` by default)
  that adds `--insecure` and must never be used in production. Setting it in
  config is visible to reviewers; no environment variable can silently enable
  it.
- Basic-auth credentials are supplied to curl via a stdin config
  (`-K -`), never `--user`/`-u` argv. The constructed `user = "..."` line is
  escaped for backslash/quote and piped from a shell builtin; no temp file
  holds the credential. The password file is read into a shell variable only
  for the pipeline and unset immediately afterward.
- Fail-closed behavior: initial `GET` must return HTTP 200 and a valid JSON
  object with a known `PowerState` (`Off`, `On`, `PoweringOn`, `PoweringOff`,
  `Paused`). `Off` returns `0` idempotently without reset. Otherwise POST
  `{"ResetType":"<ForceOff|PowerOff>"}` to
  `<endpoint><system_id>/Actions/ComputerSystem.Reset`; 2xx is accepted,
  4xx/3xx fails immediately, and transport/5xx/429 is followed by bounded
  `GET` polling within `verify_timeout_seconds`. Only `PowerState` exactly
  `"Off"` confirms success; malformed JSON, unknown state, HTTP errors, or
  timeout fail nonzero. The response body is never printed.

### 3.2 IPMI (`fence_provider_ipmi.sh`)

- Invokes `ipmitool -I lanplus -H <host> -U <user> -C <cipher_suite> -E`.
  Plaintext `lan` is refused. `-E` makes ipmitool read `IPMI_PASSWORD` from the
  environment.
- `IPMI_PASSWORD` is set only in the `ipmitool` child process environment for
  each call (`IPMI_PASSWORD=<pw> ipmitool ...`), never in provider argv,
  temp files, stdout, stderr, or logs.
- Initial `chassis power status` must report exactly `Chassis Power is off`
  (returns `0` idempotently) or `Chassis Power is on`; anything else is
  indeterminate and fails closed. When on, `chassis power off` is issued and
  `chassis power status` is polled until `Chassis Power is off` within
  `verify_timeout_seconds`. If the power-off call fails or times out, polling
  still confirms the actual state; only confirmed off exits `0`. Each
  `ipmitool` call is bounded by `request_timeout_seconds` in addition to
  `verify_timeout_seconds`.

### 3.3 SSH process fencing (`fence_provider_ssh.sh`)

- This adapter is a hardened replacement for the W250 lab
  `ssh ... pkill -KILL -u pgrustlab -x postgres` command. It is **process
  fencing only**, not node power/STONITH fencing: the host remains running and
  network-reachable, so a compromised host, denied SSH access, or a process
  that escapes the configured user/name can defeat it. Use BMC/Redfish/IPMI or
  operator-owned cloud/power fencing for real STONITH.
- It invokes `ssh` with `-F /dev/null`, `-n -T -x -a`, and strict options:
  `BatchMode=yes`, `StrictHostKeyChecking=yes`,
  `UserKnownHostsFile=<configured known_hosts>`,
  `GlobalKnownHostsFile=/dev/null`, `IdentitiesOnly=yes`,
  `IdentityFile=<configured identity>`, `PreferredAuthentications=publickey`,
  `PasswordAuthentication=no`, `KbdInteractiveAuthentication=no`,
  `ConnectTimeout=<connect_timeout_seconds>`, `ConnectionAttempts=1`,
  `ServerAliveInterval=5`, `ServerAliveCountMax=2`, `LogLevel=ERROR`,
  `ControlMaster=no`, `ControlPath=none`, `PermitLocalCommand=no`,
  `ForwardAgent=no`, `ClearAllForwardings=yes`, `RequestTTY=no`,
  `-p <port>`, `-l <user>`, `<host>`.
- The configured `known_hosts_file` is required (non-symlink,
  non-group/world-writable); there is no `StrictHostKeyChecking=no` or
  `UserKnownHostsFile=/dev/null` bypass. Host keys must be provisioned and
  updated by the operator.
- Remote commands interpolate only allowlist-validated identifiers:
  `pkill -KILL -u <process_user> -x <process_name>` and
  `pgrep -u <process_user> -x <process_name>`. The verify command prints
  `present` or `absent`; only exact `absent` confirms success. Remote
  `pkill` returning nonzero (for example already absent) is tolerated because
  confirmation comes from `pgrep`; authentication/connection failures,
  remote `127` (missing tool), malformed output, or timeout fail closed.
  `pkill`/`pgrep` must exist on the remote host; missing remote tooling fails
  closed.

## 4. Errors, logging, and secrets

- No adapter writes password, token, private-key, or credential-file content
  to stdout, stderr, argv, temp files, or logs. Provider stdout is silent on
  success and on handled failure; stderr contains a generic sanitized message
  (for example `Redfish reset not confirmed Off within 30s`).
- Raw tool stdout/stderr (curl/ipmitool/ssh) is never echoed. Temporary
  directories are created with `mktemp -d` under `umask 077`; curl response
  bodies and tool outputs live only in that private temp directory and are
  removed on exit/signal. Curl auth config is piped via stdin, not written to
  a temp file.
- The supervisor logs only `fence_result=confirmed` or a bounded
  `unconfirmed:...` summary; operators must collect BMC/IPMI/Redfish/SSH
  audit logs separately. There is no built-in dual-control approval or audit
  sink in the provider contract.

## 5. Tests and validation status

- Offline suite: `scripts/ha/test_fence_providers.sh` (**188 passed / 0
  failed** on the host and in a disposable `postgres:18 --network none`
  container) uses fake `curl`, `ipmitool`, and `ssh` stubs
  (`scripts/ha/fixtures/fake_curl.sh`, `fake_ipmitool.sh`,
  `fake_ssh.sh`) and temp dirs. It covers the `PGRUST_FENCE_*` env contract
  (including `env -i` with
  only supervisor env vars and an absolute tool path), missing/unknown
  node/cluster, config/symlink/0666/0644/secret permission failures, JSON and
  `key=value` parsing, unknown/duplicate/raw-secret fields, argument-injection
  attempts, Redfish reset/verify/poll/error/timeout/idempotent paths and
  `--insecure` opt-in, IPMI status/power-off/verify/error/timeout/idempotent
  paths and `-E` env password delivery, SSH strict options/kill+verify/timeout
  paths, and a canary sweep proving no password or private-key content appears
  in captured argv/logs/output. No real BMC/Redfish/IPMI/SSH host was used,
  and no cloud provider adapter (AWS/GCP/Azure/OpenStack/etc.) is included.
- `bash -n` and `shellcheck` are clean for the new scripts; `verify-all.sh`
  and workflows were intentionally not edited in W252 (main agent wires the
  lane later). The `pgrust-ha` Rust crate unit/integration tests already cover
  the supervisor fence runner (`PGRUST_FENCE_*` env, timeout, fail-closed
  statuses); W252 did not add a live Rust integration run.

## 6. Production caveats and operator-owned responsibilities

- **Not production-supported:** `production_supported=false` remains in force.
  These adapters are reference implementations validated against stubs only.
  No real BMC/IPMI/Redfish/cloud/hardware fencing path, management network
  segmentation, power-loss/partition drill, or SI/STONITH certification was
  validated here.
- **Provider correctness and availability:** the fencing provider is a
  safety-critical dependency. Its credentials, network path, BMC firmware,
  cipher suite support, reset/power semantics, SSH authorization and
  `known_hosts` maintenance, timeout values, and availability monitoring are
  operator-owned. A provider that returns `0` without actually isolating the
  old leader breaks the HA safety case; the supervisor enforces only direct
  argv, safe env, timeout, and exit-status handling.
- **Dual control and audit:** W252 provides no two-person approval workflow,
  pre-authorization, rate limiting, or audit store. Operators should restrict
  who can modify the 0600 config/password/identity files and `fencing_command`,
  monitor fence attempts/failures, export BMC/SSH/power audit logs, and test
  fencing regularly in a controlled maintenance window.
- **No cloud adapters:** AWS/GCP/Azure/OpenStack/virtualization/PDU APIs are
  not implemented. Operators may implement a provider with the same argv/env/
  exit contract and absolute executable path; it must not place credentials in
  argv or stdout and must verify isolation before exit 0.
- **Lab opt-in:** `insecure_tls=true` exists only for disposable lab BMC
  simulators/self-signed lab setups; production configs must keep it `false`
  and provide a CA file or use system trust. The SSH adapter must use verified
  host keys and an owner-only identity file; process fencing is not a
  substitute for node power fencing.
- **Integration boundary:** the supervisor's `fencing_timeout_seconds` is the
  outer bound and the only retry granularity it understands; the operator must
  size it above the provider's internal request+verify polling budget and
  ensure etcd quorum/lease timing tolerates it. See
  `docs/production/etcd-ha-supervisor.md` for the supervisor sequence and
  `docs/production/etcd-ha-live.md` for the W250 lab result (which used an
  ad-hoc lab SSH pkill command, not these hardened adapters).
