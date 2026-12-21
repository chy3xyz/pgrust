# Security Policy

pgrust is a Rust rewrite of PostgreSQL 18.6, currently in beta (`v0.4-beta`).
The project does not yet recommend production use (`README.md`, "Status").
This document defines the vulnerability disclosure process and baseline
expectations for reporting security issues in this repository.

## Supported versions

| Version | Supported for security reports | Notes |
| --- | --- | --- |
| `v0.4-beta` (current beta) | Best effort only | Fixes target the current beta / `main`; no backports to older betas. |
| Older pre-`v0.4-beta` builds or forks | No | Re-test on the latest beta before reporting. |
| Production / LTS | None | **There is no production-supported version of pgrust yet.** |

There is no LTS branch, fixed backport window, bug bounty, or response SLA.
Security fixes are made on a best-effort basis on the current development
line. The threat model and known limitations are documented in
[`docs/security/threat-model.md`](docs/security/threat-model.md), and operator
guidance is in [`docs/security/hardening.md`](docs/security/hardening.md).

## Reporting a vulnerability

**Do not open a public GitHub issue, pull request, or discussion for a
suspected vulnerability.** Public disclosure before a fix or agreed timeline
may put users at risk.

1. **Preferred channel:** use GitHub private vulnerability reporting
   ("Report a vulnerability" on the repository's Security tab).
   TODO (before public release): confirm the canonical upstream repository and
   enable private vulnerability reporting in its GitHub settings; replace this
   placeholder with the final URL.
2. **Maintainer contact placeholder:**
   `[TODO: designate and publish a monitored security contact / mailbox before
   relying on this policy]`. The general contact details in `README.md` are not
   designated or confirmed as a security-reporting channel. Update this line
   before publishing or announcing the policy; do not send secrets to an
   unverified address.

If you are unsure whether an issue is security-relevant, report it privately
first. We will help route it.

### What to include

Please provide as much of the following as you can:

- Affected version or commit hash (for example `v0.4-beta` or a git SHA), and
  whether the build used default features or `main_main/full`
  (`crates/backend/main/main_main/Cargo.toml`), including whether
  `vendored-openssl` or `native-code` were enabled.
- Deployment context: OS/architecture, relevant `postgresql.conf`,
  `pg_hba.conf` (redacted), TLS mode, authentication method (SCRAM, mTLS,
  OAuth, etc.), and whether the crash supervisor was left enabled (default)
  or disabled with `--no-supervisor`.
- A minimal reproducer (SQL, wire/protocol transcript, crafted file, or
  configuration) and the exact steps to observe the issue.
- Observed impact and your assessment of severity: crash/restart loop,
  authentication bypass, data corruption/disclosure, privilege escalation,
  code execution, etc.
- Relevant logs, crash output, sanitizer output, or core-dump traces. For the
  single-process threaded server, a panic or fatal signal in one backend can
  terminate the whole server generation, so include whether the issue is
  session-local or whole-server.
- Whether you plan to publish, and any disclosure deadline you are working
  toward.
- A way to contact you and whether you want attribution.

Do not include real customer data, production secrets, private keys, or
passwords in a report. Redact logs and use synthetic test data.

## Response expectations

These are **best-effort targets for a beta project**, not contractual SLAs:

| Stage | Target |
| --- | --- |
| Initial acknowledgement | Within 5 business days |
| Triage and preliminary severity assessment | Within 10 business days |
| Status update / remediation plan | Within 30 days for Critical/High; within 90 days for other reports |
| Coordinated disclosure | Default target 90 days from report, or an agreed date; may be adjusted by mutual agreement or earlier if exploitation is observed |

Indicative severity classification (final severity is assigned by maintainers
in consultation with the reporter):

- **Critical:** remote code execution, authentication bypass, or compromise
  of the host/cluster without credentials; easily triggered memory corruption.
- **High:** privilege escalation, persistent data disclosure or loss, or a
  remotely triggerable whole-server crash/restart loop in the default
  configuration.
- **Medium:** availability impact limited to a session or non-default setup,
  limited information disclosure, or security-relevant configuration defects.
- **Low:** defense-in-depth issues, hardening gaps, or theoretical issues with
  strong preconditions.

We may ask for clarification, a reduced reproducer, or a test against a newer
commit. If you do not receive an acknowledgement within 10 business days,
send a follow-up through the same private channel.

## Coordinated disclosure

- We ask reporters to give us a reasonable opportunity to investigate and fix
  the issue before public disclosure.
- The default coordinated disclosure target is 90 days from the initial
  report, or an earlier mutually agreed date. We may request a short extension
  for complex fixes; we will not unreasonably withhold agreement to a
  disclosure date.
- If a vulnerability is being actively exploited, or a fix has shipped and
  users are at risk, we may disclose earlier with the reporter's coordination.
- We will credit reporters in advisories unless anonymity is requested.
- We do not currently operate a paid bug bounty program.

## Scope

### In scope

Security issues in this repository, including:

- **Server core and process model:** postmaster, crash supervisor, backend
  lifecycle, shared memory, signal handling, panic/abort paths, and the
  single-process threaded architecture (`crates/backend/postmaster/`,
  `crates/backend/tcop/`, `crates/backend/main/`).
- **Network, wire protocol, authentication, and TLS:** libpq protocol, startup
  and query protocol, HBA parsing/enforcement, SCRAM (including channel
  binding), TLS/OpenSSL integration, OAuth validation, GSSAPI/PAM/LDAP/RADIUS,
  and certificate checks (`crates/backend/libpq/`).
- **SQL engine:** parser, rewrite, planner/optimizer, executor, PL/pgSQL, and
  privilege/row-level-security enforcement.
- **JIT:** the TPDE native-code compiler and executable-memory mapping
  (`crates/tpde/`, `crates/gravity/`), including crafted SQL causing memory
  corruption or unsafe executable-memory transitions.
- **Storage and recovery:** buffer manager, WAL, checksums, crash recovery,
  page/relation formats, and the `pgrcolumnar` columnar format.
- **Replication and backup:** WAL sender/receiver, subscriptions, base-backup
  tooling, `pg_combinebackup`, and backup manifests/checksums.
- **FFI and unsafe boundaries:** OpenSSL, GSSAPI, PAM, libxml2, ICU, mimalloc
  and vendored `third_party/` code, and Rust `unsafe` blocks.
- **In-tree extensions and procedural languages:** compiled-in `contrib`
  extensions (for example `pgcrypto`, `pg_cron`, `file_fdw`, `dblink`,
  `postgres_fdw`, `pgvector`) and PL/pgSQL.
- **In-tree client and administration tools:** for example `initdb`,
  `psql`, `pg_combinebackup`, `pg_walsummary`, `waldesc`, `pagemask`, and
  `fuzzgen` (`crates/bin/`).
- **Build and supply chain:** dependency pinning (`Cargo.lock`), cargo-deny
  configuration, vendored patches (`third_party/libmimalloc-sys`,
  `third_party/allocator-api2`), `openssl-src` vendoring, the Docker image
  contents, and release artifact integrity.
- **Deployment templates and documentation security defaults:** for example
  `deploy/security/pg_hba.conf.template` and
  `deploy/security/postgresql.hardening.conf` when they produce an unsafe
  default.

### Out of scope

- **Upstream vulnerabilities without a pgrust-specific impact:** report
  issues in unmodified third-party dependencies to their upstream
  maintainers. If pgrust's use, configuration, patches, or exposure makes the
  issue more severe, report it to us as well.
- **Stock PostgreSQL tools kept only in the Docker image:** the `Dockerfile`
  removes stock PostgreSQL server binaries and keeps stock upstream client
  tools from the base image for compatibility. Report vulnerabilities in those
  stock tools to the PostgreSQL project.
- **Deployment or host misconfiguration** that contradicts the documented
  hardening baseline (for example exposing a `trust` rule to the network,
  disabling TLS in a hostile network, or running with overly broad OS
  permissions) — unless the templates or documented defaults themselves
  directly cause the insecure behavior.
- **Explicitly documented beta limitations and missing features** (no native
  `pg_dump`/`pg_restore`/`pg_basebackup`/`pg_verifybackup`/`pg_upgrade`/
  `pg_ctl`/`pg_rewind`/`pg_checksums`, no C extension ABI, only
  UTF8 server encodings (SQL_ASCII and other non-UTF8 encodings are refused
  per the `docs/design/carve-ratifications.md` §11 addendum), no built-in
  encryption-at-rest, etc.);
  report those as hardening/feature requests rather than vulnerabilities.
- **Attacks requiring an already-compromised superuser or OS account**
  (superusers can already execute server-side programs/files by design), pure
  social engineering, physical access, and volumetric L3/L4 DDoS.
- **Automated scanner output** without a concrete reproducible impact.

## Licensing and compliance questions

pgrust is licensed under AGPL-3.0, with portions derived from PostgreSQL
under the PostgreSQL License and JIT code under Apache-2.0 WITH
LLVM-exception / BSD-3-Clause (`LICENSE`, `NOTICE`). Questions about AGPL
obligations, source offers, commercial use, or other licensing/compliance
matters are **legal/compliance questions, not security reports**. Send them
through the project's normal maintainer/community channels instead of the
vulnerability reporting process; this policy does not provide legal advice.

## Good-faith research

We will not pursue legal action against researchers who make a good-faith
effort to follow this policy: testing only systems you own or are explicitly
authorized to test, avoiding privacy violations, data exfiltration,
destruction, or disruption of others' services, and reporting findings
privately with reasonable time to remediate. If you inadvertently access data
that does not belong to you, stop, do not retain or share it, and tell us
immediately.

## Related documents

- [`docs/security/threat-model.md`](docs/security/threat-model.md) — assets,
  trust boundaries, threats, gaps, and roadmap.
- [`docs/security/hardening.md`](docs/security/hardening.md) — operator
  hardening checklist, audit commands, and known limitations.
- [`deploy/security/pg_hba.conf.template`](deploy/security/pg_hba.conf.template)
  — hardened host-based authentication template.
- [`deploy/security/postgresql.hardening.conf`](deploy/security/postgresql.hardening.conf)
  — conservative server configuration template.
- [`deny.toml`](deny.toml) — cargo-deny configuration for dependency
  advisories, licenses, bans, and sources.
