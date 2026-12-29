# Offsite WORM S3 provider adapter (W244)

Status: reference adapter implementation + offline/fake-AWS validation only.
**No real AWS S3 / Object Lock bucket validation has been run** (no real AWS
credentials, network bucket, or IAM/KMS setup available in this checkout).
Treat this document as the operator contract and real-bucket drill checklist;
do not claim real cloud WORM protection until the drill below passes on the
target account, region, bucket, and IAM role.

## Scope and contract

`scripts/ops/offsite_worm_s3_provider.sh` is a reference AWS S3 **Object Lock**
WORM provider adapter conforming to the W243 offsite/WORM provider contract:

```text
offsite_worm_s3_provider.sh <subcommand> --config FILE [operation args]
```

Subcommands:

| Subcommand | Invocation | Result |
|---|---|---|
| `put` | `put --config FILE --key KEY --file LOCAL --sha256 HEX --bytes N --retention-days D [--object-lock-mode COMPLIANCE\|GOVERNANCE]` | Verify local regular non-symlink file SHA-256/bytes; conditional create `--if-none-match '*'` with Object Lock mode/retain-until; verify proof via `head-object`; output `status:"stored"` or idempotent `status:"exists"` (identical locked object, adequate retention). Differing/unlocked/under-retained/conflicting objects fail closed nonzero without overwrite. |
| `stat` | `stat --config FILE --key KEY` | `head-object` read-only check; missing object is nonzero; else output `status:"present"` with actual lock mode (or `"none"`), retain-until (or `null`), version, metadata sha/bytes, and `worm_proven` (`true` only with valid COMPLIANCE/GOVERNANCE mode, future retain-until, nonempty VersionId, and valid sha/bytes metadata matching ContentLength). |
| `get` | `get --config FILE --key KEY --output FILE [--expected-sha256 HEX] [--expected-bytes N]` | `head-object` proof + `get-object` pinned to head VersionId into a private 0600 temp file in the output directory; verify expected hash/bytes and stored metadata; fsync; publish atomically without overwriting differing/symlink targets (emits contract `status:"present"` for both new download and idempotent existing-identical target). Temp is removed on every failure. |
| `list` | `list --config FILE [--prefix PREFIX]` | `list-objects-v2` with continuation-token pagination (bounded at 100 pages, repeated/invalid tokens fail closed); output `objects` array with `key`, `bytes`, `etag`, `last_modified_utc`, and null/false head-only fields (`sha256`, `version_id`, `object_lock_mode`, `retain_until_utc`, `worm_proven`). |
| `--help` | `--help` | Usage text; exit 0. |

Successful `put`/`stat`/`get` print **exactly one JSON line** on stdout with
schema `pgrust-offsite-worm-provider-result-v1`:

```json
{"schema":"pgrust-offsite-worm-provider-result-v1","operation":"put","status":"stored","key":"prefix/key","version_id":"...","etag":"\"...\"","sha256":"<64hex>","bytes":123,"object_lock_mode":"COMPLIANCE","retain_until_utc":"2027-01-12T02:06:22Z","worm_proven":true,"provider":"aws-s3-object-lock"}
```

`etag` is optional/nullable; `version_id`, `sha256`, `bytes`, and
`retain_until_utc` are null where not available (for example `stat` on an
unlocked/externally-created object). `list` prints
`{"schema":"pgrust-offsite-worm-provider-result-v1","operation":"list","provider":"aws-s3-object-lock","objects":[...]}`.
Errors are nonzero with a bounded, single-line stderr message and **no
stdout**; exit codes are `0` success/help, `1` validation/proof/provider error,
`2` usage error.

## Runtime dependencies

- `bash` 3.2+ (macOS system bash and Linux bash tested).
- `perl` 5 with core modules `JSON::PP`, `Time::Local`, and `IO::Handle`.
  The official `postgres:18` image has Perl 5.40/JSON::PP 4.16 but **no
  `python3`**, `jq`, or `aws` CLI, so the provider implements its strict JSON
  parsing/result encoding with Perl core modules rather than Python or jq.
  The local fake-AWS tests also use `scripts/ops/fixtures/fake_aws_s3api.pl`
  (Perl) and work inside `postgres:18 --network none --user postgres`.
- `sha256sum` or `shasum` (SHA-256 verification of local/downloaded files).
- An executable `aws` CLI for real use (config `aws_cli` overrides the default
  `aws`, e.g. a pinned AWS CLI v2 path or the test fake). The CLI must support
  `s3api put-object --if-none-match`, `--object-lock-mode`,
  `--object-lock-retain-until-date`, and `--checksum-algorithm`, plus the
  `head-object`, `get-object`, and `list-objects-v2` operations. The provider
  has been exercised with the fake CLI only; verify the installed AWS CLI/S3
  endpoint supports these parameters in the real-bucket drill.

No AWS credentials, config secrets, or passphrases are required by the
provider itself. It never reads, copies, prints, or places in argv
`AWS_SECRET_ACCESS_KEY`, session tokens, profile secrets, or config secrets;
the `aws` child process inherits the operator's standard AWS environment /
profile / role credential chain. The fake-AWS test suite sets canary values in
`AWS_SECRET_ACCESS_KEY`/`AWS_SESSION_TOKEN`/`AWS_ACCESS_KEY_ID` and asserts
they never appear in stdout/stderr, argv logs, configs, stores, or outputs.

## Config file

The operator owns a regular, non-symlink config file, owner-only **mode
`0600`** exactly (checked with a portable stat; owner must match the current
effective UID), max 65536 bytes, with no NUL bytes. JSON is recommended; a
simple `key=value` file is also accepted (`#` comments/blank lines allowed; no
shell quoting or expansion, no `eval`). Unknown fields, duplicate key=value
fields, invalid JSON, bad modes/types, unsafe values, and symlinks fail
closed.

Allowed fields:

| Field | Required | Validation / default |
|---|---|---|
| `bucket` | yes | AWS lowercase S3 bucket name (3-63 chars, letters/digits/dot/hyphen, no invalid dot adjacency) |
| `prefix` | no | Safe relative S3 key prefix (`[A-Za-z0-9._/-]`, no leading slash, no empty/`.`/`..` segments, max 512); combined as `prefix + "/" + key` (trailing config slash normalized). |
| `region` | no | `[A-Za-z0-9-]{1,64}`; passed as `--region` to `aws`. |
| `endpoint_url` | no | `http://` or `https://` URL with no whitespace/control chars; passed as `--endpoint-url` for S3-compatible Object Lock endpoints. |
| `object_lock_mode` | no | `COMPLIANCE` (default) or `GOVERNANCE`; can be overridden per `put` by `--object-lock-mode`. |
| `retention_days` | yes | Integer `>= 1` and `<= 365000`; validated in every config load. `put` also requires its own `--retention-days D` argument (validated `>= 1`, `<= 365000`). |
| `kms_key_id` | no | Optional SSE-KMS key id/ARN/alias (`[A-Za-z0-9._:/+@=-]+`, max 2048, no leading `-`). When set, `put` passes `--server-side-encryption aws:kms --ssekms-key-id`. |
| `aws_cli` | no | Executable path or command name, default `aws`; single argv element only (no shell splitting; whitespace unsupported). Resolved before any AWS call. |
| `storage_class` | no | Optional `[A-Z][A-Z0-9_]{0,63}`; passed as `--storage-class`. |

Example JSON config:

```json
{
  "bucket": "example-pgrust-worm-backups",
  "prefix": "pgrust/prod",
  "region": "us-east-1",
  "object_lock_mode": "COMPLIANCE",
  "retention_days": 30,
  "kms_key_id": "alias/example-pgrust-backup",
  "aws_cli": "/usr/local/bin/aws",
  "storage_class": "STANDARD_IA"
}
```

The config file contains no secrets; still keep it `0600` and do not put
credential values, `AWS_SECRET_ACCESS_KEY`, session tokens, or passphrases in
it.

## Write-once / Object Lock behavior

`put` computes the requested retain-until timestamp from the provider host
clock: `now + retention_days * 86400` seconds, formatted as UTC ISO-8601
`YYYY-MM-DDTHH:MM:SSZ`. There is **no clock override** (no test-clock env or
flag); use NTP-synchronized hosts so provider, AWS, and verifiers agree.

1. **Validate local input first:** `--key` must be a safe relative key
   (`[A-Za-z0-9._/-]`, no leading/trailing slash, no empty/`.`/`..` segments,
   no control characters, combined key `<= 1024` chars). The local file must
   be a regular non-symlink file; actual SHA-256 and byte size are computed and
   must match `--sha256`/`--bytes` **before any AWS call**.
2. **Check existing key first** with `head-object`. If it exists:
   - Require identical stored `pgrust-sha256` and `pgrust-bytes` metadata,
     matching ContentLength, the same lock mode, a nonempty VersionId, and a
     future retain-until at least `now + requested_days - 60s` (small tolerance
     for immediate idempotent retries). Then return `status:"exists"` with the
     existing proof and do not call `put-object`.
   - Any difference (bytes/hash/metadata, mode, expired or shorter retention,
     missing VersionId/lock) fails closed nonzero **without calling
     `put-object` and without overwriting**.
   - Requests to strengthen/extend retention are refused; this adapter is
     write-once, not a retention editor.
3. **Create only if absent:** `put-object` with `--body`, `--if-none-match '*'`,
   `--object-lock-mode MODE`, `--object-lock-retain-until-date ISO`,
   `--checksum-algorithm SHA256`, and metadata
   `pgrust-sha256=<hex>,pgrust-bytes=<n>,pgrust-schema=pgrust-offsite-worm-object-v1`;
   optional `--server-side-encryption aws:kms --ssekms-key-id ...` and
   `--storage-class`. Conditional conflicts (`PreconditionFailed`/409), unsupported
   conditional writes (`NotImplemented`/InvalidRequest/501), bucket without
   Object Lock configuration, bad digest, and other AWS errors all fail closed.
4. **Prove the lock:** call `head-object` again and require nonempty VersionId,
   ObjectLockMode equal to requested, valid future ObjectLockRetainUntilDate
   not shorter than requested (60s tolerance), ContentLength equal to `--bytes`,
   and stored metadata sha256/bytes equal to the local values. Only then emit
   `worm_proven:true`. If proof fails (for example bucket/Object Lock not
   enabled or the lock was not returned), exit nonzero with no success JSON.

`stat` reports `worm_proven:true` only for a present object with lock mode
`COMPLIANCE`/`GOVERNANCE`, future retain-until, nonempty VersionId, and valid
`pgrust-sha256`/`pgrust-bytes` metadata whose bytes match ContentLength.
Otherwise it still emits `status:"present"` JSON with `worm_proven:false` and
the actual mode (`"none"` if absent), nullable retain date, and nullable
invalid hash; missing keys are nonzero. `get` reports the same proof fields
while downloading; it verifies downloaded bytes/hash against supplied
expectations and stored metadata, refuses differing/symlink targets, and
publishes atomically via an fsynced private 0600 temp file plus no-overwrite
hardlink (`ln`), cleaning temp on all failures. `get` on an unlocked object
still downloads when expectations match but reports `worm_proven:false`.

## AWS prerequisites and least-privilege IAM

Real use requires operator setup that this adapter does **not** perform:

- A bucket created with **Object Lock enabled** and **versioning enabled**
  (Object Lock requires versioning; AWS only allows enabling Object Lock on a
  bucket at creation time). Configure a default retention only if appropriate;
  this adapter always supplies explicit per-object mode/retain-until on `put`.
- Bucket/endpoint support for S3 conditional writes (`PutObject` with
  `If-None-Match: *`) under Object Lock; do not rely on a non-atomic
  check-then-write fallback.
- `COMPLIANCE` mode is immutable for the retention period (even the root
  account cannot overwrite/delete before expiry); `GOVERNANCE` can be bypassed
  by principals with `s3:BypassGovernanceRetention` — do not grant that
  permission to the backup writer/verifier role if governance-mode immutability
  is required. Choose `COMPLIANCE` when regulatory WORM is required.
- An IAM role/principal with least privilege scoped to the bucket/prefix, for
  example (adjust bucket/prefix/KMS ARN):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:ListBucket"],
      "Resource": "arn:aws:s3:::example-pgrust-worm-backups",
      "Condition": {"StringLike": {"s3:prefix": ["pgrust/prod/*", "pgrust/prod"]}}
    },
    {
      "Effect": "Allow",
      "Action": [
        "s3:PutObject",
        "s3:GetObject",
        "s3:GetObjectVersion",
        "s3:PutObjectRetention",
        "s3:GetObjectRetention"
      ],
      "Resource": "arn:aws:s3:::example-pgrust-worm-backups/pgrust/prod/*"
    }
  ]
}
```

  (Verify the exact action set required by your bucket policy/S3-compatible
  endpoint; `HeadObject` uses `s3:GetObject`, version-pinned `GetObject` uses
  `s3:GetObjectVersion`, `ListObjectsV2` uses `s3:ListBucket`, and the provider
  sets retention headers on `PutObject`.) The provider does not delete objects
  or change retention after creation, so no delete/retention-bypass actions
  are needed.
- Optional SSE-KMS: the writer needs `kms:GenerateDataKey` and the reader needs
  `kms:Decrypt` on the configured key, plus key policy/grants; the provider
  only passes `--server-side-encryption aws:kms --ssekms-key-id` and never
  handles plaintext keys. SSE-C, DSSE-KMS, and client-side encryption are out
  of scope for this adapter.
- Region/endpoint: optionally set `region` and `endpoint_url` (for
  S3-compatible Object Lock endpoints) in config. Use HTTPS endpoints;
  no credentials go in the URL.

## Operator real-bucket drill (still required)

Because only the fake CLI was exercised here, run this before relying on the
adapter in production:

1. Create a disposable versioned, Object-Lock-enabled bucket (COMPLIANCE) and a
   least-privilege test role/credential chain; do not place credentials in
   config/argv/logs.
2. Create a mode-0600 config pointing at the bucket/prefix (and AWS CLI path),
   put a small encrypted backup artifact with `put --retention-days 1`, and
   verify the single JSON line has `status:"stored"` and `worm_proven:true`.
3. Confirm independently with AWS (`aws s3api head-object`, `get-object-retention`,
   or console): ObjectLockMode/RetainUntilDate, VersionId, metadata
   `pgrust-sha256`/`pgrust-bytes`, and that the lock cannot be shortened/deleted
   by the test writer (and by root in COMPLIANCE before expiry).
4. Rerun identical `put` -> expect `status:"exists"` with the same VersionId
   and no new version/put; exercise a differing file same key -> must fail
   closed nonzero and leave the original version/bytes/mode intact.
5. Run `stat`, `get` (with expected sha/bytes), decrypt/verify the restored
   artifact, and `list` (including pagination if >1 page); test a deliberately
   wrong expected hash, missing object, unlocked object (if available), and
   short/expired retention responses. Verify no secret appears in logs/argv/
   output.
6. Record the bucket/IAM/KMS setup, commands, results, and limitations, and
   only then claim real cloud WORM validation.

## Testing performed (W244) and honest limits

Performed in this worktree:

- Offline `scripts/ops/test_offsite_worm_s3_provider.sh` **272 passed, 0
  failed** on macOS host and in disposable arm64 `postgres:18 --network none
  --user postgres` container; `bash -n`, `shellcheck`, and `perl -c` clean.
  Coverage includes help/usage; config validation (mode 0600/owner/symlink/
  missing/unknown/duplicate/bad JSON/bad bucket/prefix/mode/retention/endpoint/
  KMS/storage/aws_cli); key traversal/absolute/control/empty-segment rejection
  before AWS; local file symlink/directory/missing and SHA/bytes mismatch
  rejection before AWS; successful `put` with conditional-create/lock/checksum/
  metadata/SSE-KMS/storage-class/region/endpoint argv assertions and proof;
  idempotent `put` exists with no extra `put-object`; differing bytes, shorter
  retention, and mode mismatch refusal with no overwrite; conditional conflict,
  unsupported conditional, missing Object Lock bucket, bad digest, generic
  put failure, missing/short/expired retention proof, wrong metadata, missing
  VersionId, missing head lock, head error; GOVERNANCE config and CLI override;
  key=value config; `stat` success/missing/expired/no-metadata/no-version/no-lock/
  AWS error/malformed response; `get` download/decrypt-content equality, mode
  0600, no temp leftovers, version-id pinning, idempotent existing, differing
  target refusal/unchanged, symlink target refusal/unchanged, missing parent/
  directory target, expected sha/bytes mismatch, corrupted download, access
  error, version mismatch, unlocked-object download, temp cleanup; `list`
  success/key fields, subprefix, pagination, repeated-token refusal, missing
  token, malformed response, AWS error, bad prefix, empty result; and canary
  secret sweep across stdout/stderr/argv log/work files.
- Live stub in disposable arm64 `postgres:18 --network none --user postgres`
  (PostgreSQL 18.7, OpenSSL 3.5.10, Perl 5.40, no python3/aws CLI) using
  `scripts/ops/fixtures/fake_aws_s3api.pl`: created a real OpenSSL
  AES-256-CBC/PBKDF2 encrypted artifact (131104 bytes) and ran provider
  `put`/idempotent `put`/`stat`/`get` (decrypted restored ciphertext matched
  original plaintext SHA-256)/`list` + pagination, plus overwrite refusal,
  missing-lock put failure + unlocked stat `worm_proven:false`, expired
  retention `worm_proven:false`, expected-hash mismatch with no publish,
  differing existing target refusal unchanged, missing object nonzero, and
  secret canary sweep clean. Fake-AWS only; no network and **no real AWS S3/
  Object Lock validation**.

Limits / not provided:

- **No real AWS S3/Object Lock validation**; no real AWS credentials, bucket,
  IAM role, KMS key, S3-compatible endpoint, network, or cloud-side retention
  test was run. The fake CLI does not prove AWS behavior or CLI parameter
  compatibility.
- No W243 manager live integration yet (the provider implements the stated
  contract and emits the documented JSON; wiring/integration is owned by the
  manager/main integration). The test script is not added to
  `scripts/ci/verify-all.sh` in this branch (main should wire it into
  `script-dry-runs`).
- No credential provisioning, rotation, instance-profile/OIDC setup, external
  PKI/CRL/mTLS, or KMS key management/rotation; credentials are inherited from
  the operator's standard AWS chain.
- No automatic lifecycle/deletion, retention extension, legal-hold handling,
  garbage collection, or ongoing retention/expiry monitoring; no bucket
  creation or Object Lock enablement; no version listing/delete.
- No multipart upload: a single `put-object --body` is limited by S3's single
  PUT object size (5 GiB); very large backups need a future multipart adapter.
- No retry/backoff/jitter for throttling or transient AWS errors; failures are
  fail-closed and operator/manager retries are expected.
- No fallback if conditional writes are unsupported; no object lock proof via
  `list-object-versions`/`get-object-retention` calls (proof relies on
  `head-object` fields and metadata). `list` does not perform per-object heads,
  so its head-only fields are null/false; list is informational, not a proof
  endpoint.
- No clock override; host clock must be synchronized. Idempotency/exists and
  post-put proof allow a 60-second tolerance between requested and returned
  lock expiry; otherwise shorter/expired locks fail closed.
- No SSE-C/DSSE-KMS/client-side encryption, object ACLs, tagging, content-type,
  checksum-mode (`FULL_OBJECT`) tuning, or cross-region replication checks.
- Provider error output echoes a bounded (400-char) sanitized portion of the
  AWS CLI error message; AWS CLI error messages generally omit secrets, and
  the provider never reads/logs credential env/config values, but operators
  should still restrict AWS CLI debug/log settings and protect logs.
