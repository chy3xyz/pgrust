# pgrust Threat Model (v0.4-beta)

Status: initial baseline, 2026-12 (W4). Applies to the `v0.4-beta` tree
(including the W4 security-baseline additions on branch
`swarm/w4-security-baseline`, based on commit `dde30f9049`).

Freshness note (W14, 2026-12-22): this is the W4 baseline threat model. W1–W12
later added scaffolding that closes some baseline-branch notes (systemd/
supervisor, backup/restore/PITR scripts, security templates, observability
rules, replication drills, release docs); see `docs/production/README.md`.
Presence of those artifacts is not live verification, and the roadmap/gaps
below remain open unless explicitly marked delivered. The 2026-09-16 carve
§11 Addendum also supersedes the earlier UTF8/SQL_ASCII bullet below: UTF8 is
the only accepted server encoding.

## 2026-12-22 status update (W70)

This update summarizes changes since the W4 baseline without rewriting the
historical analysis above; the gaps/roadmap sections below remain the record
of what was open at the baseline unless explicitly marked remediated here.
The external-audit evidence package and remaining blockers are indexed in
[`docs/security/audit-readiness.md`](audit-readiness.md).

**Remediated or materially improved since the baseline:**

- **SQL/internal correctness fixes with security relevance:** W32 fixed
  `atanh(NaN)` and `EXPLAIN ANALYZE (never executed)` output; W38 root-caused
  and fixed the debug-only `leader_tls` false-positive guard error (release
  builds were unaffected; the guard was not weakened); W39 fixed the D1018
  join-lowerer refusal for a served-road shape; W40 tightened the JSON parser
  stack-depth weighting so deep nesting raises the expected `54001`
  `stack depth limit exceeded` error instead of misclassifying input (see
  `docs/production/leader-tls-investigation.md`,
  `docs/production/join-d1018-investigation.md`,
  `docs/production/json-sysviews-fixes.md`).
- **Fault injection / recovery evidence:** W44 executed real privileged Linux
  `ENOSPC` (tmpfs exhaustion, rollback/atomicity, restart) and `EIO`
  (loop/device-mapper error target) drills for native PostgreSQL 18 and the
  experimental pgrust Linux fast-profile build: both `PASS` without violating
  committed-not-lost/uncommitted-not-visible. `checkpoint_interrupt` remains
  an explicit pgrust SKIP (in-process checkpointer thread) and
  `fsync`/power-loss remains an explicit SKIP pending a dedicated VM/hardware
  lab (`docs/production/fault-injection-lab.md`).
- **Supervisor/systemd/core dumps:** W43 validated supervisor graceful stop,
  `kill -9` restart/backoff/budget, and crash JSON/JSONL artifacts. W63 booted
  real systemd 255 in a privileged Linux container and validated unit
  lifecycle, limits/sandboxing (`systemd-analyze security` 4.1), SIGKILL
  restart/start-limit recovery, and file-based core capture after fixing the
  unit's writable `WorkingDirectory=/var/lib/pgrust`
  (`docs/production/supervisor-live-results.md`,
  `docs/production/systemd-live-results.md`).
- **Supply chain:** W47 recorded the online cargo-deny/cargo-audit baseline and
  fixed 38 workspace manifest metadata gaps; W52 refreshed `Cargo.lock` to
  remediate all 53 advisories, 4 yanked crates, and 11 `unsound` warnings:
  cargo-deny `0.22.3` and cargo-audit `0.23.0` are green with no ignores;
  W54 wired pinned fail-closed release/weekly gates (hosted Supply chain
  audit run recorded green in `docs/production/README.md`; SBOM, signing/
  notarization, and provenance attestations remain absent). See
  `docs/release/supply-chain-baseline.md`.
- **Static/verification gates:** W17 added the active static
  `unsafe`/`unwrap`/`panic!` ratchet and baseline (`docs/security/ratchet.md`);
  W16 repaired the proof ledger; W30/W49/W50 restored isolation/SQL-regression
  evidence (full 510-test isolation schedule 510/510 on Linux full+test-module;
  112-test SQL subset 99 PASS / 13 known policy divergences); W57/W60 validated
  Linux aarch64 release artifacts and added the hosted Linux regression and
  release-workflow glibc/live-smoke gates (`docs/release/release-artifact-validation.md`,
  `docs/production/regression-divergence-policy.md`).
- **Deployment/hardening:** systemd unit hardening and core-dump handling were
  exercised live (W63); observability exporter/alert rules and mTLS aux bridge
  were validated live (W58); memory tuning reduced 5k-connection steady memory
  under opt-in settings (W64/W66).

**Still open at this commit (do not treat as closed):**

- No independent external security audit, no third-party penetration/fuzzing/
  sanitizer campaign; the GA audit gate remains open.
- No macOS Developer ID signing/notarization (binaries ad-hoc signed), no
  validated attached SBOM/container SBOM, no signed provenance/SLSA
  attestations, no Docker publish/digest automation; tagged release workflow
  has no hosted run evidence.
- `SECURITY.md` now names the public canonical repository and GitHub private
  vulnerability reporting URL, but repository enablement/monitoring must be
  confirmed, no dedicated security mailbox is published yet, and a monitored
  GA contact is still required.
- No live sanitizer (ASan/UBSan/TSan/Miri) or live fuzzing gate in this tree;
  `crash-simulator`/`fuzzgen` run offline modes only. Parallel W69 work on
  concurrency/fuzzing/sanitizer/Miri gates is in progress and not assumed
  complete or merged.
- pgrust `checkpoint_interrupt`, `fsync` silent failure, and true power-loss/
  torn-write fault injection remain unverified; real ext4 ENOSPC and broader
  EIO timing cases remain VM/hardware-lab work. pgrust ENOSPC/EIO evidence is
  experimental and limited to one Linux arm64 fast-profile build.
- pgrust-source PITR/basebackup is an experimental cross-check into native
  PG18 only; pgrust promotion/failover remains gated; replication drills used
  localhost trust, not TLS/SCRAM; no built-in backup encryption/signing or
  at-rest encryption (TDE) exists; manifest `NONE` checksum policy is
  unverified.
- Auth hardening gaps remain: TLS off by default, `initdb` defaults to trust
  unless flags/templates are used, no built-in auth rate limiting/lockout, and
  no verified release guard for `oauth-test-validator`.
- Owner rulings remain open for the 13 SQL divergences (tie-order register
  countersign, plan/EXPLAIN-shape acceptance, `aggregates` parallel/Gather
  charter, `sysviews` `Caller tuples` carve) and the extension/compatibility
  ADR (Option B still Proposed).
- Connection memory ≤1 MB target and 24–72 h Linux soak remain open (opt-in
  idletail/mimalloc reached ~1.128–1.238 MB/conn); full workspace tests,
  full proof tiers, live differential/fuzz modes, and sanitizer lanes remain
  unwired. `docs/production/verification-gaps.md` and
  `docs/security/audit-readiness.md` are the current gap indexes.

Method and limits: this is a static, repository-derived threat model. It is
based on the architecture/status documents (`README.md`,
`docs/production/GOALS.md`, `docs/design/carve-ratifications.md`), the build
and dependency layout (`Cargo.toml`, `Cargo.lock`, `Dockerfile`,
`.github/workflows/ci.yml`), and targeted inspection of the process,
network/auth/TLS, JIT, storage, backup, columnar, and extension code paths
cited below. No dynamic penetration testing, fuzzing, sanitizer campaign, or
third-party audit was performed for this baseline. Where a claim could not be
verified from the source tree it is marked **TODO/verify**; those gaps are
themselves tracked in the roadmap. Counts from text searches are raw static
matches, not a semantic or reachability proof.

pgrust is beta software and the project does not recommend production use
(`README.md`, "Status"). This document describes the security posture we
want to measure and improve; it is not a security guarantee.

## 1. System overview

pgrust is a Rust rewrite of PostgreSQL 18.6. It aims for wire and SQL
compatibility while replacing major subsystems with Rust code (parser,
planner/executor, storage, JIT, extensions) and deliberately omitting some
PostgreSQL extension/process mechanisms.

### 1.1 Process, execution, and build model

- **Single-process, multi-threaded server generation.** A server generation
  is one OS process containing threads for the postmaster role, backends, and
  auxiliary workers (`docs/design/carve-ratifications.md` §4). Backends share
  one address space and one set of OS credentials. There is no one-process-
  per-backend isolation.
- **Crash supervisor (default).** `main_main` calls
  `postmaster::supervisor::supervise` (`crates/backend/main/main_main/src/lib.rs:373`,
  `crates/backend/postmaster/postmaster/src/supervisor.rs`). By default the
  binary forks a single-purpose supervisor parent before `PostmasterMain`;
  the parent holds the listening sockets (passed with `SCM_RIGHTS`), watches
  a status pipe, forwards signals, and restarts the server child generation
  after a crash. `--no-supervisor` disables this for debugging/simulation/
  WASM. A crash during initial startup exits instead of looping; restart
  after a crash is gated on `restart_after_crash` (default `true`,
  `crates/backend/utils/misc/guc_tables/src/tables.rs`). The supervisor is
  a watchdog, not a sandbox: it runs as the same OS user and is not a
  privilege boundary.
- **Crash semantics.** Because backends are threads, a fatal signal (for
  example SIGSEGV from a memory-safety bug) or unrecoverable fault in one
  backend kills the entire server process; the crash handler logs an
  emulated "terminated by signal" line and re-raises the signal
  (`crates/backend/postmaster/postmaster/src/crash_signals.rs`). Caught Rust
  panics in a backend are mapped to a controlled exit status
  (`ProcExitThread` or `KilledBySignal`), with other caught panics mapped to
  `SIGABRT` (`crates/backend/postmaster/launch_backend/src/lib.rs`). The
  server treats that as a crash: sibling backends are terminated (SQLSTATE
  `57P02`) and crash recovery runs before service resumes. Stack overflow on
  a backend thread is likewise a whole-process fault.
- **JIT (`native-code`).** The default build enables `native-code`
  (`crates/backend/main/main_main/Cargo.toml`: `default = ["pagepool-global",
  "native-code"]`). TPDE compiles SQL/procedural expressions and maps code
  W^X: an anonymous RW mapping is switched to RX with `mprotect`; no RWX
  mapping is used (`crates/tpde/elf-mapper/src/mapping_guard.rs`). Disabling
  `native-code` falls back to tier-0 interpretation.
- **Build feature surface.** `main_main` `full` is the shipped set used by
  `Dockerfile` (`--features main_main/full`): it enables `cjk-encodings`,
  `pagepool-global`, `pgcrypto`, `parquet-codecs`, `snowball-languages`,
  `contrib`, and `vendored-openssl`. Default developer builds link the
  system OpenSSL; `full` uses vendored `openssl-src`. The
  `oauth-test-validator` feature is separate and is not in default or
  `full`; it compiles test OAuth validators that authorize any bearer token
  (`crates/backend/main/main_main/Cargo.toml`).
- **In-tree extensions only.** There is no PostgreSQL C extension ABI and no
  general `dlopen` extension loading carve (`docs/design/carve-ratifications.md`
  §2). Extensions are compiled into the server (`crates/contrib/`, 55
  directories including `pgvector`, `pg_cron`, `pgcrypto`, `file_fdw`,
  `dblink`, `postgres_fdw`, `passwordcheck`, and others). Only PL/pgSQL is
  present under `crates/pl/`; PL/Python/PL/Perl/PL/Tcl are unsupported.
- **Known compatibility limits relevant to security.** Only UTF-8 server
  encoding is accepted in v0.4; SQL_ASCII and other non-UTF8 server encodings
  are refused at create/template/connect time (`carve-ratifications.md` §11
  Addendum 2026-09-16); `io_method`
  supports `sync` and `worker` only and rejects `io_uring` (§5); COPY Parquet
  is read-only (§7); there are no native `pg_dump`, `pg_restore`,
  `pg_basebackup`, `pg_verifybackup`, `pg_upgrade`, `pg_ctl`, `pg_rewind`, or
  `pg_checksums` (`docs/production/GOALS.md`). `initdb` enables data page
  checksums by default (`--data-checksums` default on; `--no-data-checksums`
  disables; `crates/bin/initdb/src/app.rs`); upstream PostgreSQL does not.

### 1.2 Trust boundaries and data flow

```
  [Untrusted network / client applications]
        |  TCP + optional TLS (libpq wire protocol), or Unix socket
        v
  +---------------------------------------------------------------+
  | Host / server OS user                                         |
  |  +---------------------------------------------------------+  |
  |  | Crash supervisor parent (same OS user, holds sockets)   |  |
  |  +---------------------------+-----------------------------+  |
  |                              | spawns/restarts                |
  |  +---------------------------v-----------------------------+  |
  |  | Server generation: one process, many threads            |  |
  |  |  postmaster thread | backend threads | aux workers      |  |
  |  |                                                         |  |
  |  |  [Startup/TLS] -> [HBA parse/enforce] -> [Auth]         |  |
  |  |      | TLS via OpenSSL linked or vendored              |  |
  |  |      v                                                  |  |
  |  |  [SQL parser -> planner -> executor / PLpgSQL]          |  |
  |  |      |        \                                           |  |
  |  |      |         +--> [TPDE JIT: RW -> RX executable map] |  |
  |  |      v                                                  |  |
  |  |  [In-tree extensions only; no C extension ABI]          |  |
  |  |      |                                                  |  |
  |  |  [Storage: pages, WAL, checksums, columnar format]      |  |
  |  +------|--------------------------------------------------+  |
  |         |                                                      |
  |         +--> data directory / WAL / backups / logs / config    |
  |         +--> server-side files and programs (privileged roles) |
  |         +--> system libraries via FFI/dlopen (OpenSSL, GSSAPI, |
  |              PAM, libxml2, ICU); vendored mimalloc             |
  +----------------------------------------------------------------+
        |                                   |
        v                                   v
  [Backup/replica targets, remote          [External identity/OAuth IdP,
   WAL receivers, off-host storage]         LDAP/RADIUS/PAM/GSS services]
```

Boundary notes:

- The network boundary ends at the TLS termination/startup/auth path inside
  the single server process. A memory-safety or logic bug before/during
  authentication is reachable by unauthenticated peers and executes in the
  same process as every other backend.
- The SQL boundary is an authorization boundary, not memory isolation:
  authenticated sessions run in the same process. Superusers intentionally
  sit on the OS-file/program boundary (`COPY ... PROGRAM`, server file
  functions), which is effectively host code execution.
- Storage, backup, and replication inputs are another boundary: files or
  streams controlled by an attacker (or corrupted on disk) cross into
  parsers, WAL recovery, manifest readers, Parquet/columnar readers, and
  replication protocol handling.
- Build/dependency inputs cross into compiled code, including C/C++ build
  scripts and vendored patched crates.

### 1.3 Assets

| Asset | Why it matters | Primary storage / channel |
| --- | --- | --- |
| Database contents (tables, indexes, columnar data, large objects) | Confidentiality, integrity, availability | Data directory, columnar files, WAL |
| WAL and recovery state | Committed-data durability and correct crash recovery | `pg_wal`/data directory (TODO verify exact dir layout names during ops runbook work) |
| Backups and backup manifests | Disaster recovery and PITR; integrity and potentially confidentiality | External backup storage, `pg_combinebackup`, manifest files |
| Authentication material | SCRAM verifiers, password hashes, OAuth client/validator config, GSSAPI/PAM/LDAP/RADIUS secrets, replication passwords (`.pgpass`) | Catalog tables, config files, environment, data dir |
| TLS private keys and passphrases | Server identity, client authentication, session confidentiality | `ssl_key_file`, `ssl_passphrase_command` helper, config |
| Live session data and query results | Tenant/application data in memory and on the wire | Backend thread memory, socket buffers, logs |
| Executable code / JIT images | Integrity prevents arbitrary native code execution | Process text, TPDE RX mappings |
| Server availability | Whole-server crash affects all databases/sessions | Single process + supervisor |
| Configuration (`postgresql.conf`, `pg_hba.conf`, `pg_ident.conf`) | Controls exposure, auth, and dangerous features | Data dir, OS permissions |
| Logs and audit signal | Detection, forensics, compliance | stderr/journald/files |
| Source, lockfile, vendored patches, build/release artifacts | Supply-chain integrity of the server users run | Git, crates.io, `third_party/`, container image, release files |

## 2. Attacker personas and trust boundaries

| Persona | Initial access | Typical goals | Notes / examples |
| --- | --- | --- | --- |
| **P1 — Unauthenticated network attacker** | Can reach the TCP port or spoof a peer | Auth bypass, pre-auth memory corruption, DoS/crash-restart loop, credential/token theft | Targets TLS/startup/protocol parsing, HBA/auth logic, OAuth token validation, connection resource exhaustion. |
| **P2 — Authenticated low-privilege SQL user** | Valid login to one database/role | Read/write other tenants' data, escalate to superuser, OS code execution, crash whole server, exfiltrate secrets | Can submit crafted SQL, use file/program functions if mis-granted, trigger JIT/parser/executor/columnar bugs. Whole-process crash makes even a single user a server-wide DoS vector. |
| **P3 — Compromised application or credential** | Stolen password/token/session from a client app | Same as P2, plus lateral movement to other DBs/roles | TLS protects the wire but not a compromised client; least privilege, short-lived/OAuth credentials, audit logs matter. |
| **P4 — Malicious or compromised superuser / DBA insider** | Superuser SQL access or config edit | Host file access/execution, exfiltration of all data, persistent backdoor | By design superusers can run server-side programs (`COPY PROGRAM` requires `pg_execute_server_program`) and read server files; mitigations are OS isolation, separation of duties, logging/off-host audit, backups. |
| **P5 — Local OS user / co-tenant on the host** | Shell account on the same machine, not the DB OS user | Read data files/WAL/logs/keys, sniff Unix socket, signal or ptrace the server, interfere with backups | Controls: dedicated DB OS user, data dir and key permissions (0600/0700), separate host/container, service hardening, no shared writable dirs. |
| **P6 — Backup/artifact thief or untrusted storage operator** | Access to backup files, manifest, WAL archive, image layers, or logs | Data disclosure, tampering/restore of malicious data, credential extraction | No built-in backup encryption/TDE found in this review (TODO verify); manifests have checksums, not signatures/HMACs. |
| **P7 — Malicious/compromised upstream dependency or build machine** | Control of a crates.io release, vendored patch, build script, toolchain, or CI artifact | Supply-chain compromise / code execution in built server | 212 external crates + 2 vendored patched crates; build scripts (`openssl-src`, `libmimalloc-sys`, proc-macros) execute at build time; no CI audit/SBOM/signing automation yet. |
| **P8 — Passive network observer / MITM** | Can observe or modify traffic between client and server | Steal credentials/data, downgrade or impersonate server | Server TLS is off by default; hardened template forces `hostssl` + `hostnossl reject`; SCRAM channel binding (`SCRAM-SHA-256-PLUS`) is implemented. |
| **P9 — Untrusted external identity provider / auth dependency** | Controls IdP responses, JWKS/introspection endpoint, LDAP/RADIUS/PAM/GSS responses | Auth bypass or account takeover | Relevant when `oauth`, `ldap`, `radius`, `pam`, or `gss` HBA methods are configured; production OAuth validator must be `jwt_validator` over HTTPS. |

## 3. Threat analysis by domain

### 3.1 Process model, memory safety, and crash containment

**Abuse cases**

- Any memory-safety bug (safe/unsafe Rust, FFI, C in vendored mimalloc, JIT
  compilation) reachable from an unauthenticated packet or authenticated SQL
  statement can read/write server memory across sessions, disclose other
  sessions' data, or crash the process.
- A remotely triggerable crash in one backend kills the whole server
  generation and all sessions. If the same input can be replayed during
  recovery/startup, the supervisor can enter a crash-restart loop (availability
  loss). Panics/aborts from malformed input or resource exhaustion have the
  same blast radius.
- Deep recursion in SQL/parsing/planning/PL/pgSQL can exhaust a backend thread
  stack; Rust stack overflow aborts the process (whole server).
- Disabling the supervisor (`--no-supervisor`) or setting
  `restart_after_crash = off` leaves a crashed server down until manual
  intervention.
- A compromised backend thread can access other sessions' memory because
  there is no address-space isolation; a local OS attacker who can signal or
  ptrace the server process can stop/dump it.

**Existing mitigations**

- Rust implementation for most subsystems and `unsafe` concentrated in
  defined boundaries; workspace lints and CI check/clippy lanes enforce
  compile health (not memory safety proofs).
- Thread panics are caught at backend boundaries and mapped to controlled
  exits/SIGABRT (`crates/backend/postmaster/launch_backend/src/lib.rs`), so
  most panics become a clean crash-recovery cycle rather than UB continuing.
- Default supervisor restarts a crashed server generation after a crash;
  startup crashes exit instead of tight-looping; `restart_after_crash`
  default `true`; sibling backends are terminated with `57P02` rather than
  continuing on inconsistent shared state; config image survives restart
  (`crates/backend/postmaster/postmaster/src/supervisor.rs`,
  `statemachine.rs`).
- `max_stack_depth` check hook rejects values larger than the OS stack
  limit minus a safety slop (`crates/backend/utils/misc/stack_depth/src/lib.rs`);
  README documents raising `ulimit -s` and `RUST_MIN_STACK` for pgrust's
  frame sizes.
- Existing verification assets (`crash-simulator/`, `crates/bin/fuzzgen`,
  `proofs/`, isolation suites) exist but are not wired into CI
  (`docs/production/GOALS.md` baseline).
- PostgreSQL-style role/session concepts (separate database roles, per-role
  settings) exist to limit what a session can do, even though memory is
  shared.

**Gaps**

- No isolation between backend threads: any UB can cross session boundaries;
  crash of one backend takes down every concurrent session. The supervisor
  improves restart availability but does not prevent repeated crash loops or
  memory disclosure.
- Manual text count over `crates/**/*.rs` excluding
  `crates/postgres-18.6-reference` finds ~20,349 `unsafe {` blocks, ~3,897
  `unsafe fn` declarations, and ~2,090 `extern "C"` blocks (raw matches,
  including test modules). No per-block safety argument coverage metric or
  unsafe inventory gate exists.
- `max_stack_depth` boot default is 100 KB; operators raising it to 60000 KB
  must also raise the OS stack limit and `RUST_MIN_STACK`, and mismatches are
  a deployment trap. See `deploy/security/postgresql.hardening.conf`.
- No CI sanitizer (ASan/UBSan/TSan/Miri), fuzzing, crash-regression, or
  isolation-overlay gate; no explicit panic/abort policy or lint ratchet on
  `unwrap`/`expect`/`panic!` in user-input paths (also called out in
  `docs/production/GOALS.md` G0/G1).
- No crash-artifact capture, core-dump policy, restart-loop detection/alerts,
  or documented panic/abort policy (G1/G2, W2/W5).

**Indicative severity:** Critical/High when reachable pre-auth or enabling
cross-session disclosure/RCE; High for unauthenticated or low-privilege
whole-server crash loops.

### 3.2 Unsafe code and FFI boundaries

**Abuse cases**

- Memory corruption in an FFI shim (wrong length, lifetime, pointer
  ownership, callback unwind, integer truncation) reachable from SQL or wire
  input.
- Malicious or vulnerable system library loaded at runtime via `dlopen`
  (GSSAPI, PAM, libxml2, ICU) or linked OpenSSL; crafted SQL/XML/encoding/
  locale inputs cross that boundary.
- Allocator compromise or misuse in vendored C mimalloc patches
  (`third_party/libmimalloc-sys`, 9 local patches documented in `Cargo.toml`)
  or `allocator-api2`; heap overflow can affect every thread in the process.
- Build scripts in C/vendored crates execute arbitrary commands at build time.

**Existing mitigations**

- Unsafe/FFI concentrated in identifiable crates; Rust FFI wrappers often
  validate lengths/ownership; `docs/design/carve-ratifications.md` restricts
  extension loading (no arbitrary C extension ABI / no general extension
  `dlopen`), shrinking the plugin attack surface.
- GSSAPI/PAM/libxml2/ICU are optional features/services, loaded from system
  libraries (`crates/backend/libpq/be_gssapi_common/src/gss_ffi.rs`,
  `crates/backend/libpq/auth/src/pam_ffi.rs`,
  `crates/backend/utils/adt/xml/src/libxml.rs`,
  `crates/backend/utils/adt/pg_locale/src/icu_ffi.rs`); if unused, keep them
  unconfigured/unreached where build options allow.
- Vendored mimalloc patches are documented in `Cargo.toml` (Linux decommit
  fix referencing CVE-2026-74674, arena purge, macOS fork-zone hook,
  Android/Termux exit handling, etc.) and pinned by `[patch.crates-io]`.
- `deny.toml` adds advisory/license/source gates for the crate graph (not yet
  wired into CI).

**Gaps**

- No systematic unsafe-code ownership/audit process, Miri/FFI sanitizer
  coverage, or fuzzing of FFI-exposed parsers (wire, XML, encoding, Parquet,
  columnar, SQL/JIT) in CI.
- Vendored C/C++ (mimalloc, vendored OpenSSL in `full`) and build scripts are
  trusted code; patch drift and upstream CVE triage are manual. `third_party/`
  patches must be re-audited on dependency bumps.
- No SBOM/dependency provenance or build-provenance attestation yet.

### 3.3 Network protocol, authentication, and TLS

**Abuse cases**

- **Pre-auth/brute-force exposure:** internet-facing `trust` or `password`
  rules; `initdb` default `trust` when auth options are omitted; password
  guessing against SCRAM with no visible rate limit/lockout (only
  `authentication_timeout` 60 s and connection limits). Compromised SCRAM
  verifiers allow offline guessing if weak passwords are used.
- **Plaintext interception / MITM:** `ssl` defaults to **off**; a `host`
  (not `hostssl`) rule accepts cleartext; client without TLS verification is
  downgraded/MITMed. `ssl_min_protocol_version` default TLSv1.2 (superuser
  GUC) can be weakened by privileged config mistakes.
- **TLS key/cert handling:** overly permissive private key permissions
  (startup enforces ownership/mode; reload only logs); stale or revoked
  certificates; `ssl_passphrase_command` executes an external command on
  reload for passphrase-protected keys; `ssl_passphrase_command_supports_reload`
  defaults off.
- **HBA misconfiguration:** first-match rules, broad CIDR rules, wrong rule
  ordering (a permissive earlier rule shadows later reject rules), editing
  without reload; `hostssl` silently matches nothing if `ssl = off`.
- **OAuth bypass:** enabling the `oauth-test-validator` compile feature in a
  reachable build (test validators `validator`, `fail_validator`,
  `oauth_test_validator` accept any bearer token); setting
  `jwt_validator.allow_insecure_http = on`; missing issuer/scope checks;
  weak/untrusted JWKS source or token replay; misconfigured
  `oauth_validator_libraries`/identity mapping.
- **Protocol/parser memory bugs:** malformed startup packets, auth messages,
  extended-query frames, COPY data, or huge/negative lengths causing
  panic/crash or memory corruption (compounded by single-process model).
- **Credential leakage in logs:** failed auth messages include HBA file/line
  and the raw HBA line; SQL errors may include statement text or sensitive
  literals; `log_statement = 'all'` or long `log_min_duration_statement`
  increases exposure.
- **Resource exhaustion:** connection floods/many idle sessions consume
  ~3 MB per connection at planning time (GOALS baseline target ≤1 MB);
  handshake slots held until `authentication_timeout`; no auth-attempt
  failure counter/lockout GUC was found.

**Existing mitigations**

- HBA parser/checker supports `hostssl`/`hostnossl` and explicit reject;
  enforces method constraints: `cert` and `clientcert` only on `hostssl`,
  `cert` implies `verify-full`, `peer` is local-only, `sspi`/`bsd` rejected
  as unsupported in this build, identity `map=` supported for
  ident/peer/gss/cert/oauth
  (`crates/backend/libpq/hba/src/parse_hba.rs`, `check.rs`).
- Password hashing defaults to `scram-sha-256` (`password_encryption`
  default; `md5`/legacy methods exist but are not used by the hardened
  template). SCRAM-SHA-256-PLUS channel binding is implemented
  (`crates/backend/libpq/auth_scram/src/exchange.rs`).
- TLS via OpenSSL (system in default builds, vendored in `full`); default
  `ssl_min_protocol_version = 'TLSv1.2'`; key-file permission check
  (`check_ssl_key_file_permissions` called from
  `crates/backend/libpq/be_secure_openssl/src/lib.rs:668`, implemented in
  `crates/backend/libpq/be_secure_common/src/lib.rs`): DB-user-owned key must
  be 0600 or tighter (root-owned 0640 or tighter); failure is enforced at
  startup and logged on reload. SIGHUP reload rebuilds TLS context when `ssl`
  is enabled and logs `SSL configuration was not reloaded` on failure
  (`crates/backend/postmaster/postmaster/src/lib.rs:457-466`).
- OAuth product validator `jwt_validator` performs JWS/JWKS validation and
  RFC 7662 token introspection, defaults `require_scopes = on`,
  `allow_insecure_http = off`, `clock_skew = 60s`
  (`crates/backend/libpq/oauth_validators/src/settings.rs`); HBA oauth rules
  require issuer/scope/validator configuration. Test validators are compiled
  only with `oauth-test-validator`, which is not in default or `full`
  features (`crates/backend/main/main_main/Cargo.toml`).
- `initdb` prints `AUTHTRUST_WARNING` when generating trust defaults; the
  operator can pass `--auth-local=scram-sha-256 --auth-host=scram-sha-256`.
- Admission controls exist: `max_connections` (100 default),
  `superuser_reserved_connections` (3), `authentication_timeout` (60 s),
  pgrust-specific `max_active_queries`, `connection_queue_size`,
  `connection_queue_timeout` (transaction-grain admission gate; superusers
  and replication exempt).
- Hardened templates in this baseline:
  `deploy/security/pg_hba.conf.template` (no active `trust`, peer local,
  `hostssl` + `scram-sha-256`, explicit `hostnossl reject` for loopback,
  commented replication/OAuth/mTLS guidance) and
  `deploy/security/postgresql.hardening.conf` (`ssl=on`, TLS 1.2 floor,
  SCRAM, logging, admission guidance).

**Gaps**

- TLS is disabled by default and `initdb` defaults to `trust` unless flags
  are supplied; deployment templates are not automatically applied or
  validated by the server/CI.
- No built-in auth rate limiting, lockout, or per-IP throttling GUC found;
  brute-force resistance depends on strong passwords, network controls, and
  external proxying/monitoring. No separate `log_auth_failures` GUC exists.
- `md5`, `password`, `trust`, `ldap`, `radius`, `pam`, `gss` methods remain
  available; operators must avoid legacy/risky configurations.
- Test OAuth validator feature is a compile-time footgun with no CI gate yet
  preventing a release artifact built with `--features oauth-test-validator`
  or an accidental test validator registration.
- No TLS test lane for min-version enforcement/cipher policy/cert rotation;
  certificate rotation runbook and expiry alerting absent.
- Protocol pre-auth parser fuzzing not wired into CI; resource exhaustion per
  connection remains above target.

### 3.4 SQL execution, privilege boundaries, and dangerous server functions

**Abuse cases**

- SQL injection or over-privileged application roles reading/modifying other
  databases/schemas or escalating via `SECURITY DEFINER` functions,
  `search_path` hijacking, or role membership chains.
- Superuser/privileged-role compromise leading to host compromise through
  intentional server-side capabilities:
  - `COPY ... PROGRAM` gated by `pg_execute_server_program`
    (`crates/backend/commands/copy/src/lib.rs:1253`);
  - server file functions (`pg_read_file`, `pg_read_binary_file`,
    `pg_ls_dir`, `pg_stat_file` in `crates/backend/utils/adt/genfile`);
  - `lo_import` (`crates/backend/libpq/be_fsstubs`);
  - extensions with OS/file/network capability: `file_fdw`, `dblink`,
    `postgres_fdw`, `pg_cron`, `pgcrypto`, etc.
- Config-level shell execution: `ssl_passphrase_command` (runs via pipe at
  startup/SIGHUP), `archive_command` (when archiving enabled), and HBA
  identity maps if pointing at sensitive files. Write access to
  `postgresql.conf`/`pg_hba.conf` is effectively host-level trust.
- `allow_system_table_mods` accidentally enabled, RLS disabled or bypassed
  by table owners/superusers, over-broad grants on `pg_authid`/credential
  material or predefined roles, unsafe `SECURITY DEFINER` functions.
- Resource-heavy SQL / lock exhaustion / transaction pile-up causing
  whole-server availability impact (exacerbated by shared process memory).

**Existing mitigations**

- PostgreSQL-compatible role/privilege model with `pg_hba.conf` role/DB
  targeting; `row_security` defaults `on`; `allow_system_table_mods`
  defaults `off`; `shared_preload_libraries`/`session_preload_libraries`
  default empty and there is no arbitrary extension loading.
- `COPY PROGRAM` requires `pg_execute_server_program` role membership;
  file/server-program functions are privilege-gated in the standard schema
  (verify exact default grants for all in-tree extensions during a dedicated
  privilege audit — TODO).
- `max_active_queries`/queue/connection limits and per-role timeout GUCs
  (`statement_timeout`, `lock_timeout`, `idle_in_transaction_session_timeout`,
  `idle_session_timeout`) are available for resource governance.
- Hardening guide (`docs/security/hardening.md`) documents least-privilege
  role patterns and dangerous grants to avoid.

**Gaps**

- No automated privilege/RLS regression suite or extension-by-extension
  default-grant audit in this baseline; some contrib extensions are
  installed only when built with `full`/`contrib` and need separate review.
- No built-in query/statement audit log tamper-evidence; only server logs.
- Whole-process crash model means any SQL-reachable memory bug is a
  server-wide availability issue.

### 3.5 JIT (TPDE) and executable memory

**Abuse cases**

- A crafted query triggers a TPDE compiler/assembler bug (out-of-bounds in
  ELF emission, relocation, register allocation, unwinding info) leading to
  memory corruption or miscompiled code in the server process.
- Executable-memory mapping mistakes (writable and executable at the same
  time, stale mapping after reset, missing instruction-cache flush on weak
  memory models, invalid unwind metadata) enabling code injection or crash.
- JIT bypassing a W^X OS policy: on macOS hardened runtime, JIT requires
  `MAP_JIT`/allow-jit entitlements; pgrust release binaries are ad-hoc
  signed, not hardened-runtime signed. Systemd `MemoryDenyWriteExecute=yes`
  or restrictive seccomp that blocks `mprotect`/exec transitions can break
  JIT.
- Native-code feature enabled in environments where interpreter-only was
  intended; no per-query untrusted-user JIT sandbox.

**Existing mitigations**

- W^X mapping: anonymous RW mapping switched to RX with `mprotect`; no RWX
  mapping (`crates/tpde/elf-mapper/src/mapping_guard.rs` unsafe-map contract
  documents EH frame/alignment and no-overlap requirements; Linux protection
  derived from ELF `SHF_EXECINSTR`/`SHF_WRITE`; instruction cache and unwind
  handling implemented).
- `native-code` is optional and off switches to tier-0 interpreter
  (`crates/backend/main/main_main/Cargo.toml`; `crates/tpde/`).
- Rust compiler code largely in Rust; TPDE crate derived from upstream TPDE
  (Apache-2.0 WITH LLVM-exception), Fadec/Disarm (BSD-3-Clause) noted in
  `README.md`/`NOTICE`.

**Gaps**

- No JIT-specific fuzzing, sanitizer, or differential interpreter-vs-JIT test
  gate wired into CI; no executable-memory hardening test on macOS/Linux.
- Release binaries not hardened-runtime/notarized; signing/entitlement
  decision belongs to W12/G4.
- Unknown whether untrusted low-privilege SQL users should be able to force
  native compilation (cost/plan heuristics not a security boundary —
  TODO review JIT cost thresholds).

### 3.6 Storage, WAL, checksums, and recovery

**Abuse cases**

- Page corruption/torn writes/bit rot going undetected → wrong query results
  or silent data loss; checksum failure ignored via misconfigured
  `ignore_checksum_failure`.
- Accidental or malicious modification of data files/WAL when stored on
  untrusted/shared volumes; attacker with file write access crafts pages/WAL
  to exploit recovery/parsers or alter data.
- Recovery replaying malicious/corrupt WAL, crash during checkpoint, disk
  full (`ENOSPC`), I/O errors, `fsync` failures leading to data loss or
  restart loops.
- On-disk data and WAL are not encrypted at rest by pgrust (no TDE found in
  this review; TODO confirm no extension/feature adds it); stolen disks or
  backups expose data.

**Existing mitigations**

- Data page checksums enabled by default in `initdb`
  (`--data-checksums` default; `--no-data-checksums` opt-out); buffer
  manager verifies checksums on read and maintains checksum-failure stats
  (`crates/backend/storage/buffer/.../read.rs` — check exact path in tree;
  TODO normalize path), mapping failures to corruption errors; the
  `ignore_checksum_failure` override exists and should stay off.
- `fsync = on`, `full_page_writes = on`, `wal_level = replica`,
  `wal_log_hints = false` defaults
  (`crates/backend/utils/misc/guc_tables/src/tables.rs`); crash recovery and
  supervisor restart; `restart_after_crash = on`.
- Data checksums are not changeable in `postgresql.conf` (`PGC_INTERNAL`);
  operators must verify via `SHOW data_checksums;`.
- Hardening template explicitly documents keeping fsync/full_page_writes on
  and `ignore_checksum_failure` off.

**Gaps**

- No automated crash/fault-injection matrix in CI (`kill -9`, torn pages,
  power-loss simulation, WAL truncation/corruption, `ENOSPC`, `EIO`, fsync
  failure — `docs/production/GOALS.md` G1).
- No CI in-tree sanitizer/fuzzing ladder for checksum/parser paths as of the
  W4 baseline; W5 delivered `deploy/monitoring/alerts.yml` (checksum-failure
  contract rule) and `docs/runbooks/observability.md` §4.2/§6 patterns, but
  alerting still needs an external metric/log pipeline and live validation, and
  the crash/fault-injection matrix remains G1 work.
- No at-rest encryption/TDE; external volume/backup encryption is required.
- On-disk/WAL format versioning/upgrade/rollback policy and malicious-input
  fuzzing not yet established (G1/W7).

### 3.7 Columnar format (`pgrcolumnar`) and Parquet

**Abuse cases**

- Crafted or corrupted columnar files trigger parser memory-safety bugs or
  panic/crash during scans/DDL/DML; checksum mismatch handling bypassed.
- Malicious Parquet file supplied through `COPY`/foreign data paths exploits
  parser or decompression codecs (Snappy/Brotli enabled with `full`).
- Encrypted Parquet files/unsupported feature paths mishandled; format
  limitations cause silent wrong results or errors.
- Columnar data is unencrypted at rest (same limitations as heap/WAL).

**Existing mitigations**

- `pgrcolumnar` maintains a CRC32C checksum chain and maps CRC mismatches to
  checksum failure stats/data corruption errors (verified in columnar code;
  cite `crates/backend/.../pgrcolumnar/` — TODO add exact file path for
  final review).
- Parquet read path rejects unsupported features (16 unsupported arms,
  including encrypted files) and COPY Parquet is read-only
  (`docs/design/carve-ratifications.md` §7).
- No arbitrary extension code loaded into columnar readers; in-tree Rust
  implementation (still contains unsafe code; contributor count shows ~209
  `unsafe {` matches in `pgrcolumnar` non-test files under the baseline
  search).

**Gaps**

- Columnar format is new and less exercised; no dedicated columnar/Parquet
  fuzzing or corruption-injection suite in CI; correctness edge cases
  (`ON CONFLICT`/`MERGE`, DML/DDL, compaction recovery/limits) are tracked in
  `docs/production/GOALS.md` G3/W9.
- Encryption/authentication of columnar files not available; backup/PITR and
  replication consistency for columnar still being productized (G3).
- Exact decision/defaults for unsupported Parquet features during `COPY`
  should be documented in operator docs (TODO).

### 3.8 Replication, backup, and restore artifacts

**Abuse cases**

- Unauthorized replication connection steals all data or injects/corrupts
  replica state; replication password/.pgpass theft; subscription using
  `password_required=false` for non-superuser role.
- MITM/downgrade of replication stream if primary connection not TLS with
  verification; `channel_binding=prefer` does not force channel binding.
- Backup files/manifests stolen or tampered with off-host; checksum mismatch
  ignored; restore of attacker-controlled backup; manifest checksum type
  `NONE` accepted.
- WAL archive tampering or archive command injection.
- Missing native tools (`pg_basebackup`, `pg_verifybackup`, `pg_rewind`,
  `pg_dump`, `pg_restore`) mean operators may rely on stock PostgreSQL client
  tools or manual copy paths not validated with pgrust formats.

**Existing mitigations**

- Replication uses `primary_conninfo`/`.pgpass`; subscription creation
  requires a password for a non-superuser role unless `password_required=false`
  is explicitly set; `channel_binding=prefer` is used by the WAL receiver.
- Backup manifests support CRC32C, SHA-224, SHA-256, SHA-384, and SHA-512
  checksums (`crates/backend/backup/manifest/src/checksum.rs`); manifest
  checksum types include `NONE` (ongoing policy should reject it for
  untrusted flows — TODO verify defaults).
- HBA has explicit `replication` database keyword handling and templates
  include commented TLS/SCRAM replication guidance; subscriptions use TLS via
  `primary_conninfo` when configured.
- Docker image retains stock PostgreSQL client tools (including upstream
  backup/restore tools) while removing stock server binaries; upstream tool
  issues are out of scope but format compatibility must be verified by W3/W7.

**Gaps**

- No built-in backup encryption/signing/authentication found in repository
  scan; checksums provide integrity only if the manifest/storage channel is
  trusted (attacker who can modify both data and manifest can re-checksum).
  Operators must encrypt backups and protect manifest integrity externally.
- No verified live native backup/restore/verify workflow for pgrust yet
  (`docs/production/GOALS.md` G1/G3/W3); W3 delivered
  `docs/runbooks/backup-restore-pitr.md` and `scripts/ops/` harnesses, but no
  drill result/RTO/RPO is recorded in this checkout and pgrust-side PITR remains
  gated/NEEDS-VERIFICATION.
- No CI replication/failover security tests (TLS enforcement, channel binding
  require, permission checks) yet; W6 owns validation.

### 3.9 In-tree extensions and procedural languages

**Abuse cases**

- Vulnerabilities in compiled-in extensions (`pgcrypto`, `pg_cron`,
  `file_fdw`, `dblink`, `postgres_fdw`, `pgvector`, `passwordcheck`, etc.)
  reachable by SQL users; `pg_cron` scheduling executes SQL as superuser if
  misused; FDW/dblink allow SSRF/credential exposure to remote services.
- `passwordcheck`/custom auth hooks misconfigured, leaking or weakening
  password policy.
- PL/pgSQL functions executed with elevated privileges via
  `SECURITY DEFINER` mistakes or dynamic SQL injection.
- Extension bugs crash the shared server process (again: whole-server
  impact).

**Existing mitigations**

- In-tree-only extension model eliminates untrusted third-party `.so`
  loading (no C extension ABI / `dlopen` carve); only curated Rust extensions
  compiled into the binary are available (`crates/contrib/`).
- Extensions are disabled by default unless built with `full`/`contrib`
  feature (`main_main` features); `full` is the shipped set.
- PL/pgSQL only; unsupported languages return `0A000` rather than loading
  external interpreters.
- Hardening guidance restricts dangerous extension/function access to
  trusted roles.

**Gaps**

- ~931 non-test-file `unsafe {` matches in `crates/contrib` (raw baseline
  count) need code review/fuzzing focus alongside core.
- No extension-by-extension least-privilege/default-grant documentation or
  automated tests yet; `pg_cron`/FDW hardening guidance incomplete (TODO).
- Whole-process model multiplies extension bug impact.

### 3.10 Configuration, deployment, and logging

**Abuse cases**

- Misconfigured `listen_addresses` (all interfaces), firewall exposing 5432,
  weak/absent TLS, default `trust` HBA, overly broad `pg_hba.conf` CIDR
  entries, world-readable keys/config/data dir, running as root or a shared
  OS account.
- Running with `--no-supervisor` or weakened stack/io settings causing
  outages; setting `max_stack_depth` without matching OS stack limits.
- Enabling `ssl_passphrase_command`/`archive_command` with untrusted shell
  content or world-writable paths; root-owned keys with loose permissions.
- Logs captured with weak permissions or shipped to untrusted systems;
  sensitive literals/HBA details leaked; log volume DoS; no log integrity.
- Container misconfiguration: published port on 0.0.0.0, privileged
  container, writable rootfs, added capabilities, host mounts, stale base
  image with stock client tools.

**Existing mitigations**

- Defaults: `listen_addresses = 'localhost'`, `ssl = off`,
  `password_encryption = 'scram-sha-256'`, `allow_system_table_mods = off`,
  `row_security = on`, `shared_preload_libraries = ''`, `fsync = on`,
  `full_page_writes = on` (`crates/backend/utils/misc/guc_tables/src/tables.rs`).
- Key permission checks; TLS reload error logging; supervisor default on;
  `max_stack_depth` hook.
- Hardened templates + operator checklist added in this baseline.
- Dockerfile pins the base image by digest
  (`postgres@sha256:f1ea2a1a4fb7b68d4836be1fdcb8a6466a89b072158bf9d97663600538c294c5`),
  removes stock server binaries, and builds `postgres`/`initdb` with
  `--features main_main/full`.

**Gaps**

- Templates/docs are not validated in CI or automatically checked for drift
  against GUC names; deployment process depends on operator discipline until
  W2/W1 wire verification.
- No default log shipping, retention, alerting, or audit-log tamper evidence;
  no dedicated auth-failure metric/alert yet (W5).
- Container image includes stock upstream client tools that need their own
  CVE patching/tracking; no image scanning/SBOM workflow yet.
- Deployment hardening guidance is split with W2 (`deploy/systemd/*`,
  `deploy/supervisor/*`, now present and documented in
  `docs/runbooks/operations.md`; absent from the W4 baseline branch); JIT W^X
  requires `MemoryDenyWriteExecute`/seccomp compatibility notes and
  stack-limit settings to stay aligned.

### 3.11 Build, dependency, and release supply chain

**Abuse cases**

- Malicious/compromised crate version (dependency confusion/typosquatting,
  maintainer compromise), yanked release, unpatched advisory, or malicious
  build script/proc-macro executing on developer/CI machines.
- Vulnerable vendored C code (mimalloc patches, vendored OpenSSL in `full`,
  system OpenSSL linking differences) shipping unnoticed.
- Unreviewed dependency addition (new git/registry source, wildcard version,
  feature enabling unexpected code), license contamination incompatible with
  AGPL-3.0 distribution.
- Release artifact tampering: missing signatures/notarization/SBOM; macOS
  ad-hoc signing only; tarball checksum file trusts the same distribution
  host; no provenance/attestation.
- CI compromise or use of unpinned actions/images/dependencies; secrets
  exposed to build scripts.

**Existing mitigations**

- `Cargo.lock` pins 1,158 packages: 946 path/workspace packages (943
  workspace members plus vendored/non-member path crates) and 212 crates.io
  registry packages, 0 git dependencies. Workspace policy is unpublished
  (`[workspace.package] publish = false`; 901 members inherit
  `publish.workspace = true`, 4 set `publish = false`; note 38 members omit
  publish metadata — metadata gap below).
- `third_party/` patches are explicit `[patch.crates-io]` path overrides
  with documented rationale/patches (`Cargo.toml`, `third_party/libmimalloc-sys`
  0.1.49 MIT / mimalloc v3.3.2, `third_party/allocator-api2` 0.2.21
  MIT OR Apache-2.0).
- Rust toolchain pinned in `rust-toolchain.toml` (`1.96.0`); Docker base
  image pinned by digest; default dev builds link system OpenSSL, `full`
  uses `openssl-src` (300.6.1+3.6.3 per `Cargo.toml`); `full` enables
  `pgcrypto`, contrib, parquet codecs; `oauth-test-validator` excluded from
  product features.
- New `deny.toml` (cargo-deny 0.22.3 schema): vulnerabilities always denied;
  `unmaintained = "all"` policy (warnings); `yanked = "warn"`; permissive
  license allow-list; duplicate versions warning; sources restricted to
  crates.io; `[licenses.private] ignore = true` for internal workspace crates.
- CI currently has 5 Ubuntu jobs (xtask checks, check-fast, lint-fast,
  check-dev, core test subset); no security job yet (`docs/production/GOALS.md`).
- `Cargo.toml`/README/NOTICE document AGPL-3.0 and third-party licenses.

**Gaps**

- `deny.toml` not wired into CI; no `cargo audit` job; no scheduled advisory
  refresh; no `cargo vet` (no `supply-chain/` directory) or dependency-review
  process; no SBOM generation or signing/notarization automation (W12).
- Offline license review covered 104/212 external crates from local cargo
  cache; 108 crates' license data was unavailable offline and must be
  verified by an online `cargo deny check licenses`. Some observed/expected
  license expressions may fall outside the initial allow-list; review rather
  than blanket-allow.
- 38 workspace members omit `publish = false` and 926 omit per-crate license
  metadata; `[licenses.private] ignore = true` may surface those 38 as
  `unlicensed` until manifest metadata is fixed (outside W4's allowed write
  scope; fix in coordination with workspace policy).
- Build scripts and proc-macros run arbitrary code at build time; CI has no
  sandboxing/provenance for dependency builds. Base image/Docker client tools
  need periodic refresh and CVE scanning.
- macOS binaries are ad-hoc signed (W^X mapper notes hardened-runtime
  implications) and release signing/notarization/SBOM are not automated.

## 4. Abuse case summary

| ID | Abuse case | Impact | Primary controls today | Key gap / roadmap |
| --- | --- | --- | --- | --- |
| AC-1 | Pre-auth malformed packet/startup parser bug | Whole-server crash/restart loop, memory corruption | Rust parsing; connection/admission limits; supervisor restart | Fuzz wire/startup parser + sanitizers in CI (P1); rate limiting (P1) |
| AC-2 | Brute-force SCRAM / credential stuffing | Unauthorized access | SCRAM-SHA-256(-PLUS), TLS, `authentication_timeout`, firewall | No auth lockout/rate limit (P1); strong-password guidance/docs |
| AC-3 | Cleartext/MITM connection or misordered/trust HBA | Credential/data theft, unauthorized access | `ssl` option, HBA hostssl/peer, templates, SCRAM channel binding | `ssl` off by default + initdb trust default (templates P0; CI validation P0/P1) |
| AC-4 | Enable `oauth-test-validator` or insecure OAuth config | Auth bypass | Feature gated out of default/full; `jwt_validator` HTTPS/scopes defaults | Release build guard/test; config audit (P1) |
| AC-5 | SQL-reachable memory bug (core/JIT/FFI/contrib) | Whole-server crash, cross-session disclosure, RCE | Rust, W^X JIT, crash recovery, FFI boundaries | Unsafe audit, Miri/ASan/TSan, fuzzing, JIT fuzz/tests (P1); isolation architecture (P2) |
| AC-6 | Low-privilege role misuse / privilege escalation | Data breach, host execution via server functions | Role model, `pg_execute_server_program` gating, RLS, `allow_system_table_mods=off` | Least-privilege test suite, extension grant audit, hardening checklist enforcement (P0/P1) |
| AC-7 | Malicious/corrupt data files, WAL, columnar, Parquet | Data loss, crash, memory corruption | initdb checksums on, CRC32C columnar chain, unsupported Parquet rejection, fsync/full_page_writes | Crash/corruption fuzz + fault-injection drills (P1); encryption guidance (P0) |
| AC-8 | Backup/manifest theft or tampering | Data disclosure, malicious restore | Manifest checksums (CRC32C/SHA-2 family) | No built-in backup encryption/signing; external encryption + signatures + drills (P0/P1) |
| AC-9 | Replication credential theft/MITM or weak subscription auth | Full data exfiltration/injection | HBA replication rules, TLS/SCRAM guidance, `channel_binding=prefer`, password requirement for non-superuser | Failover/TLS security validation (W6), require channel binding guidance, `.pgpass` perms (P1) |
| AC-10 | Compromised dependency/build script/vendored patch | Supply-chain RCE/backdoor in server | `Cargo.lock`, path patches documented, `deny.toml`, pinned toolchain/Docker digest | CI audit/deny/vet, SBOM, signing/notarization, vendor re-audit (P0-P1, W12) |
| AC-11 | Logs/keys/configs readable or tamperable by local user | Secret disclosure, cover-up | Key permission checks, data-dir permissions guidance | Log shipping/perms/alerting, host hardening with W2, audit log integrity (P1) |
| AC-12 | Crash loop/outage via resource exhaustion or fault | Availability loss | Supervisor restart, admission controls, `max_stack_depth` check hook | Restart-loop alerts/artifacts, soak/connection scale (W8), fault injection (G1/W3) |

## 5. Prioritized mitigation roadmap

Priorities align with `docs/production/GOALS.md` (G0 verification, G1 data
safety, G2 ops/security, G4 productization; workstreams W1–W12).

### P0 — must address before any production-readiness claim

1. **Baseline security artifacts (this W4 branch):** publish `SECURITY.md`,
   this threat model, hardened `pg_hba.conf`/`postgresql.conf` templates,
   `deny.toml`, and operator checklist.
2. **Wire dependency/security checks into CI (W1, G2):** run
   `cargo deny check` (with cached/maintained RustSec advisory DB) and
   `cargo audit` on schedule/PR; keep deny.toml coverage aligned with shipped
   `full` features; add a release guard rejecting builds with
   `oauth-test-validator` enabled. Track in `docs/production/GOALS.md` G2 exit
   gate ("security policy and audit config exist and are exercised in CI").
3. **Finish release security plumbing:** fill SECURITY.md maintainer contact
   and canonical repo URL; enable GitHub private vulnerability reporting;
   confirm branch/workflow secrets policy. Fix workspace metadata gaps
   (`publish = false` on 38 members; decide license policy so `cargo deny
   check licenses` is clean) outside W4 scope.
4. **Deployment verification & operator defaults:** ensure deployment tests
   (W2) start with TLS + SCRAM config, validate template GUC/HBA parsing, and
   never ship trust/insecure defaults. Document initdb `-A scram-sha-256`,
   `--pwprompt`/`--pwfile`, data checksums, stack limits (`ulimit -s 65520`,
   `RUST_MIN_STACK=33554432`, `max_stack_depth=60000`), and supervisor enabled.
5. **Data safety operations (W3/G1):** backup/restore/PITR drills with
   manifest verification; external encryption + integrity protection for
   backups and WAL archives; checksum-failure alerting (W5). Do not claim
   built-in TDE/backup encryption.
6. **Crash/panic policy and restart-loop detection (W2/W5):** define
   panic/abort behavior, capture crash artifacts/cores, alert on repeated
   restarts, and test supervisor recovery. Keep `restart_after_crash` on and
   avoid `--no-supervisor` in production.

### P1 — next hardening wave

1. **Fuzzing and sanitizers in CI (G0/W1):** wire `crates/bin/fuzzgen`,
   parser/wire protocol, COPY/Parquet/columnar readers, backup manifest/WAL
   recovery, and JIT compiler inputs; run sanitizers/Miri on high-risk FFI and
   unsafe modules; add regression tests for every fixed memory-safety bug.
2. **Unsafe code and FFI ownership:** produce an unsafe/FFI inventory with
   owners and safety contracts; ratchet new `unwrap`/`expect`/`panic!` in
   user-input paths; review vendored mimalloc patches and `openssl-src`
   update cadence; decide optional system library loading policy
   (GSSAPI/PAM/libxml2/ICU) and test with/without `full` features.
3. **Authentication abuse resistance:** add/document auth failure
   rate-limiting/lockout or proxy-level throttling, structured auth-failure
   audit events, TLS/cert rotation procedure and expiry alerts, and tests for
   `hostssl` enforcement, min TLS version, certificate permission checks,
   SCRAM channel binding, and OAuth validator security (including negative
   test that test validators are absent). Enforce `jwt_validator` HTTPS and
   scope checks in deployment tests.
4. **Privilege and extension hardening:** extension-by-extension review of
   default grants/dangerous capabilities (`file_fdw`, `dblink`,
   `postgres_fdw`, `pg_cron`, `pgcrypto`, `lo_import`, server file functions);
   add RLS/role-escalation regression tests; document `SECURITY DEFINER` and
   `search_path` guidance; keep `allow_system_table_mods=off` tested.
5. **JIT hardening:** JIT fuzzing and sanitizer lane; decision and
   implementation for hardened-runtime/macOS signing and Linux W^X
   compatibility (`MemoryDenyWriteExecute`, seccomp); consider restricting
   native-code to trusted roles or documented policy if misuse risk warrants.
6. **Supply chain/SBOM/signing (W12/G4):** generate SBOM (CycloneDX/SPDX) per
   release, sign/notarize artifacts and container image, add provenance
   attestations, enable `cargo vet` or documented dependency-review process,
   scheduled base-image refresh and vulnerability scanning.
7. **Integrity and backup hardening:** reject/forbid manifest checksum
   `NONE` for untrusted flows; consider manifest signatures/HMACs; encrypt
   backups and WAL archives by default guidance; verify TLS/channel-binding
   requirements for replication (W6) and add replication security tests.

### P2 — longer-term / architectural

1. **Blast-radius reduction:** evaluate per-backend OS-process isolation,
   seccomp/landlock/AppArmor-style sandboxing, or privilege-separated
   components to contain crashes and memory disclosure; trade off against
   the threaded performance/architecture goals.
2. **At-rest encryption (TDE) decision:** evaluate built-in encryption for
   data, columnar, WAL, and backups or formally document external volume/KMS
   encryption as the supported boundary.
3. **External security audit and formal verification expansion:** commission
   independent review of parser/network/auth/JIT/storage and revisit proofs/
   fuzzing coverage targets (`docs/production/GOALS.md` G4 exit gate).
4. **Long-term support/security response maturity:** once out of beta, add
   supported-version/backport policy, security release process, and
   operational SLAs (no production-supported version exists today).

## 6. Assumptions, open questions, and review triggers

- Static review only: no live exploitation, dynamic fuzzing, or external
  audit was performed for this baseline. Raw text counts for `unsafe`/`extern`
  matches are descriptive, not risk-rated.
- 108 of 212 external crates could not be license-resolved from the offline
  cache; `deny.toml`'s allow-list is based on the 104 resolvable crates plus
  common permissive licenses. First online `cargo deny check licenses` may
  surface additional licenses; review before changing the allow-list.
- `deny.toml` schema validated locally with cargo-deny 0.22.3 config parser;
  a full workspace `cargo deny check` was not run here (network/cache
  constraints and workspace size). CI wiring is owned by W1.
- Exact default grants and behavior of every in-tree extension, `pg_stat_ssl`
  or other observability views, and details of on-disk/WAL layout paths are
  marked TODO where not directly verified; do not treat this document as a
  substitute for those audits.
- No built-in encryption-at-rest or backup encryption/signing was found in
  the inspected storage/backup/columnar code; absence in code search is not
  proof of absence of a feature, so verify before removing the limitation.
- Licensing/compliance (AGPL-3.0, NOTICE, distribution obligations) is out of
  scope for this security document and belongs to maintainers/legal review.

**Review triggers:** any change to the process/supervisor model, JIT mapping
or native-code defaults, authentication/TLS/HBA/OAuth code, storage/WAL/
columnar/backup formats, extension loading policy, dependency patch set,
build/release pipeline, or supported-version policy. Review at least
quarterly and before each release.
