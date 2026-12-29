# Offsite/WORM Provider Contract (W243)

Status: contract v1 for encrypted offsite backup artifact shipping and proof
verification. This document specifies the provider CLI/JSON contract, the
manager/journal/report schemas, retention/WORM proof rules, and the exact
boundary between a local immutable-style reference directory and a real
WORM-capable cloud/object-lock provider.

## 1. Scope and honesty boundary

- The backup generators (`backup_logical.sh`, `wal_archive_crypt.sh`,
  `basebackup_crypt.sh`, and `pitr_encrypted_cadence.sh`) still write only
  local artifacts and optional **local immutable-style offsite directories**.
  They do not contain a remote/cloud transport.
- The manager `scripts/ops/offsite_worm.sh` operates on a validated local
  immutable-style offsite spool and drives an external provider executable
  that implements this contract. The provider is the component that talks to
  cloud/object storage or an enterprise WORM service.
- **Local immutable `0444`/append-only storage is NOT WORM.** The reference
  local provider `scripts/ops/offsite_worm_local_provider.sh` always reports
  `object_lock_mode:"none"`, `retain_until_utc:null`, and
  `worm_proven:false`. `chattr +i`, filesystem permissions, append-only local
  manifests, or a local directory never establish WORM/object-lock retention.
- `worm_proven:true` is a provider proof assertion: the provider must report
  an enforced object-lock/immutable-retention mode (`COMPLIANCE` or
  `GOVERNANCE`), a future `retain_until_utc`, and a stable non-empty
  `version_id`. It is not third-party cloud WORM certification.
- W243 delivers the contract, the local reference provider, a reusable local
  **fake/stub WORM fixture provider**
  (`scripts/ops/test_offsite_worm_fixture_provider.sh`, test/live only — NOT
  cloud WORM), and offline/live validation. A real AWS S3 Object Lock adapter
  is W244/owner-credential work and was not required or live-validated here;
  no real cloud WORM provider was exercised in W243.
- The manager never deletes, expires, rotates, or overwrites remote objects.
  Retention expiry, legal hold/revocation, lifecycle/rotation, and credential
  management remain operator/provider responsibilities.

## 2. Config and credential handling

The provider is invoked with a config file:

```text
<provider-cmd> <subcommand> --config FILE [operation args]
```

`FILE` must be:

- a regular file (not a symlink) owned by the current effective user,
- mode exactly `0600`,
- non-empty, readable, and never copied/logged/parsed by the manager.

The config may be a flat JSON object or `key=value` lines. It contains only
provider-specific non-secret settings (for example bucket/endpoint/prefix,
provider name, region, retention defaults) and **credential references**
(for example a credential-file path, profile name, role/secret-manager
reference, or environment variable name). Standard provider credential chains
(environment, instance/task role, profile/credential file, SDK chain) are
allowed and inherited by the provider process. Requirements:

- Never place secret values (passwords, tokens, access keys, private keys) in
  argv, the provider config file, provider stdout JSON, manager logs, the
  journal, or reports.
- The manager does not parse provider config content; it only validates file
  security metadata and passes the path.
- `scripts/ops/offsite_worm_local_provider.sh` accepts only `root=DIR` (or
  `{"root":"DIR"}`) and needs no credentials. Unknown keys fail closed.
- Provider stderr is never emitted raw by the manager. The manager bounds and
  discards provider stderr and records only its byte count; a nonzero exit is
  reported as a generic provider failure.

## 3. Provider executable and invocation

- `--provider-command PATH`: an executable regular file invoked directly as
  `PATH <subcommand> --config FILE ...`.
- `--provider-command-arg ARG`: repeatable, mutually exclusive with
  `--provider-command`. It supplies an explicit literal argv list replacing
  `--provider-command`; the first element must resolve to an executable (for
  example `--provider-command-arg /bin/bash --provider-command-arg /path/provider.sh`).
  Each occurrence is one exact argv element; the manager never uses `eval`,
  shell word-splitting, or string concatenation to build the command.
- Operation arguments are passed as separate argv elements. The manager never
  places credentials or secret values in argv.
- Manager timeout: `--provider-timeout-seconds N` (default 300, range
  1..86400). A timed-out provider call fails closed.
- Provider stdout must be **exactly one JSON object** (no extra output, no
  log lines, max 65536 bytes). Malformed JSON, trailing/garbage output,
  stdout larger than the bound, missing required fields, wrong types/values,
  or any nonzero exit fail closed. Provider stderr is bounded/discarded.
- Provider exit codes: `0` success; `1` operation/validation error (missing
  key, conflict/overwrite refusal, integrity/tamper, retention failure);
  `2` usage or config error. The manager treats any nonzero as failure.

## 4. Schemas and versions

| Schema name | Version constant | Produced by | Used for |
|---|---|---|---|
| `pgrust-offsite-worm-provider-result-v1` | v1 | provider `put`/`stat`/`get`/`list` stdout | provider result |
| `pgrust-offsite-worm-journal-v1` | v1 | manager `--journal` append-only JSONL | audit/journal spool |
| `pgrust-offsite-worm-report-v1` | v1 | manager `--report-json` | ship/verify/list-remote report |
| `pgrust-offsite-worm-status-v1` | v1 | manager `status` | journal summary report |
| `pgrust-offsite-worm-local-provider-journal-v1` | v1 | local reference provider journal header | local provider record |
| `pgrust-offsite-worm-fixture-provider-journal-v1` | v1 | fake WORM fixture provider journal header | test fixture only |

All JSON objects use UTF-8, lowercase boolean/null literals, no comments, and
no secrets. Consumers validate required known fields strictly; unknown fields
are ignored by this v1 manager and never copied into reports/journals. Any
incompatible change requires a new schema version.

### 4.1 Provider config vs manager key prefix

The manager treats its `--key-prefix` plus the source-relative path as the
complete logical object key and requires every `put`/`stat`/`get` provider result
to return that exact `key`. A provider config `prefix` (if the provider supports
one) must therefore be empty/omitted when invoked by the manager; use it only
for direct provider calls. The manager intentionally does not parse provider
config content (credentials/endpoint settings stay provider-owned).

## 5. Provider subcommands and JSON records

### 5.1 Common result record (`put`/`stat`/`get`)

`put`, `stat`, and `get` each print one JSON object to stdout with these
required fields:

| Field | Type | Contract |
|---|---|---|
| `schema` | string | exactly `pgrust-offsite-worm-provider-result-v1` |
| `operation` | string | `put`, `stat`, or `get` matching the call |
| `status` | string | `put`: `stored` or `exists`; `stat`/`get`: `present` |
| `key` | string | exactly the requested key; safe relative key format |
| `version_id` | string | non-empty stable provider version ID `[A-Za-z0-9._:@+=/-]{1,256}` |
| `sha256` | string | 64 hex chars (manager normalizes lowercase); must match object bytes |
| `bytes` | number | non-negative integer byte length; must match object length |
| `object_lock_mode` | string | `COMPLIANCE`, `GOVERNANCE`, or `none` |
| `retain_until_utc` | string or null | ISO-8601 UTC `YYYY-MM-DDTHH:MM:SSZ` or `null` |
| `worm_proven` | boolean | true only under the proof rules in §7 |
| `provider` | string | non-empty provider identifier `[A-Za-z0-9._-]{1,128}`, no secrets |
| `etag` | string or null (optional) | optional provider ETag (`[A-Za-z0-9._:/+="?-]{0,256}`); omit/null if absent |

Safe key format: relative slash-separated segments matching
`[A-Za-z0-9._-]+`; no leading/trailing slash, no empty segment, no `.`/`..`
segment, no hidden segment starting with `.`, max length 1024. Implementations
must reject traversal/absolute/control-character keys.

### 5.2 `put`

```text
put --config FILE --key KEY --file LOCAL --sha256 HEX --bytes N \
    --retention-days D [--object-lock-mode COMPLIANCE|GOVERNANCE]
```

- `--file LOCAL` must be a regular readable non-symlink local file; provider
  must verify its actual SHA-256 and byte length equal `--sha256`/`--bytes`
  before publishing.
- `--retention-days D` is an integer >= 1. Provider must enforce retention at
  least `requested now + D days` (rounding up is allowed; shortening is not).
  If it cannot enforce requested retention/mode it fails closed nonzero.
- `--object-lock-mode` is optional. If supplied, provider must use that mode
  or fail closed; it must not silently downgrade to `none`/weaker mode while
  claiming success. The local reference provider accepts the flag but honestly
  reports its actual mode `none`/`worm_proven:false`; the manager rejects that
  result when a lock mode was requested.
- **Write-once/no-overwrite:** publishing must be conditional/atomic. If KEY
  already exists:
  - same `sha256`, `bytes`, and compatible retention/mode: return
    `status:"exists"` with the existing object's stable `version_id` and
    proof record; do not create a new version/overwrite;
  - differing bytes/hash, conflicting metadata/retention/mode, or a
    non-regular/symlink target: fail closed nonzero and do not overwrite.
  - provider must also refuse orphan/existing file without metadata.
- New object success returns `status:"stored"` (or `exists` if it already
  existed identically) and a non-empty stable `version_id` (`198`-style IDs or
  provider version handles are fine; no secrets).

### 5.3 `stat`

```text
stat --config FILE --key KEY
```

- Read-only. Missing key fails closed nonzero (empty stdout).
- Returns the same record schema with `operation:"stat"`, `status:"present"`.
- Must verify stored object integrity against recorded sha256/bytes or fail
  closed (detect tampering/corruption).
- `worm_proven`/`object_lock_mode`/`retain_until_utc`/`version_id` must reflect
  current provider-stored proof, not a fixed default. A local reference
  always returns `none`/null/`false`.

### 5.4 `get`

```text
get --config FILE --key KEY --output FILE \
    [--expected-sha256 HEX] [--expected-bytes N]
```

- Read-only with respect to provider/source; downloads to the exact `--output`
  path only.
- Must write to a mode-`0600` temporary file in the output target directory,
  verify sha256/bytes (and `--expected-sha256`/`--expected-bytes` when given)
  against stored metadata, fsync, and publish atomically without overwrite.
- Refuse symlink target or existing differing file; if `--output` already
  exists as a regular file with identical bytes/sha256, succeed idempotently
  without rewriting. The published output must remain private (no group/other
  permission bits; mode `0600` recommended).
- Missing key or integrity/expected mismatch fails closed nonzero with no
  partial output left behind.
- Prints the same JSON record with `operation:"get"`, `status:"present"`.

### 5.5 `list`

```text
list --config FILE [--prefix PREFIX]
```

- Read-only. Prints one JSON object:

```json
{
  "schema": "pgrust-offsite-worm-provider-result-v1",
  "operation": "list",
  "provider": "provider-name",
  "objects": [
    {
      "key": "site/logical/appdb.dump.enc",
      "bytes": 1234,
      "sha256": "<64-hex>",
      "version_id": "provider-version",
      "object_lock_mode": "COMPLIANCE",
      "retain_until_utc": "2027-01-28T00:00:00Z",
      "worm_proven": true,
      "etag": "optional"
    }
  ]
}
```

- Provider must return the complete filtered result for `PREFIX` (string key
  prefix; providers may handle backend pagination internally). v1 does not
  support client pagination: `next_token` must be absent or null; a non-null
  token fails closed in the manager.
- Each object has the proof fields above; manager validates proof consistency
  (mode/mode-none/retention/version/worm_proven) at current time.
- Local reference returns all objects with `object_lock_mode:"none"`,
  `retain_until_utc:null`, `worm_proven:false`.

## 6. Retention, overwrite, and clock tolerance

- Manager ship requires `--retention-days D >= 1`. Verify accepts optional
  `--retention-days D` (default 1; `0` requires only future retention).
- For `worm_proven:true` with `COMPLIANCE`/`GOVERNANCE`, manager requires:
  `retain_until_utc` non-null and valid ISO UTC, `retain_epoch > manager_now`,
  and
  `retain_epoch >= manager_now + D*86400 - tolerance_seconds`.
  Default tolerance is `300` seconds
  (`--retention-tolerance-seconds`, range 0..604800), documented solely to
  absorb provider/manager clock skew and elapsed time between provider put and
  manager validation. Providers should target at least `put_time + D*86400`
  and never shorten existing retention on idempotent put; manager rejects
  expired or short retention even if the provider claims `worm_proven:true`.
- `object_lock_mode:"none"` requires `worm_proven:false` and
  `retain_until_utc:null`; inconsistent records fail closed.
- `GOVERNANCE` permits privileged identities with bypass permission to alter
  retention; `COMPLIANCE` is the stronger legal-hold-style mode. Both satisfy
  `worm_proven:true` when the provider enforces the mode, future retention, and
  stable version ID. Operators should prefer `COMPLIANCE` where policy
  requires it.

## 7. `worm_proven` truth table

| Provider condition | `worm_proven` | Manager with `--require-worm` |
|---|---|---|
| local 0444/append-only reference or any `none` mode | `false` | reject |
| `COMPLIANCE`/`GOVERNANCE` + future retention + stable `version_id` + provider enforcement | `true` | accept if mode requested matches and retention covers `D` |
| lock mode claimed but `worm_proven:false` | `false` | reject |
| `worm_proven:true` with mode `none`, missing/invalid retention, expired retention, or short retention | invalid | reject/fail closed |
| `worm_proven:true` but `version_id` empty/missing | invalid | reject/fail closed |

Manager `--require-worm` rejects `worm_proven=false`; if no
`--object-lock-mode` is supplied it requests `COMPLIANCE` by default. Without
`--require-worm`, a provider reporting non-WORM (`mode:none`,
`worm_proven:false`) is accepted only when no object-lock mode was requested,
and the manager records a warning plus `worm_proven:false` in report/journal.
`--allow-non-worm` is accepted only without `--require-worm` as an explicit
acknowledgement; local reference usage does not require it. Local immutable
directories must never be labelled cloud WORM.

## 8. Manager `scripts/ops/offsite_worm.sh`

### 8.1 Source directory validation

The manager validates `--source-dir DIR` before any provider call:

- `DIR` is a non-symlink readable/searchable directory; recursive walk rejects
  symlinks, non-regular entries, hidden/unsafe names, and unsafe paths.
- At least one `immutable-manifest.tsv` must exist (at the source root or in
  nested directories such as a basebackup offsite label directory).
- Supported immutable manifest formats: logical
  `pgrust-immutable-offsite-manifest-v2/v3`, WAL
  `pgrust-wal-archive-immutable-manifest-v2/v3`, basebackup
  `pgrust-basebackup-immutable-manifest-v2/v3`. Every entry is validated:
  header/field count, UTC timestamp, safe basename/relative stored name, mode
  with no write bits, 64-hex sha256, byte count, encryption/MAC fields, unique
  records, referenced object exists regular non-symlink with no write bits and
  matching actual sha256/bytes. Logical entries require read-only `.sha256`
  and `.meta` sidecars with matching contents; WAL/basebackup entries require
  matching read-only-compatible `wal-archive-manifest.tsv` /
  `basebackup-manifest.tsv` with matching stored name/ciphertext sha/bytes.
- Every file in the source tree must be accounted for by a validated manifest
  directory (immutable manifest, referenced objects, sidecars/companions, and
  optional logical `offsite-manifest.tsv`). Missing manifests, extra files,
  malformed records, traversal, symlinks, tampered objects, and write bits on
  referenced objects fail closed.
- Files are shipped sorted by relative path (`LC_ALL=C`); object key is
  `PREFIX + "/" + relative_path`. `--key-prefix` is a safe non-empty relative
  key (no leading/trailing slash, no dot/empty segments).

### 8.2 Subcommands and flags

`ship --source-dir DIR --provider-command PATH --provider-config FILE
--key-prefix PREFIX --journal FILE --retention-days D
[--object-lock-mode COMPLIANCE|GOVERNANCE] [--require-worm]
[--allow-non-worm] [--apply [--confirm-ship]] [--dry-run|--check]
[--provider-timeout-seconds N] [--retention-tolerance-seconds N]
[--now-epoch EPOCH] [--report-json FILE]`

- Default is dry-run/report-only: validates source/provider config/provider
  command/journal path/report path, prints the plan, performs **no provider
  invocation** and **no journal/provider/source mutation**. `--check` and
  `--dry-run` are aliases for this mode. Report JSON is written only if
  explicitly requested (`status:"PLANNED"`, mode `dry-run`).
- `--apply` performs provider `put` for each source object and appends the
  journal. `--confirm-ship` is an optional extra flag accepted only with
  `--apply`. Dry-run/apply conflict fails closed.
- For each object the manager invokes `put` with key, local path, sha256,
  bytes, retention days, and optional requested object-lock mode. It validates
  returned JSON key/sha/bytes/status/version/provider/mode/retention/worm proof
  against source and request; any mismatch or provider failure fails closed
  (nonzero, report `FAIL`, journal never records success for that object).
  `status:stored|exists` is accepted; idempotent re-ship records `exists`.
- Journal is `pgrust-offsite-worm-journal-v1` JSONL: append-only, mode `0600`,
  non-symlink regular file, existing bytes preserved, each append is one line
  + fsync. Records `record_type:"object"` per object (operation, status
  stored/exists/verified/failed, key, source_file, sha256, bytes, version_id,
  object_lock_mode, retain_until_utc, worm_proven, requested mode, retention
  days, require_worm, error) and `record_type:"run"` per ship/verify run
  (`PASS`/`FAIL`, counts, provider, report path/error). Partial failure stops
  on the first failed object, records earlier successes truthfully, records the
  failed object and run `FAIL`, leaves report `FAIL`, and exits nonzero.
  Secrets are never included.

`verify --source-dir DIR --provider-command PATH --provider-config FILE
--key-prefix PREFIX [--journal FILE] [--retention-days D] [--require-worm]
[--allow-non-worm] [--provider-timeout-seconds N]
[--retention-tolerance-seconds N] [--now-epoch EPOCH] [--report-json FILE]`

- Always read-only for source and provider; no mutation of source/provider.
- For every source file performs provider `stat` then `get` into a private
  temporary directory under `TMPDIR` (cleanup trap removes it), validates both
  result records and proof fields, requires stat/get proof agreement, verifies
  the fetched file is regular/private/mode no group/other bits and its sha256/
  bytes equal the local source, then deletes the fetched temp. No key may be
  missing, changed, tampered, short/expired retention, or proof false when
  `--require-worm`. Optional `--journal` appends verify records/run record.
- Default `--retention-days` is 1; `0` requires only future retention.

`status --journal FILE [--report-json FILE]`

- Validates the journal JSONL schema and emits a
  `pgrust-offsite-worm-status-v1` summary JSON to stdout (and atomic 0600
  report if requested): total records, counts by type/operation/status,
  unique keys, latest timestamp, object records. Malformed journal/loose mode/
  symlink fails closed.

`list-remote --provider-command PATH --provider-config FILE [--prefix PREFIX]
[--require-worm] [--report-json FILE] [--provider-timeout-seconds N]
[--now-epoch EPOCH]`

- Validates provider `list` output, proof consistency per object, optional
  `--require-worm`, and writes/prints a `pgrust-offsite-worm-report-v1`
  summary (`mode:"list-remote"`). No mutation.

### 8.3 Report JSON (`pgrust-offsite-worm-report-v1`)

Manager `--report-json` writes atomically via mode-`0600` temp + fsync +
rename, refusing symlink targets and paths inside `--source-dir` or equal to
the journal. Fields:

- `schema`, `operation` (`ship`/`verify`/`list-remote`), `mode`
  (`dry-run`/`apply`/`verify`/`list-remote`), `apply` boolean, `status`
  (`PLANNED`/`PASS`/`FAIL`), `recorded_at_utc`, `now_epoch`,
  `source_dir`, `key_prefix`, `provider_command`, `provider_config`,
  `requested_object_lock_mode` (`COMPLIANCE`/`GOVERNANCE`/null),
  `require_worm`, `allow_non_worm`, `retention_days`,
  `retention_tolerance_seconds`, `journal`, `counts` (`objects`, `planned`,
  `stored`, `exists`, `verified`, `failed`, `skipped`),
  `objects` array (`key`, `source_file`, `status`, `sha256`, `bytes`,
  `version_id`, `object_lock_mode`, `retain_until_utc`, `worm_proven`
  boolean/null for planned, `provider`, `etag`, `error`), `warnings`, `errors`.
  No secrets; provider stdout/stderr is never copied raw.

Exit codes: `0` success/PASS/PLANNED, `1` validation/runtime/provider failure,
`2` usage error.

## 9. Local reference provider

`scripts/ops/offsite_worm_local_provider.sh` implements the exact contract CLI
over a local directory root (`<root>/objects/<key>` write-once mode `0444`,
append-only `<root>/provider-journal.tsv` mode `0600`). It supports
`put`/`stat`/`get`/`list`, refuses overwrite/conflict/symlink/traversal,
verifies object sha256/bytes on stat/get/list, and atomically writes `get`
outputs mode `0600`. It always reports:

```json
{"object_lock_mode":"none","retain_until_utc":null,"worm_proven":false,"provider":"local-fs-reference"}
```

Local provider journal header:
`# format=pgrust-offsite-worm-local-provider-journal-v1` (8 tab columns:
`recorded_at_utc`, `key`, `sha256`, `bytes`, `version_id`, `etag`,
`requested_retention_days`, `requested_object_lock_mode`).

Use it to validate manager staging/proof plumbing and as a local immutable
reference copy only. Do not describe local reference objects as WORM.
`--require-worm` rejects it; without `--require-worm` the manager records a
warning and `worm_proven:false`.

## 10. Fake WORM fixture provider (test/live only)

`scripts/ops/test_offsite_worm_fixture_provider.sh` implements the same CLI
over a local directory with a mode-`0600` proof journal, simulating
`COMPLIANCE`/`GOVERNANCE`, future `retain_until_utc`, stable
`version_id`, `worm_proven:true`, plus fault-injection behaviors
(`mode_none`, `false_proof`, `short_retention`, `expired`,
`worm_true_null_retention`, `malformed_json`, `extra_stdout`, `missing_field`,
`nonzero`, `secret_stderr_ok`, `corrupt_get`, fail-on-key partial failure).
It is explicitly a **local fake/stub**, not cloud WORM or real immutability,
and exists only to test the manager's `--require-worm` and negative paths.

## 11. Revocation, delete, retention expiry, and rotation policy

- The contract has no `delete`/`prune`/`revoke` subcommand; the manager never
  deletes or overwrites remote objects. Provider `put` is write-once.
- WORM/object-lock retention cannot be shortened by the manager; providers must
  fail closed on conflicting shorter retention. Retention expiry and object
  lifecycle/rotation are provider/operator processes with their own audit and
  legal-hold policy, never automatic backup-script behavior.
- Revocation/legal hold/early-delete exceptions (where legally permitted)
  must be executed by an authorized operator directly in the provider with
  provider audit logs and documented approval; the manager/journal records
  only what it shipped/verified. Local reference has no delete API either.
- Key rotation/re-encryption requires creating new artifacts/keys and shipping
  them under new keys/prefixes; existing immutable objects and manifests are
  never rewritten in place.

## 12. Limits

- Contract + local reference provider + local fake WORM fixture provider and
  manager tooling only. No real cloud S3/Object Lock credential/live run in
  W243 (W244 adapter/owner credentials); no cloud WORM certification.
- No remote transport inside backup generators; manager operates on a local
  immutable-style spool. No automatic retention expiry, deletion, or
  re-upload/rotation automation. Backup scripts/runbooks still require
  operator-managed offsite replication and remote checksum verification.
