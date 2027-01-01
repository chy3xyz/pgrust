# pgrust Supply-Chain Baseline Audit (W47 / G8)

Status: **online baseline recorded 2026-12-22** on branch
`swarm/w47-supply-chain` (base commit
`c87708b1e69df1a250437348bb58e266930d8186`, `Cargo.lock` SHA-256
`c4a4798be66691319c616d8d79ba285618efcbee213cbaa9c3586603be722e7c`).
**Dependency advisories remediated by W52 on 2026-12-22** (see §6): the
lockfile refresh clears all 53 advisories, 4 yanked-crate warnings, and
11 `unsound` warnings, and the full online audit is green.
This report executes the online audit that `deny.toml` and
`docs/release/supply-chain.md` previously only planned, records the real
findings, fixes the safe metadata-only findings, and gives the concrete
implementation plan for SBOM generation, release signing/notarization,
provenance, reproducible builds, and CI wiring.
**CI wiring status (W54, 2026-12-22):** pinned cargo-deny `0.22.3` and
cargo-audit `0.23.0` are now wired fail-closed into
`.github/workflows/supply-chain.yml` (weekly + `workflow_dispatch`) and the
`.github/workflows/release.yml` `supply-chain` job; an optional experimental
SBOM step is gated on `vars.ENABLE_SBOM`. See §7. These workflows have **not
yet run on GitHub Actions**, so there is still no hosted run evidence; SBOM
attachment, provenance, and signing/notarization remain TODO/GA blocking.
**SBOM validation (W76, 2026-12-22):** pinned `cargo-cyclonedx 0.5.10` and
`syft 1.58.0` SBOM generation was validated locally in Docker for this
checkout (1,046-component `main_main/full --target all` CycloneDX 1.5 source
SBOM, all components in `Cargo.lock`; syft repo inventory 17,215 components
with root lock 1,158/1,158; release tarball/extracted tree 0 components),
`scripts/release/generate_sbom.sh` was added, and the optional
`vars.ENABLE_SBOM` step's `.cdx.json.json` filename/output bug was fixed.
SBOM attachment/signing, container SBOM, provenance, and hosted Actions run
evidence remain TODO/GA blocking; see
[`docs/release/sbom-validation.md`](sbom-validation.md).

**SBOM attachment/provenance wiring (W93, 2026-12-22):** W93 made source
SBOM generation/validation required (`source-sbom` artifact; `vars.ENABLE_SBOM`
retired), added `scripts/release/assemble_release_assets.sh` (+ offline test)
for deterministic `SHA256SUMS`/`MANIFEST.txt` including the SBOM hash, wired
pinned `actions/attest-build-provenance` attestation for the exact release
subjects, and made the draft-release job verify the bundle and attestations
before attaching the SBOM. Local validation only; hosted workflow still
unexecuted, container SBOM/provenance and remaining Action SHA pinning are
still open. See [`docs/release/sbom-validation.md`](sbom-validation.md) §9.

**Packaged tool set update (W108/W117/W120, 2026-12-23):** release tarballs
now stage `bin/pg_controldata` (W108), `bin/pg_checksums` (W117), and
`bin/pg_waldump` (W120) alongside `postgres`, `initdb`, and `psql`, and
`assemble_release_assets.sh` validates the six-binary `BUILD_INFO.json`
contract. This changes no dependency, lockfile, SBOM generation, or provenance
policy. Hosted workflow execution is still pending. **W260 update:** tarballs
also stage the operator payload `scripts/ops/`, `deploy/`, and
`docs/runbooks/`, and `assemble_release_assets.sh` now additionally requires
`BUILD_INFO.json` `payload_dirs` `["deploy", "docs/runbooks", "scripts/ops"]`
and the extended layout
`bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}, deploy/, docs/runbooks/, scripts/ops/`.
No dependency/lockfile/SBOM/provenance policy change; official PostgreSQL 18
tools remain outside the tarball; W260's own evidence was offline fixture
validation; W261 then performed a local macOS arm64 real rebuild and
packaged smoke of the W260 layout (`release-artifact-validation.md` §13), and
W262 performed local Linux aarch64/x86_64 real rebuilds, a fresh local source
SBOM, local `assemble_release_assets.sh` validation, and packaged live smoke
(§14). W263 then audited the unpacked W262 tarball and added explicit repo-only
SKIP semantics for source-dependent Python contract tests (no SBOM/
lockfile change), and W264 added the repo-only standalone payload audit
helper (`scripts/release/check_packaged_payload.sh`), fixed repo-only
markdown links in packaged runbooks, and rebuilt all three W260-layout
tarballs locally from clean `755441d3c7` with a fresh local source SBOM
(`cargo-cyclonedx 0.5.10`, 1,942,179 B, SHA-256
`fc9c00e80da8a1a9de689de2742014305e8ab9dd4b78fc05bda8a7d1d469d95e`,
1,046 components all in 1,162-package `Cargo.lock`; Linux
`assemble_release_assets.sh`/`--verify-only` PASS;
`release-artifact-validation.md` §16). None of W261/W262/W263/W264
uploaded assets, created tags/releases, signed, or ran hosted workflows.

**W162 local Docker rerun (2026-12-23):** pinned `cargo-deny 0.22.3` and
`cargo-audit 0.23.0` were rerun online in digest-pinned `rust@sha256:a339861...`
against current 1,161-package `Cargo.lock` and **all checks remain green**
(0 advisories/vulnerabilities/unmaintained/yanked/license/source findings,
only 4 non-failing duplicate-version warnings; `deny.toml` unchanged); pinned
`syft 1.58.0` whole-checkout inventory also validated (17,234 components,
1,161/1,161 root lock packages covered). Hosted Actions remains disabled
(`HTTP 422`); no tag, signing, attestation, container SBOM, or Docker publish
was performed. See §12.

Read this together with:

- [`docs/release/supply-chain.md`](supply-chain.md) — ongoing policy and
  target controls for the dependency graph, SBOM, provenance, signing keys,
  reproducibility, and AGPL/licensing.
- [`docs/release/process.md`](process.md) — release runbook, artifact
  matrix, signing/notarization procedure, rollback/yank policy.
- [`docs/security/hardening.md`](../security/hardening.md) — operator
  hardening checklist and audit commands.
- [`deny.toml`](../../deny.toml) — cargo-deny configuration (owned by W4;
  updated minimally here with baseline notes and license-list cleanup).
- [`RELEASE_CHECKLIST.md`](../../RELEASE_CHECKLIST.md) — operator release
  gate checklist.
- [`SECURITY.md`](../../SECURITY.md) — vulnerability disclosure policy.
- [`scripts/release/supply_chain_audit.sh`](../../scripts/release/supply_chain_audit.sh)
  — reproducible helper for these exact online commands in Docker or with
  local/cargo-bin tools.

## 1. Environment, tool versions, and exact commands

The audit ran on the macOS arm64 host **inside Docker** (`rust:1.96-bookworm`,
Debian 12 bookworm, linux/arm64) with network access, without installing
packages on the host:

- Container image: `rust:1.96-bookworm`, image ID
  `sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`
  (`rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`).
  The image currently reports `rustc 1.96.1 (31fca3adb 2026-06-26)` and
  `cargo 1.96.1 (356927216 2026-06-26)`. The repository
  `rust-toolchain.toml` pins `1.96.0`; cargo-deny/cargo-audit only read
  manifest/lockfile metadata and compile no pgrust code, so this patch-level
  difference does not affect dependency resolution. Build containers for
  release artifacts still use the pinned `rust-toolchain.toml` (1.96.0) and
  must be pinned by image digest (see §5.4).
- Tools installed in the container from crates.io with `--locked` into a
  temporary `/cache` outside the repository (not left on the host):
  - `cargo-deny 0.22.3` — the exact version already pinned by
    `.github/workflows/release.yml` and expected by `deny.toml`.
  - `cargo-audit 0.23.0` — latest crates.io release at baseline time;
    candidate pin for the release/nightly gate.
  - `cargo-vet 0.10.5` was checked on crates.io but **not installed/run**;
    see §2.3.
- Advisory data: cargo-deny fetched
  `https://github.com/rustsec/advisory-db`; cargo-audit loaded 1,673
  security advisories and updated the crates.io index. Both tools scanned
  the committed `Cargo.lock` with 1,158 packages (946 path/workspace
  packages — 944 workspace members plus the 2 vendored `[patch.crates-io]`
  path crates — and 212 crates.io packages, 0 git dependencies).

Exact commands (from the repository root; the helper script runs the same
commands, defaulting to the Docker container):

```bash
# Container setup used for the baseline (repo mounted read-only)
# -v "$PWD:/work:ro" -v "<cache>:/cache" -w /work
# -e CARGO_HOME=/cache/cargo-home -e RUSTUP_TOOLCHAIN=1.96.1
# -e PATH=/cache/install/bin:/usr/local/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# rust:1.96-bookworm
cargo install --locked cargo-deny --version 0.22.3 --root /cache/install
cargo install --locked cargo-audit --version 0.23.0 --root /cache/install

# Release workflow command (subset of checks):
cargo deny check advisories bans licenses sources
# Full cargo-deny check:
cargo deny check
# Independent lockfile/RustSec audit:
cargo audit
```

Helper wrapper added in W47:

```bash
scripts/release/supply_chain_audit.sh --help
scripts/release/supply_chain_audit.sh                 # Docker: deny subset + audit
scripts/release/supply_chain_audit.sh --full          # + full cargo deny check
CARGO_BIN_DIR="$HOME/.cargo/bin" scripts/release/supply_chain_audit.sh --local
```

The helper mounts the repository **read-only**, keeps tool/registry cache
outside the repo (`PGRUST_SUPPLY_CHAIN_CACHE_DIR`), does not modify host
packages, and exits non-zero if any requested check fails. It does not
ignore or downgrade findings.

### Graph scope constraint (all-features vs shipped graph)

`deny.toml` sets `[graph] all-features = true, no-default-features = false`,
so cargo-deny audits the union of all workspace features, including optional
test/oracle crates that are not present in a shipped binary. The shipped
release build is `-p main_main --features main_main/full`. Reverse-dependency
checks with `cargo tree --locked -p main_main --features main_main/full -i
<crate>` at this commit established:

- **Present in `main_main/full` (shipped):** `serde_json 1.0.151` (via
  `instaux`, which parses instance-aux HTTP JSON bodies in
  `crates/backend/postmaster/instaux/src/`) and the `zstd` stack:
  `zstd 0.13.3`, `zstd-safe 7.2.4`, `zstd-sys 2.0.16+zstd.1.5.7` (via
  backup/compression, parquet and WAL compression users).
- **Absent from `main_main/full` (all-features/oracle/test only):**
  `wasmtime 48.0.2` (optional `wasmtime-oracle` feature on
  `crates/gravity/expr/Cargo.toml` and
  `crates/gravity/backend/wasm/Cargo.toml`), `rustix 1.1.5` (via
  `wasmtime`/`wasmtime-internal-fiber` and `memfd`),
  `pin-project-lite 0.2.17` (via `futures-util`/`tracing` tooling/test
  dependencies), and direct `serde`/`serde_derive`.

This distinction matters for triage and priority, but **it is not used to
hide or ignore vulnerabilities**: `deny.toml` intentionally keeps
all-features coverage so optional/test graphs cannot drift, and every
finding below still needs either a dependency upgrade or an explicit,
reviewed exception with rationale and expiry (none added).

## 2. Baseline results (before W47 changes)

### 2.1 cargo-deny

`cargo deny check advisories bans licenses sources` exited **5** (the
release workflow step fails):

- **advisories: FAILED** — 53 vulnerability errors, 4 yanked-crate warnings.
  No unmaintained-crate warnings were reported by cargo-deny 0.22.3 in this
  run; `ignore = []` remains empty.
- **bans: ok** — 0 errors, 4 duplicate-version warnings.
- **licenses: FAILED** — 38 `unlicensed` errors for unpublished workspace
  members lacking `publish` metadata, plus 38 `no-license-field` warnings
  for those crates and 2 `license-not-encountered` warnings for unused
  allow-list entries `BSL-1.0` and `CC0-1.0`.
- **sources: ok** — 0 errors/warnings; crates.io only, 0 git dependencies,
  two intentional `[patch.crates-io]` path patches
  (`third_party/libmimalloc-sys`, `third_party/allocator-api2`) remain
  recognized as workspace/path packages.

`cargo deny check` (full) produced the same failures and exit status.

#### Vulnerabilities (53 entries, all advisories from the RustSec DB)

Severity is the RustSec CVSS rating where present (`not rated` when the
advisory has no CVSS score). The "upgrade" column is the advisory's
patched-version constraint; a single upgrade satisfying the latest
constraint fixes the earlier advisories for that crate.

| Advisory | Crate / version | Severity | Patched/upgrade constraint |
| --- | --- | --- | --- |
| `RUSTSEC-2026-0649` | `serde_json` 1.0.151 | not rated | Upgrade to >=1.0.157 |
| `RUSTSEC-2026-0650` | `serde_json` 1.0.151 | not rated | Upgrade to >=1.0.157 |
| `RUSTSEC-2026-0659` | `serde_json` 1.0.151 | not rated | Upgrade to >=1.0.156 |
| `RUSTSEC-2026-0315` | `wasmtime` 48.0.2 | 5.7 (medium) | Upgrade to >=48.0.3, <49.0.0 OR >=49.0.1 |
| `RUSTSEC-2026-0316` | `wasmtime` 48.0.2 | 1 (low) | Upgrade to >=36.0.16, <37.0.0 OR >=48.0.3, <49.0.0 OR >=49.0.1 |
| `RUSTSEC-2026-0325` | `wasmtime` 48.0.2 | 5.9 (medium) | Upgrade to >=48.0.4, <49.0.0 OR >=49.0.2 |
| `RUSTSEC-2026-0326` | `wasmtime` 48.0.2 | 5.7 (medium) | Upgrade to >=48.0.4, <49.0.0 OR >=49.0.2 |
| `RUSTSEC-2026-0327` | `wasmtime` 48.0.2 | 9.3 (critical) | Upgrade to >=48.0.4, <49.0.0 OR >=49.0.2 |
| `RUSTSEC-2026-0353` | `wasmtime` 48.0.2 | 5.9 (medium) | Upgrade to >=48.0.6, <49.0.0 OR >=49.0.3 |
| `RUSTSEC-2026-0354` | `wasmtime` 48.0.2 | 5.9 (medium) | Upgrade to >=48.0.6, <49.0.0 OR >=49.0.3 |
| `RUSTSEC-2026-0355` | `wasmtime` 48.0.2 | 5.9 (medium) | Upgrade to >=48.0.6, <49.0.0 OR >=49.0.3 |
| `RUSTSEC-2026-0356` | `wasmtime` 48.0.2 | 5.3 (medium) | Upgrade to >=48.0.6, <49.0.0 OR >=49.0.3 |
| `RUSTSEC-2026-0357` | `wasmtime` 48.0.2 | 5.9 (medium) | Upgrade to >=48.0.6, <49.0.0 OR >=49.0.3 |
| `RUSTSEC-2026-0358` | `wasmtime` 48.0.2 | 5.9 (medium) | Upgrade to >=48.0.6, <49.0.0 OR >=49.0.3 |
| `RUSTSEC-2026-0359` | `wasmtime` 48.0.2 | 5.3 (medium) | Upgrade to >=48.0.6, <49.0.0 OR >=49.0.3 |
| `RUSTSEC-2026-0361` | `wasmtime` 48.0.2 | 5.9 (medium) | Upgrade to >=48.0.6, <49.0.0 OR >=49.0.3 |
| `RUSTSEC-2026-0362` | `wasmtime` 48.0.2 | 5.9 (medium) | Upgrade to >=48.0.6, <49.0.0 OR >=49.0.3 |
| `RUSTSEC-2026-0363` | `wasmtime` 48.0.2 | 6.2 (medium) | Upgrade to >=36.0.18, <37.0.0 OR >=48.0.6, <49.0.0 OR >=49.0.3 |
| `RUSTSEC-2026-0364` | `wasmtime` 48.0.2 | 2.1 (low) | Upgrade to >=48.0.6, <49.0.0 OR >=49.0.3 |
| `RUSTSEC-2026-0378` | `wasmtime` 48.0.2 | 5.7 (medium) | Upgrade to >=48.0.7, <49.0.0 OR >=49.0.4 |
| `RUSTSEC-2026-0379` | `wasmtime` 48.0.2 | 9.9 (critical) | Upgrade to >=36.0.19, <37.0.0 OR >=48.0.7, <49.0.0 OR >=49.0.4 |
| `RUSTSEC-2026-0422` | `wasmtime` 48.0.2 | 1.8 (low) | Upgrade to >=48.0.8, <49.0.0 OR >=49.0.5, <50.0.0 OR >=50.0.1 |
| `RUSTSEC-2026-0423` | `wasmtime` 48.0.2 | not rated | Upgrade to >=48.0.8, <49.0.0 OR >=49.0.5, <50.0.0 OR >=50.0.1 |
| `RUSTSEC-2026-0424` | `wasmtime` 48.0.2 | not rated | Upgrade to >=36.0.20, <37.0.0 OR >=48.0.8, <49.0.0 OR >=49.0.5, <50.0.0 OR >=50.0.1 |
| `RUSTSEC-2026-0566` | `wasmtime` 48.0.2 | not rated | Upgrade to >=36.0.21, <37.0.0 OR >=48.0.9, <49.0.0 OR >=49.0.6, <50.0.0 OR >=50.0.2 |
| `RUSTSEC-2026-0567` | `wasmtime` 48.0.2 | not rated | Upgrade to >=48.0.9, <49.0.0 OR >=49.0.6, <50.0.0 OR >=50.0.2 |
| `RUSTSEC-2026-0568` | `wasmtime` 48.0.2 | 4.7 (medium) | Upgrade to >=48.0.9, <49.0.0 OR >=49.0.6, <50.0.0 OR >=50.0.2 |
| `RUSTSEC-2026-0569` | `wasmtime` 48.0.2 | not rated | Upgrade to >=36.0.21, <37.0.0 OR >=48.0.9, <49.0.0 OR >=49.0.6, <50.0.0 OR >=50.0.2 |
| `RUSTSEC-2026-0570` | `wasmtime` 48.0.2 | 2.2 (low) | Upgrade to >=48.0.9, <49.0.0 OR >=49.0.6, <50.0.0 OR >=50.0.2 |
| `RUSTSEC-2026-0571` | `wasmtime` 48.0.2 | not rated | Upgrade to >=36.0.21, <37.0.0 OR >=48.0.9, <49.0.0 OR >=49.0.6, <50.0.0 OR >=50.0.2 |
| `RUSTSEC-2026-0572` | `wasmtime` 48.0.2 | 3.1 (low) | Upgrade to >=48.0.9, <49.0.0 OR >=49.0.6, <50.0.0 OR >=50.0.2 |
| `RUSTSEC-2026-0573` | `wasmtime` 48.0.2 | not rated | Upgrade to >=48.0.9, <49.0.0 OR >=49.0.6, <50.0.0 OR >=50.0.2 |
| `RUSTSEC-2026-0633` | `wasmtime` 48.0.2 | 6.1 (medium) | Upgrade to >=36.0.24, <37.0.0 OR >=48.0.11, <49.0.0 OR >=50.0.4, <51.0.0 OR >=51.0.1 |
| `RUSTSEC-2026-0634` | `wasmtime` 48.0.2 | 9.8 (critical) | Upgrade to >=36.0.24, <37.0.0 OR >=48.0.11, <49.0.0 OR >=50.0.4, <51.0.0 OR >=51.0.1 |
| `RUSTSEC-2026-0635` | `wasmtime` 48.0.2 | 6 (medium) | Upgrade to >=48.0.11, <49.0.0 OR >=50.0.4 |
| `RUSTSEC-2026-0636` | `wasmtime` 48.0.2 | 2.3 (low) | Upgrade to >=48.0.11, <49.0.0 OR >=50.0.4, <51.0.0 OR >=51.0.1 |
| `RUSTSEC-2026-0637` | `wasmtime` 48.0.2 | 9.8 (critical) | Upgrade to >=36.0.24, <37.0.0 OR >=48.0.11, <49.0.0 OR >=50.0.4, <51.0.0 OR >=51.0.1 |
| `RUSTSEC-2026-0638` | `wasmtime` 48.0.2 | 7.5 (high) | Upgrade to >=36.0.24, <37.0.0 OR >=48.0.11, <49.0.0 OR >=50.0.4, <51.0.0 OR >=51.0.1 |
| `RUSTSEC-2026-0639` | `wasmtime` 48.0.2 | 7.5 (high) | Upgrade to >=36.0.24, <37.0.0 OR >=48.0.11, <49.0.0 OR >=50.0.4, <51.0.0 OR >=51.0.1 |
| `RUSTSEC-2026-0640` | `wasmtime` 48.0.2 | 3.3 (low) | Upgrade to >=36.0.24, <37.0.0 OR >=48.0.11, <49.0.0 OR >=50.0.4, <51.0.0 OR >=51.0.1 |
| `RUSTSEC-2026-0641` | `wasmtime` 48.0.2 | 6 (medium) | Upgrade to >=48.0.11, <49.0.0 OR >=50.0.4, <51.0.0 OR >=51.0.1 |
| `RUSTSEC-2026-0642` | `wasmtime` 48.0.2 | 3.7 (low) | Upgrade to >=36.0.24, <37.0.0 OR >=48.0.11, <49.0.0 OR >=50.0.4, <51.0.0 OR >=51.0.1 |
| `RUSTSEC-2026-0643` | `wasmtime` 48.0.2 | 2.3 (low) | Upgrade to >=48.0.11, <49.0.0 OR >=50.0.4, <51.0.0 OR >=51.0.1 |
| `RUSTSEC-2026-0646` | `wasmtime` 48.0.2 | 6 (medium) | Upgrade to >=36.0.24, <37.0.0 OR >=48.0.11, <49.0.0 OR >=50.0.4, <51.0.0 OR >=51.0.1 |
| `RUSTSEC-2026-0647` | `wasmtime` 48.0.2 | 5.3 (medium) | Upgrade to >=48.0.11, <49.0.0 OR >=50.0.4 |
| `RUSTSEC-2026-0648` | `wasmtime` 48.0.2 | 2.3 (low) | Upgrade to >=36.0.24, <37.0.0 OR >=48.0.11, <49.0.0 OR >=50.0.4, <51.0.0 OR >=51.0.1 |
| `RUSTSEC-2026-0691` | `wasmtime` 48.0.2 | 6 (medium) | Upgrade to >=36.0.25, <37.0.0 OR >=48.0.12, <49.0.0 OR >=50.0.5, <51.0.0 OR >=51.0.2 |
| `RUSTSEC-2026-0692` | `wasmtime` 48.0.2 | 7.7 (high) | Upgrade to >=48.0.12, <49.0.0 OR >=50.0.5, <51.0.0 OR >=51.0.2 |
| `RUSTSEC-2026-0693` | `wasmtime` 48.0.2 | not rated | Upgrade to >=36.0.25, <37.0.0 OR >=48.0.12, <49.0.0 OR >=50.0.5, <51.0.0 OR >=51.0.2 |
| `RUSTSEC-2026-0391` | `zstd` 0.13.3 | not rated | Upgrade to ^0.13.4 OR >=0.14.3 |
| `RUSTSEC-2026-0398` | `zstd-safe` 7.2.4 | not rated | Upgrade to ^7.4.0 OR >=8.2.0 |
| `RUSTSEC-2026-0403` | `zstd-safe` 7.2.4 | not rated | Upgrade to ^7.4.0 OR >=8.2.0 |
| `RUSTSEC-2026-0410` | `zstd-sys` 2.0.16+zstd.1.5.7 | not rated | Upgrade to >=2.1.2 |

All 46 `wasmtime 48.0.2` advisories are fixed by upgrading within the
existing `wasmtime = "48"` requirement to `>=48.0.12` (or to a newer
supported line: `>=50.0.5, <51.0.0` or `>=51.0.2`). The 3 `serde_json
1.0.151` advisories are fixed by `>=1.0.157` (or `>=1.0.156` for
`RUSTSEC-2026-0659`). The `zstd` stack is fixed by `zstd >=0.13.4`
(or `>=0.14.3`), `zstd-safe ^7.4.0` (or `>=8.2.0`), and `zstd-sys >=2.1.2`.

#### Yanked crates (4 warnings)

| Crate / version | Context | Suggested action |
| --- | --- | --- |
| `serde` 1.0.229 | Yanked in lockfile; all-features/test graph | Refresh to a non-yanked release (together with `serde_core`/`serde_derive`) |
| `serde_core` 1.0.229 | Yanked; used by shipped `serde_json 1.0.151`; `serde 1.0.229` pins it `=1.0.229` | Update the `serde` + `serde_core` + `serde_derive` set together |
| `serde_derive` 1.0.229 | Yanked; all-features/test graph | Same refresh as `serde` |
| `pin-project-lite` 0.2.17 | Yanked; via `futures-util 0.3.34` / `tracing 0.1.44` (not shipped `main_main/full`) | Update to the next non-yanked patch release |

#### Duplicate versions (4 warnings; bans check ok)

| Crate | Versions in `Cargo.lock` | Triage |
| --- | --- | --- |
| `getrandom` | 0.2.17 / 0.4.3 | Warning only; triage on dependency updates, no blanket skip |
| `hashbrown` | 0.16.1 / 0.17.1 | Warning only; triage on dependency updates |
| `syn` | 2.0.119 / 3.0.10 | Warning only; proc-macro transition duplicate |
| `windows-sys` | 0.59.0 / 0.61.2 | Warning only; Windows target only |

#### License/source findings (38 unlicensed errors, all fixed in W47)

The 38 workspace members missing both `publish` and `license` metadata
were (by manifest directory):

```text
crates/backend/access/heap/heapam_handler
crates/backend/access/table/tableam_vocab
crates/backend/catalog/catalog_indexing
crates/backend/catalog/catalog_storage
crates/backend/catalog/pg_conversion
crates/backend/catalog/storage_xlog
crates/backend/commands/event_trigger
crates/backend/commands/event_trigger_seams
crates/backend/commands/extension_seams
crates/backend/commands/foreigncmds_seams
crates/backend/commands/sequence
crates/backend/commands/sequence_seams
crates/backend/commands/sequence_xlog
crates/backend/commands/tablecmds
crates/backend/commands/typecmds
crates/backend/commands/typecmds_seams
crates/backend/executor/execgrouping
crates/backend/executor/execreplication
crates/backend/executor/instrument
crates/backend/optimizer/path/allpaths
crates/backend/optimizer/path/equivclass
crates/backend/optimizer/path/indxpath
crates/backend/parser/parse_utilcmd
crates/backend/replication/logical/proto
crates/backend/replication/logical/relation
crates/backend/replication/logical/worker
crates/backend/replication/origin
crates/backend/rewrite/rewrite_define_seams
crates/backend/rewrite/rewrite_manip
crates/backend/storage/ipc/standby
crates/backend/utils/adt/domains
crates/backend/utils/adt/expandedrecord
crates/backend/utils/adt/expandedrecord_seams
crates/backend/utils/adt/pgstatfuncs
crates/backend/utils/cache/cache_evtcache
crates/backend/utils/fmgr/funcapi_srf
crates/backend/utils/mb/conv
crates/contrib/pgoutput
```

They had no `license` expression and no `publish = false` (so cargo-deny
could not treat them as private via `[licenses.private] ignore = true`).
The 212 crates.io dependencies all had resolvable license data accepted by
the allow-list; the two unused allow-list entries caused only
`license-not-encountered` warnings. No external crate triggered an
unlicensed/denied-license error.

### 2.2 cargo-audit

`cargo audit` (0.23.0) exited **1**:

```text
error: 53 vulnerabilities found!
warning: 15 allowed warnings found
```

The 53 vulnerabilities are the same set as cargo-deny advisories above
(`serde_json` 3, `wasmtime` 46, `zstd` 1, `zstd-safe` 2, `zstd-sys` 1).
The 15 warnings break down as 11 `unsound` advisories and 4 `yanked`
crates:

| Warning | Advisory | Crate / version | Title | Patched version |
| --- | --- | --- | --- | --- |
| unsound | `RUSTSEC-2026-0486` | `rustix` 1.1.5 | xattr functions mark unwritten bytes as initialized when given a zero-length buffer | `>=1.1.6` |
| unsound | `RUSTSEC-2026-0395` | `zstd-safe` 7.2.4 | Use-after-free with `CParameter::StableInBuffer` | `^7.4.0` or `>=8.2.0` |
| unsound | `RUSTSEC-2026-0396` | `zstd-safe` 7.2.4 | `Seekable` reads a NULL or out-of-bounds seek table | `^7.4.0` or `>=8.2.0` |
| unsound | `RUSTSEC-2026-0397` | `zstd-safe` 7.2.4 | `OutBuffer::around_pos` exposes uninitialized memory | `^7.4.0` or `>=8.2.0` |
| unsound | `RUSTSEC-2026-0399` | `zstd-safe` 7.2.4 | Use-after-free through `init_using_cdict` and `init_using_ddict` | `^7.4.0` or `>=8.2.0` |
| unsound | `RUSTSEC-2026-0400` | `zstd-safe` 7.2.4 | Use-after-free of a dictionary after a one-shot call on a context with an open stream | `^7.4.0` or `>=8.2.0` |
| unsound | `RUSTSEC-2026-0401` | `zstd-safe` 7.2.4 | Out-of-bounds read in `train_from_buffer` when sample sizes overflow | `^7.4.0` or `>=8.2.0` |
| unsound | `RUSTSEC-2026-0402` | `zstd-safe` 7.2.4 | Heap buffer overflow in `CCtx::try_clone` on a multithreaded context | `^7.4.0` or `>=8.2.0` |
| unsound | `RUSTSEC-2026-0404` | `zstd-safe` 7.2.4 | Double free in `DCtx::try_clone` | `^7.4.0` or `>=8.2.0` |
| unsound | `RUSTSEC-2026-0405` | `zstd-safe` 7.2.4 | Out-of-bounds read with an out-of-range `InBuffer::pos` | `^7.4.0` or `>=8.2.0` |
| unsound | `RUSTSEC-2026-0406` | `zstd-safe` 7.2.4 | Use-after-free when changing a multithreaded context with an unfinished frame | `^7.4.0` or `>=8.2.0` |
| yanked | — | `pin-project-lite` 0.2.17 | — | next non-yanked release |
| yanked | — | `serde` 1.0.229 | — | next non-yanked release (update family together) |
| yanked | — | `serde_core` 1.0.229 | — | next non-yanked release (update family together) |
| yanked | — | `serde_derive` 1.0.229 | — | next non-yanked release (update family together) |

**Tool-coverage observation:** cargo-deny 0.22.3 reported the 53
vulnerabilities and 4 yanked entries but did **not** emit the 11 `unsound`
warnings that cargo-audit reported. Keep both tools in the baseline/gate
candidate list until cargo-deny's advisory coverage/configuration for
`unsound` is confirmed on the pinned version; do not drop cargo-audit as a
"duplicate" check.

### 2.3 cargo-vet status

`cargo vet` is not installed/configured in this checkout and there is no
committed audit store or trust policy. It was not run; adopting cargo-vet
(0.10.5 candidate) for third-party trust evidence remains an evaluation item
for GA, not a prerequisite for this baseline. Do not claim a cargo-vet
result until an audit store and policy are committed.

## 3. Changes made in W47 and justification

1. **Fixed 38 unlicensed workspace members** by adding one metadata line,
   `publish.workspace = true`, to each of the 38 `Cargo.toml` manifests
   listed in §2.1 (matching the existing 908 unpublished workspace
   manifests, which inherit `[workspace.package] publish = false`). This is
   metadata-only; it does not guess a license, does not change crate code or
   dependency requirements, and lets `[licenses.private] ignore = true`
   apply as designed. Verified with `cargo metadata --no-deps --locked`
   (success inside the container) and a rerun of cargo-deny licenses
   (green). No other `Cargo.toml` fields were changed.
2. **Updated `deny.toml` comments/allow-list without weakening policy:**
   - Recorded the online baseline result and graph distinction in the
     header; replaced the stale "38 manifests currently omit..." and
     "first online run required" notes.
   - Removed the two unused license allow-list entries (`BSL-1.0`,
     `CC0-1.0`) that caused `license-not-encountered` warnings in the full
     online graph. Re-add only after review if a future dependency requires
     one.
   - Corrected the `[bans]` duplicate-version comment to the actual baseline
     duplicates (`getrandom`, `hashbrown`, `syn`, `windows-sys`).
   - **Did not add any `[advisories] ignore`, license clarification, or
     bans skip.** Vulnerabilities remain denied and `cargo deny check` stays
     red until dependency fixes land.
3. **Added this baseline report and the reusable helper**
   `scripts/release/supply_chain_audit.sh`.
4. **Updated `docs/release/supply-chain.md` and
   `docs/security/hardening.md` minimally** to point at the executed
   baseline and current failing advisories/commands; no release workflow
   edits were needed (the existing `supply-chain` job already pins
   cargo-deny `0.22.3` and runs the exact command, so no pin/command
   correction was required).
5. **Did not bump dependencies or edit `Cargo.lock`/Rust source** in this
   task. The shipped `serde_json`/`zstd` advisories require a reviewed
   lockfile/dependency update (tracked in §4); ignoring them would hide
   real vulnerabilities.

### Final status after W47 changes

`cargo deny check advisories bans licenses sources` again exited **1** (only
advisories remain as errors; release workflow command still fails closed):

```text
advisories FAILED: 53 errors, 4 warnings, 0 notes
          bans ok: 0 errors, 4 warnings, 0 notes
      licenses ok: 0 errors, 0 warnings, 1139 notes
       sources ok: 0 errors, 0 warnings, 0 notes
```

`cargo deny check` (full) exited **1** with the same summary.
`cargo audit` still reports the same 53 vulnerabilities and 15 allowed
warnings (metadata-only manifest edits do not change `Cargo.lock`).
**Licenses, bans (warnings only), and sources are green; advisories are the
remaining hard blocker.**

## 4. Remaining blockers and owner decisions

| Priority | Finding / blocker | Scope / reachability | Owner | Required action / decision |
| --- | --- | --- | --- | --- |
| P0 | `serde_json 1.0.151`: `RUSTSEC-2026-0649`, `-0650`, `-0659` | **Shipped** `main_main/full` via `instaux`, which deserializes instance-aux HTTP JSON bodies | Dependency owner + W4 (deny.toml) | Update to `serde_json >=1.0.157` in `Cargo.lock`/workspace deps, run aux/JSON tests, review lockfile. Do not ignore. |
| P0 | `zstd 0.13.3` `RUSTSEC-2026-0391`; `zstd-safe 7.2.4` `-0398`, `-0403` + 10 unsound warnings; `zstd-sys 2.0.16+zstd.1.5.7` `-0410` | **Shipped** `main_main/full` via backup/compression/parquet/WAL users. `-0410` is a WASM allocator-shim advisory, likely not native-reachable, but still flagged in the lockfile | Dependency owner + W4 | Update `zstd >=0.13.4` (or `>=0.14.3`), `zstd-safe ^7.4.0`/`>=8.2.0`, `zstd-sys >=2.1.2`; verify API compatibility and compression/parquet/WAL tests. Document whether `-0410` is unreachable on native targets if an exception is ever requested. |
| P1 | `wasmtime 48.0.2`: 46 advisories (5 critical/high CVSS entries among them: `RUSTSEC-2026-0379`, `-0327`, `-0634`, `-0637`, plus `-0638`/`-0639`/`-0692` high) | **Not shipped** `main_main/full`; optional `wasmtime-oracle` feature/tests only (`crates/gravity/expr`, `crates/gravity/backend/wasm`). All 46 fixed by `wasmtime >=48.0.12` within the `"48"` requirement | Dependency owner / gravity oracle owner | Upgrade `wasmtime` to `>=48.0.12` (or newer line) and refresh the lockfile; keep all-features coverage. If upgrade is deferred, require an explicit reachability decision and time-boxed exception (owner sign-off), not a silent ignore. |
| P1 | `rustix 1.1.5` unsound `RUSTSEC-2026-0486` | Not shipped `main_main/full`; via `wasmtime`/`memfd` | Dependency owner | Update `rustix >=1.1.6` (usually resolved by the `wasmtime`/lockfile refresh). |
| P1 | Yanked `serde 1.0.229`, `serde_core 1.0.229`, `serde_derive 1.0.229`, `pin-project-lite 0.2.17` | `serde_core` is in shipped graph via `serde_json`; others all-features/test | Dependency owner | Refresh lockfile to non-yanked releases; update the serde family together (`serde 1.0.229` pins `serde_core = 1.0.229`). |
| P2 | 4 duplicate-version warnings | Warning only (bans ok) | Dependency owner | Triage during the lockfile refresh; keep warn or add a justified `skip` with reason if a future policy lowers noise. Not a release gate failure today. |
| Decision | Release gating while advisories are red | `.github/workflows/release.yml` supply-chain job runs cargo-deny and fails on findings; no waiver branch in that step | W12/release-eng + maintainers | Block `v*` release tags until dependency remediation lands and cargo-deny is green (or a documented, reviewed exception with reachability analysis and expiry exists). Do not add ignores just to pass. |
| Decision | cargo-audit gate pin and nightly cadence | cargo-audit 0.23.0 verified locally; not yet in workflow at W47 | W12/release-eng | Resolved in config by W54 (§7): cargo-audit 0.23.0 pinned fail-closed in the release supply-chain job and weekly/manual `supply-chain.yml`; GitHub Actions run evidence still pending. |
| Decision | cargo-vet adoption | No audit store/policy | W12 + W4/maintainers | Evaluate before GA; if adopted commit the audit store/trust policy and wire `cargo vet --locked`; not a beta blocker. |

**Exact recommended remediation commands (for the dependency-fix task,
not run here; review resulting `Cargo.lock` diff):**

```bash
# Shipped advisories:
cargo update -p serde_json
cargo update -p zstd -p zstd-safe -p zstd-sys
# Oracle/test + lockfile hygiene:
cargo update -p wasmtime -p rustix
cargo update -p serde -p serde_core -p serde_derive
cargo update -p pin-project-lite
# Verify versions satisfy the patched constraints in §2.1, then rerun:
scripts/release/supply_chain_audit.sh --full
```

A plain `cargo update` is deliberately not prescribed: bump only the
named packages, confirm the resulting versions meet the advisory
constraints, review `Cargo.lock`, and run the relevant build/tests. Note
that `wasmtime` is pinned by `wasmtime = { version = "48", ... }` in
`Cargo.toml`; `cargo update -p wasmtime` can select `48.0.12+` without
changing the workspace requirement, but check whether a newer major line is
preferred when the oracle is next validated.

## 5. Concrete implementation plan: SBOM, signing/provenance, reproducibility, CI

Nothing in this section is implemented or claimed as done in W47 unless
explicitly marked verified. Each step names a candidate tool version and
exact command shape to make the follow-up implementation task concrete.

### 5.1 SBOM generation (TODO / GA blocking)

**Tooling candidates (verified available 2026-12-22; pin exact release +
checksum before enabling):**

- `cargo-cyclonedx` **0.5.10** (latest crates.io release; CLI help verified
  in the baseline container with `--format json --spec-version 1.5
  --features/--all-features/--target/--override-filename`).
- `syft` **v1.58.0** (latest GitHub release observed 2026-12-22; pin the
  release asset SHA-256 or a distroless/verified tool image by digest).

**Plan:**

1. **Shipped source SBOM (required per platform/release):** from a clean
   tagged checkout at the release commit, run pinned cargo-cyclonedx against
   the shipped crate/features for each target determinant (at minimum the
   Linux/macOS release targets; or `--target all` if a single multi-target
   SBOM is chosen):
   ```bash
   cargo cyclonedx \
     --manifest-path crates/backend/main/main_main/Cargo.toml \
     --format json --spec-version 1.5 \
     --features full \
     --target <target-triple> \
     --override-filename pgrust-<version>-<target>.cdx.json
   ```
   (Confirm output location and copy into the release artifact directory.)
   The primary SBOM must cover the shipped `main_main/full` dependency graph,
   workspace path crates, the two `third_party/` patches with their
   versions/licenses, `Cargo.lock` pins, and metadata linking the source
   commit/tag, `Cargo.lock` SHA-256, rustc/cargo version, features, and
   target triple.
2. **All-features / workspace inventory SBOM (alignment with `deny.toml`):**
   generate a clearly labelled second SBOM with `--all-features` (or a
   syft directory scan of the clean checkout including `Cargo.lock` and
   `third_party/`) so feature-gated/test/oracle crates such as `wasmtime`
   are visible as inventory, with a clear note that they are not in the
   shipped `main_main/full` binary. This keeps the SBOM aligned with
   `deny.toml`'s all-features audit while the shipped SBOM describes what
   is actually distributed.
3. **Container SBOM:** once the Docker image is published, run pinned syft
   against the immutable digest (never a mutable tag):
   ```bash
   syft malisper/pgrust@sha256:<image-digest> \
     -o cyclonedx-json=pgrust-<version>-container.cdx.json
   ```
   Also scan the image filesystem for PostgreSQL 18 client tools from the
   pinned `POSTGRES_BASE` digest and include AGPL license/notice metadata.
4. **Validation gate before publish:** parse JSON and assert `bomFormat ==
   "CycloneDX"`, expected `specVersion`, non-empty
   `metadata.component`/`components`, source commit/tag, `Cargo.lock`
   hash, and component counts checked against `Cargo.lock` (1,158 packages
   for workspace/all-features; shipped count filtered to the `full`
   graph). Record generator name/version and SBOM SHA-256 in the release
   notes and sign/attest the SBOM (see §5.2/§5.3). Attach as
   `pgrust-<version>*.cdx.json` and list it in `MANIFEST.txt`. Do not
   attach a placeholder SBOM.
5. **Optional cross-check:** evaluate `cargo sbom` or another CycloneDX
   generator as a second opinion; do not block on it if cargo-cyclonedx +
   syft outputs validate.

### 5.2 Release signing, tags, and key custody (TODO / GA blocking)

**Prefer keyless signing; no long-lived artifact software key.**

1. **Sigstore keyless (artifacts, SBOM, provenance):**
   - Use GitHub Actions OIDC in the release workflow with a protected
     `release` environment (required reviewers). Grant `id-token: write`
     and `attestations: write` only to the attestation job and `contents:
     read` there; keep `contents: write` only on the draft-release job.
   - Pin `actions/attest-build-provenance` (and any `cosign`/syft action)
     to a full commit SHA, never a mutable tag. Current workflow actions
     use major tags; SHA-pinning all actions and enabling Dependabot is a
     prerequisite before enabling signed release gates.
   - Attest each tarball and SBOM with `actions/attest-build-provenance`
     (Sigstore bundle + Rekor transparency log); optionally also create
     detached cosign blob signatures/bundles over `SHA256SUMS` and the SBOM
     (`cosign attest-blob` / `cosign sign-blob` with OIDC) and attach them
     as release assets.
   - Document verification in the release notes/checklist:
     ```bash
     gh attestation verify pgrust-<version>-<platform>.tar.gz \
       --repo <owner>/<repo>
     cosign verify-blob \
       --bundle <file>.bundle \
       --certificate-identity-regexp '^https://github\.com/<owner>/<repo>/\.github/workflows/release\.yml@refs/tags/v.*$' \
       --certificate-oidc-issuer https://token.actions.githubusercontent.com \
       <file>
     ```
     Verify identity/ref/workflow, not just signature presence. Do not
     advertise SLSA L3 (normal GitHub-hosted workflow is L2-like at best).
2. **macOS Developer ID + notarization (required for GA; removes ad-hoc
   Gatekeeper caveat):**
   - Secrets in the protected `release` environment only:
     `MACOS_SIGN_CERT_P12_BASE64`, `MACOS_SIGN_CERT_PASSWORD`,
     `MACOS_SIGN_IDENTITY`, `APPLE_NOTARY_KEY_ID`,
     `APPLE_NOTARY_ISSUER_ID`, `APPLE_NOTARY_KEY_P8_BASE64` (names already
     documented in `docs/release/process.md`). Never echo secrets or commit
     key material; create a temporary keychain and remove it plus notary
     key files in an `always()` step.
   - Sign Mach-O binaries before packaging so checksums cover signed
     bytes: `codesign --force --timestamp --options runtime --sign
     "$MACOS_SIGN_IDENTITY" <binary>`, verify `codesign --verify --strict
     --verbose=2`, and check hardened runtime.
   - Notarize with `xcrun notarytool submit --wait` and a chosen
     distributable (zip/pkg/dmg); staple where supported, verify with
     `xcrun stapler validate` / `spctl -a -vv`; document online vs stapled
     checks for tarballs. Fail closed for non-prerelease tags; prerelease
     waiver only if explicitly recorded in the release checklist/report.
   - Rotation: revoke/reissue Developer ID cert or API key at Apple, update
     encrypted secrets, record change; rotate on maintainer change.
3. **Tags and optional GPG/SSH signing:**
   - Require protected `v*` tags/branches and multi-maintainer release
     approval (repository settings, outside this worktree).
   - Use signed annotated tags (`git tag -s` or SSH-signed) once release
     keys exist, publish fingerprints/public keys in the repo/security docs,
     keep offline encrypted backup + revocation certificate, and prefer
     hardware-backed keys. Tag signing is separate from artifact/SBOM
     keyless signing.
4. **Docker Hub / image signing:**
   - Store a scoped repository token (or use OIDC/trusted publishing if
     available) in the protected `release` environment; rotate on
     maintainer changes; never use a personal password or fake credential.
   - Push multi-arch `malisper/pgrust:v<version>` + per-arch tags by digest;
     never move `latest` for a prerelease. Sign/attest the image digest with
     cosign keyless/`gh attestation verify` and attach the container SBOM
     attestation. Record immutable image digest(s) in release notes and
     `MANIFEST.txt`.

### 5.3 Provenance / SLSA-style attestations (TODO / GA blocking)

1. Generate one signed in-toto/SLSA provenance statement per artifact
   (tarball, SBOM, and container image digest) using GitHub OIDC keyless
   signing. Include: source repository/commit/tag; workflow path + ref +
   commit SHA; trigger/event and build invocation identity; toolchain
   versions (`rustc`, `cargo`, cargo-cyclonedx/syft versions); feature set
   (`main_main/full`, `--profile dist`); profile; `Cargo.lock` SHA-256
   (`c4a4798b...` at baseline); container base digests; subject artifact
   names + SHA-256 digests; and materials (source commit, lockfile, build
   image digest).
2. Attach the attestations/JSONL bundles to the draft release (or publish
   to the attestations store) and do not publish until a verification step
   on the draft succeeds (`gh attestation verify` on every tarball/SBOM).
3. For the container, once buildx publish exists, use
   `--provenance=true --sbom=true` (or explicit cosign attestation) and
   record the digest/attestation manifest in release metadata.
4. Keep `BUILD_INFO.json` + `SHA256SUMS` as secondary integrity metadata;
   never present same-channel checksums as authenticity proof. Start with
   SLSA Build L2-like claims only; L3 requires hardened builder/isolation
   review and must not be claimed before that review.

### 5.4 Reproducible builds (TODO / GA blocking)

1. **Hermetic inputs:** pin `RUST_IMAGE=rust:1.96.0-bookworm` (and the
   Debian/build container package set including RE2/perl/cc/pkg-config) by
   digest in `Dockerfile` and `scripts/build-image.sh`; keep
   `POSTGRES_BASE` digest-pinned; lock `Cargo.lock`; vendor crates or use a
   checksum-verified offline cache/mirror (`cargo vendor --locked` /
   `cargo build --offline --locked`). Audit `[patch.crates-io]` patches at
   every bump (mimalloc 9 patches including CVE-2026-74674; allocator-api2).
2. **Deterministic build environment:** set `CARGO_INCREMENTAL=0`,
   `TZ=UTC`, `LC_ALL=C`, clean/stable `CARGO_HOME` and target dir,
   `SOURCE_DATE_EPOCH` from the commit; adopt `--remap-path-prefix` mapping
   the checkout to `/build/pgrust` and evaluate `-C trim-paths` on pinned
   Rust 1.96.0; record linker/cc versions; avoid nondeterministic
   build-id/timestamps; keep the dormant x86_64 DT_RELR switch off until
   validated.
3. **Metadata:** record `Cargo.lock` SHA-256 and SBOM hash/digest in
   `BUILD_INFO.json`/provenance; keep build script deterministic tar
   packaging (already sorted members/modes/mtimes/gzip -n).
4. **Verification job:** add a reproducibility job that builds the same
   tag twice in clean environments (or rebuilds from source) and compares
   `SHA256SUMS`/binary/tarball hashes. Start with unsigned Linux tarballs;
   document allowed variance for signed macOS artifacts and PGO builds;
   pin PGO corpus/profdata and restore or remove missing PGO builder
   claims before advertising tuned artifacts. Do not claim bit-for-bit
   reproducibility until a two-build comparison passes and the recipe is
   recorded.

### 5.5 CI wiring: nightly vs release (TODO; W54 wired the audit gates, see §7)

**State at W47:** `.github/workflows/release.yml` has a `supply-chain`
job pinning cargo-deny `0.22.3` and running
`cargo deny check advisories bans licenses sources`. It would have failed on
the W47 lockfile because of the advisories in §2; that fail-closed behavior
was correct. It did not then run cargo-audit, produce SBOMs, sign/notarize,
or attest provenance; those TODOs are explicit fail-closed/warned gates.
**W54 update:** cargo-audit `0.23.0` and a weekly/manual
`.github/workflows/supply-chain.yml` are now wired fail-closed, and an
optional experimental SBOM step is gated on `vars.ENABLE_SBOM` (§7);
workflows still have no GitHub Actions execution evidence.

**Recommended sequence:**

1. **Dependency remediation first (separate focused PR, W4/dependency
   owner):** apply the upgrades in §4, regenerate and review `Cargo.lock`,
   rerun `scripts/release/supply_chain_audit.sh --full`; require
   `advisories ok` and `cargo audit` 0 vulnerabilities, with yanked/unsound
   warnings resolved or explicitly triaged. Re-evaluate whether any
   exception is genuinely needed; if so add reason + owner + expiry, never a
   blanket ignore.
2. **Release workflow supply-chain job (existing job, minimal additions
   after green):** pin `cargo-audit 0.23.0` alongside cargo-deny `0.22.3`
   (both installed `--locked` into a cached tool dir or pinned prebuilt
   checksum-verified binaries), run `cargo audit` after the cargo-deny
   command, and make both required. Keep the command fail-closed; keep
   cargo-deny's all-features graph (`deny.toml`) and do not replace it with
   a shipped-only graph. Optionally run `cargo deny check` full for
   consistency (same checks today).
3. **Scheduled/nightly online advisory job (no secrets):** add a
   scheduled (daily or weekly) + `workflow_dispatch` job — either in
   `.github/workflows/nightly.yml` or a dedicated audit workflow, with
   top-level `permissions: contents: read` — that runs the pinned online
   cargo-deny + cargo-audit against the default branch (and optionally
   release tags) with network access; upload logs/JSON or SARIF artifacts
   for triage and fail/notify on new advisories. This complements the
   offline nightly lanes and catches new RustSec advisories between
   releases without needing release credentials. Pin all actions by full
   commit SHA and enable Dependabot/Renovate for Cargo + Actions.
4. **Release SBOM/attestation/signing jobs:**
   - After build/package: a separate SBOM job (contents: read) generates
     and validates source + per-platform SBOMs with pinned cargo-cyclonedx
     0.5.10/syft v1.58.0, uploads them as workflow artifacts; release job
     downloads and attaches them + lists hashes in `MANIFEST.txt`.
   - A provenance/attestation job (permissions `id-token: write`,
     `attestations: write`, `contents: read`) attests tarballs/SBOMs and
     produces/attaches signed provenance; a verification step runs
     `gh attestation verify` before publish. If secrets/signing are not
     configured: warn only for prerelease with an explicit checklist
     waiver, fail closed for non-prerelease (as already scaffolded).
   - macOS signing/notarization stays gated on the protected `release`
     environment secrets and fails closed for GA until implemented and
     tested on a draft release; temporary keychain cleanup in `always()`.
   - Docker publish/digest/container SBOM/provenance job gated on protected
     registry credentials; multi-arch buildx with pinned bases; record
     digest(s) and never move `latest` for a prerelease.
   - Pin every third-party action to a commit SHA before enabling any
     signing/attestation job; protect `v*` tags and `release` environment;
     record all verification commands in release notes/runbook.
5. **Ordering and verification:** preflight → supply-chain (cargo-deny +
   cargo-audit green) → build/package → SBOM + provenance/sign → draft
   release → operator verifies checksums, SBOM JSON, attestation
   verification (`gh attestation verify`/cosign), macOS `codesign`/`spctl`
   and artifact smoke test per `RELEASE_CHECKLIST.md` → publish manually
   (prerelease flag for `-beta`/`-rc`). Never claim an unimplemented gate
   or attach placeholder SBOM/provenance/signatures.

## 6. W52 dependency remediation and final audit (2026-12-22)

W52 resolved the baseline advisories by refreshing `Cargo.lock` to fixed
releases. No Rust source, workspace `Cargo.toml` version requirement,
workflow, or `deny.toml` policy was changed: the existing `"1"`/`"0.13"`/
`"48"` workspace requirements already allow the patched versions, and
`deny.toml` keeps `ignore = []` unchanged (no advisories were silenced).
Only the `deny.toml` header comment was updated to record the green result.

Branch `swarm/w52-deps-remediation` (base `77712b6853`).
Baseline `Cargo.lock` SHA-256:
`c4a4798be66691319c616d8d79ba285618efcbee213cbaa9c3586603be722e7c`.
Remediated `Cargo.lock` SHA-256:
`cc76620c89f8002ca088bbabde6b7f4b6a9155c262a858411c6bf2b2c3e786bd`.

### Exact update commands

Run in the `rust:1.96-bookworm` container (linux/arm64, Rust/Cargo 1.96.1)
with the host Cargo registry cache mounted at `/cache/cargo-home`:

```bash
cargo update -p serde_json -p zstd -p zstd-safe -p zstd-sys \
  -p wasmtime -p rustix -p serde -p serde_core -p serde_derive \
  -p pin-project-lite
# The first pass selected wasmtime 48.0.3; pin the patched 48.0.12 release
# (loads the aligned cranelift/pulley/wasmparser patch set):
cargo update -p wasmtime --precise 48.0.12
```

`Cargo.lock` still has 1,158 packages (946 workspace/path + 212 crates.io),
with no packages added or removed; 37 packages were updated across the
targeted dependency families:

| Package | Baseline | Remediated | Fixes |
| --- | --- | --- | --- |
| `serde_json` | 1.0.151 | **1.0.157** | `RUSTSEC-2026-0649`, `-0650`, `-0659` |
| `zstd` | 0.13.3 | **0.13.6** | `RUSTSEC-2026-0391` |
| `zstd-safe` | 7.2.4 | **7.4.2** | `RUSTSEC-2026-0398`, `-0403` + 10 `unsound` warnings |
| `zstd-sys` | 2.0.16+zstd.1.5.7 | **2.2.0+zstd.1.6.0** | `RUSTSEC-2026-0410` |
| `wasmtime` (+ `wasmtime-environ`, `wasmtime-internal-*` 8 crates) | 48.0.2 | **48.0.12** | all 46 `wasmtime` advisories |
| `pulley-interpreter`, `pulley-macros` | 48.0.2 | **48.0.12** | transitive wasmtime alignment |
| `cranelift-*` (13 crates) | 0.135.2 | **0.135.12** | transitive wasmtime alignment |
| `wasm-encoder`, `wasmparser`, `wasmprinter` | 0.254.0 | **0.254.2** | transitive wasmtime alignment |
| `rustix` | 1.1.5 | **1.1.6** | `RUSTSEC-2026-0486` (`unsound`) |
| `serde`, `serde_core`, `serde_derive` | 1.0.229 | **1.0.230** | yanked -> non-yanked family |
| `pin-project-lite` | 0.2.17 | **0.2.19** | yanked -> non-yanked |

### Compatibility validation

All commands ran with `--locked`; check commands were `--offline` after
`cargo fetch --locked`:

- `cargo metadata --locked --no-deps` — success.
- `cargo xtask check workspace-deps --enforce` — success.
- `cargo check --locked --offline -p instaux -p basebackup_compress
  -p compression -p parquet_read -p pgrc_codec -p xlogreader -p xloginsert`
  — success (shipped `serde_json` and `zstd` users).
- `cargo check --locked --offline -p gravity_expr -p gravity_wasm
  --features gravity_expr/wasmtime-oracle,gravity_wasm/wasmtime-oracle`
  — success (optional `wasmtime-oracle` feature and `rustix`).
- `cargo check --locked --offline -p main_main --features main_main/full`
  — success (full shipped dependency graph; 46s with warm target cache).

No crate code compatibility changes were required.

### Final online supply-chain audit

Ran `scripts/release/supply_chain_audit.sh --full` in
`rust:1.96-bookworm` with `cargo-deny 0.22.3` and `cargo-audit 0.23.0`
(`rustc`/`cargo` 1.96.1, online network access; advisory DB 1,673
advisories loaded):

```text
=== cargo deny check advisories bans licenses sources ===
advisories ok, bans ok, licenses ok, sources ok
EXIT: 0
=== cargo deny check ===
advisories ok, bans ok, licenses ok, sources ok
EXIT: 0
=== cargo audit ===
Loaded 1673 security advisories
Scanning Cargo.lock for vulnerabilities (1158 crate dependencies)
EXIT: 0
== supply-chain audit finished (status=0) ==
```

- `cargo-deny`: 0 vulnerabilities, 0 yanked warnings, 0 unmaintained
  warnings, 0 license/source errors; `bans` retains only the 4 existing
  duplicate-version warnings (`getrandom`, `hashbrown`, `syn`,
  `windows-sys`), which are non-failing. No `deny.toml` ignore, license, or
  bans-skip entries were added.
- `cargo-audit`: 0 vulnerabilities and 0 allowed warnings (the 11 `unsound`
  and 4 yanked warnings are gone).
- The existing release workflow `supply-chain` job (cargo-deny 0.22.3
  running `cargo deny check advisories bans licenses sources`) should now
  pass against the committed lockfile.

Remaining supply-chain items are non-advisory GA work already tracked in
§4/§5: pin `cargo-audit 0.23.0` and a scheduled online audit job in CI
(now wired in workflow config by W54, §7; GitHub Actions run evidence still
pending), SBOM generation/attachment, signing/notarization, provenance
attestations, reproducible builds, and optional `cargo-vet` evaluation.

## 7. CI wiring (W54, 2026-12-22)

W54 wired the online advisory gates into workflow configuration without
changing `Cargo.lock`, Rust sources, `deny.toml`, or the W52 audit results.
**No GitHub Actions workflow has been executed for this change yet**; only
local YAML parsing (`ruby -ryaml`), `actionlint`, `bash -n`, `shellcheck`,
and `scripts/ci/check_doc_paths.py` were run in the worktree. There is still
no GitHub Actions run URL or artifact evidence. The first scheduled or
manual run must confirm tool installation, network access, RustSec advisory
DB fetch, cache behavior, and log/summary output on `ubuntu-24.04`.

### 7.1 Weekly/manual audit workflow

New `.github/workflows/supply-chain.yml`:

- Triggers: weekly `schedule` (`23 4 * * 1`, Monday 04:23 UTC) and
  `workflow_dispatch`; `permissions: contents: read`; `env` pins
  `CARGO_DENY_VERSION: "0.22.3"` and `CARGO_AUDIT_VERSION: "0.23.0"`;
  concurrency group `supply-chain-${{ github.ref }}` with
  `cancel-in-progress: false`; two independent jobs on `ubuntu-24.04` with
  `timeout-minutes: 40`.
- `cargo-deny` job: restores/caches `~/.cargo/bin/cargo-deny` with
  `actions/cache@v4` keyed on `runner.os` + version, installs
  `cargo-deny 0.22.3` with `cargo install --locked`, verifies the reported
  version (`cargo deny --version`), and runs
  `cargo deny check advisories bans licenses sources` fail closed.
- `cargo-audit` job: same cache/install/version-verify pattern for
  `cargo-audit 0.23.0`, then runs `cargo audit` fail closed. It needs
  outbound network access to fetch the RustSec advisory DB (cargo-audit
  fetches it automatically) and crates.io data; no repository secrets are
  used.
- Both jobs install `pkg-config libssl-dev` (build toolchain headers),
  tee check output to `$RUNNER_TEMP/supply-chain/*.log`, upload logs as
  workflow artifacts (`supply-chain-cargo-deny-log` /
  `supply-chain-cargo-audit-log`, 30-day retention, `if: always()`), and
  write pass/fail summaries to `$GITHUB_STEP_SUMMARY` (also `if: always()`).
  Any tool install/version mismatch or finding exits non-zero.
- `scripts/release/supply_chain_audit.sh` remains the local/Docker
  equivalent; `--deny-only` and `--audit-only` mirror the two jobs. The
  Docker default and environment version overrides are unchanged; keep the
  versions aligned with the workflows.

### 7.2 Release workflow changes

`.github/workflows/release.yml` `supply-chain` job (now
`timeout-minutes: 40`) verifies `deny.toml`, installs and version-verifies
`cargo-deny 0.22.3`, runs `cargo deny check advisories bans licenses
sources`, installs and version-verifies `cargo-audit 0.23.0`, and runs
`cargo audit`; both gates run before `build` and `release` and fail closed.
The remaining non-prerelease TODO block in that job now covers only
validated SBOM attachment and signed provenance attestations (prerelease
still warns and proceeds; non-prerelease still fails closed); the draft
release job's SBOM/provenance warning/failure block is unchanged.

An optional CycloneDX source-SBOM step was added to the `supply-chain` job by
W54, gated on repository variable `vars.ENABLE_SBOM == 'true'`. **W76
validation (2026-12-22):** the original command used
`--override-filename pgrust-<version>-source.cdx.json` (cargo-cyclonedx
0.5.10 appends `.json`, yielding `.cdx.json.json`) and expected the file in
`target/sbom/` although cargo-cyclonedx emits one SBOM per workspace member
(944 files); that step would fail its `find`/copy. The updated step installs
pinned `cargo-cyclonedx 0.5.10` and calls the validated
`scripts/release/generate_sbom.sh --mode cargo-cyclonedx --local --repo
"$GITHUB_WORKSPACE" --version "$VERSION" --source-date-epoch
"$SOURCE_DATE_EPOCH" --output target/sbom/pgrust-<version>-source.cdx.json`,
which runs cargo-cyclonedx in a throwaway copy, copies the main_main/full
SBOM, validates JSON/metadata/components against `Cargo.lock`, and prints its
SHA-256; the upload step uses the explicit named path as artifact
`experimental-sbom`. The step and upload remain `continue-on-error: true`,
are **not** attached to the draft release, and do **not** satisfy the GA SBOM
gate. The optional step has not run on GitHub Actions yet; metadata
(commit, `Cargo.lock` sha256, all-features inventory SBOM) and container SBOM
via syft remain TODO; see
[`docs/release/sbom-validation.md`](sbom-validation.md). Leave
`vars.ENABLE_SBOM` unset until tested on a draft run.

### 7.3 Still TODO / not claimed

- No GitHub Actions execution evidence yet for `supply-chain.yml` or the
  updated `release.yml`; record real run URLs/output in the release record
  after the first hosted run.
- Actions remain pinned to major tags (`actions/checkout@v4`,
  `actions/cache@v4`, `actions/upload-artifact@v4`,
  `dtolnay/rust-toolchain@1.96.0`), not full commit SHAs; enable
  Dependabot/Renovate for Actions + Cargo.
- Release-gate SBOM attachment/signing/attestation, container SBOM,
  provenance/Sigstore attestations, macOS Developer ID signing +
  notarization, reproducible builds, and optional `cargo-vet` evaluation
  are unchanged TODOs/GA blockers (see §5 and `docs/release/supply-chain.md`).

## 8. Release dry-run workflow SBOM/audit path (W137, 2026-12-23)

W137 added `.github/workflows/release-dry-run.yml`, an opt-in branch
`workflow_dispatch` dry-run of the release flow. Its `supply-chain` job runs
the same pinned fail-closed gates as `release.yml` (`cargo-deny 0.22.3`
advisories/bans/licenses/sources, `cargo-audit 0.23.0`, required
`cargo-cyclonedx 0.5.10` source SBOM generated/validated by
`scripts/release/generate_sbom.sh`, uploaded as `source-sbom`) plus dist
packaging/smoke and deterministic `assemble_release_assets.sh` +
`--verify-only` bundle assembly. It does **not** run
`actions/attest-build-provenance`, `gh attestation verify`, release creation,
or macOS signing/notarization (no `id-token: write`/`attestations: write`/
`contents: write`); output is dry-run evidence only and does not replace the
tag-triggered `release.yml` draft/attestation gate.

Validated locally only (W137): workflow YAML parse/`actionlint`, extracted
`run:` `bash -n`, `shellcheck`, offline assembly fixture tests, and fixture
packaging/assembly. Hosted execution of both `release-dry-run.yml` and the
attestation-bearing `release.yml`/`supply-chain.yml` workflows remains
unexecuted; first hosted dry-run run URL and SBOM SHA-256 must be recorded in
the release record. Container SBOM/provenance, macOS signing/notarization,
remaining Action SHA pinning, and reproducible/container builds remain GA TODO.

## 9. W157 local Linux release dry-run supply-chain/assembly evidence (2026-12-23)

With hosted Actions disabled (`HTTP 422 Actions has been disabled for this
repository`), W157 ran a local Linux aarch64 equivalent of the
`release-dry-run.yml` packaging/SBOM/assembly/smoke path on clean commit
`43a5936828ebf478f5c0d503d2e293335644fa85` (see
[`release-artifact-validation.md`](release-artifact-validation.md) §9 and
[`sbom-validation.md`](sbom-validation.md) §10). Results: dist-profile
`main_main/full` six-binary build (359 s) and reproducible tarball
`pgrust-0.4-beta-linux-aarch64.tar.gz` (SHA-256
`05eceb3ac14a7f6dfb5819bb0ec45cdc688e2b9976edeee59e6aef9341604b7d`);
all six binaries max `GLIBC_2.34`; required source SBOM generated/validated by
`scripts/release/generate_sbom.sh` with `cargo-cyclonedx 0.5.10`
(SHA-256 `b5845a3f5891006f2129aca3dcc3e009ca88cb30f8401482730d54bfe896d526`);
`assemble_release_assets.sh` + `--verify-only` + `sha256sum -c SHA256SUMS`
PASS with deterministic `SHA256SUMS`/`MANIFEST.txt`; unpacked-tarball smoke in
`postgres:18 --network none --user postgres` PASS (`SMOKE_OK`, live
SQL/columnar + `pg_controldata`/`pg_checksums`/`pg_waldump`). No release
scripts required fixes, and no signature or attestation files were
created/faked. `cargo-deny 0.22.3`/`cargo-audit 0.23.0` and syft inventory
were not re-run in this W157 local dry-run (W52 baseline unchanged); the
hosted supply-chain job, hosted dry-run dispatch, tag-triggered release,
macOS signing/notarization, provenance attestation/verification, container
SBOM, and Linux x86_64 validation remain hosted/open blockers. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w157-release/`.


## 10. W160 local Linux x86_64 release dry-run supply-chain/assembly evidence (2026-12-23)

With hosted Actions disabled (`HTTP 422`), W160 ran the local Linux
**x86_64** equivalent of the release dry-run packaging/SBOM/assembly/smoke
path on clean current-main commit `f781be701d7086bc59bc558d45647dec6be47368`
under Docker `--platform linux/amd64` using digest-pinned Debian 12
`rust@sha256:a339861...` + Rust 1.96.0 and isolated caches under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w160-x86/` (host `~/.cargo` not
mounted writable; evidence outside repo). Results: dist-profile
`main_main/full` six-binary build (950.52 s under emulation); all six
stripped ELF64 x86-64 PIE binaries max **`GLIBC_2.34`**; reproducible
`pgrust-0.4-beta-linux-x86_64.tar.gz` (36,493,132 bytes, SHA-256
`4212f691b3060c9a7206fe77a42721f8a38074b955b9fab3b8de51e98efd855c`,
second run byte-identical, `dirty: false`); source SBOM via
`scripts/release/generate_sbom.sh` with pinned `cargo-cyclonedx 0.5.10`
(CycloneDX 1.5, 1,046 components all in 1,161-package `Cargo.lock`, SHA-256
`bae53c94efb64576fa5887cb88c38eb6f3d0d336952ec6b2f16685ef6afe07e7`);
`assemble_release_assets.sh` + deterministic rerun + `--verify-only` +
`sha256sum -c SHA256SUMS` PASS (`SHA256SUMS` SHA-256
`e144e024db7717c37d4676d9a88cc30bfca5cf9cd81e1cc3092d10a988631528`,
`MANIFEST.txt` SHA-256
`76d8e99843bf10d6f10d01ba18246af61b2d60d56e4b916be89a0841d0d2f9aa`); and
unpacked-tarball smoke in amd64
`postgres@sha256:5bf055c7e002... --network none --user postgres` PASS
(`SMOKE_OK`: sidecar + 888 internal checksums, six-binary version/help, fresh
`initdb`, `pg_controldata` 1800, `pg_checksums` 0 bad/version 1, live
SQL/columnar server `PostgreSQL 18.6 (pgrust 0.4-beta, build f781be7) on
x86_64-unknown-linux-gnu, 64-bit`, clean SIGINT, bounded `pg_waldump`,
root→`runuser` re-exec). No release scripts required fixes, and no signature
or attestation files were created/faked. `cargo-deny 0.22.3`/`cargo-audit
0.23.0` and syft inventory were not re-run in this W160 local dry-run (W52
baseline unchanged); the hosted supply-chain/dry-run/tag release jobs,
provenance attestation/verification, macOS build/signing/notarization,
container SBOM, and Docker publish remain hosted/open blockers.

## 12. W162 local Docker supply-chain audit rerun (2026-12-23)

With hosted GitHub Actions still disabled (`HTTP 422`) and no tag/release/
signing/attestation created, W162 reran the online supply-chain gates and
syft inventory locally on current tree (`swarm/w162-supplychain-audit`
branch based on main commit `04a139e287`; `Cargo.lock` SHA-256
`eca614ee89e6023e83eb31ac839071bec1a7ecb9c5e53acf0c2de243c0bbf823`; 1,161
packages = 949 path/workspace [947 workspace members + 2 vendored
`[patch.crates-io]` path crates] + 212 crates.io + 0 git). Repo mounted
read-only; all caches/outputs under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w162-supplychain/` outside the
repo; host `~/.cargo` not mounted writable.

### 12.1 Pinned tools and exact commands

- Image: `rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`
  (`rust:1.96-bookworm`, Debian 12 linux/arm64; image `rustc`/`cargo` 1.96.1,
  used only to build/run the audit tools, which read `Cargo.lock`/`deny.toml`).
- Tools installed with `cargo install --locked --version ... --root
  /cache/install` into the isolated cache:
  `cargo-deny 0.22.3` (`cargo-deny 0.22.3`) and `cargo-audit 0.23.0`
  (`cargo-audit-audit 0.23.0`). Binaries SHA-256:
  `6add7f6de9acfd2db66a00a2fe9628bca46ebdad58ebeb70d954ddbf0045229b`
  (cargo-deny) and
  `18a8aef2cbb26643f7f7800acb1aaa9b8f41d3ed8f57a86c78554781d5d1c474`
  (cargo-audit).
- Audit command (wall **1:50.85** including first-time tool installs, exit
  **0**):

```bash
PGRUST_SUPPLY_CHAIN_CACHE_DIR=/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w162-supplychain/cache \
PGRUST_SUPPLY_CHAIN_DOCKER_IMAGE=rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663 \
scripts/release/supply_chain_audit.sh --full
```

- Lock sanity: `cargo metadata --locked --no-deps --format-version 1` in the
  same pinned image (repo read-only) exited **0**: 947 workspace members,
  947 packages; combined with the 2 vendored path crates and 212 crates.io
  entries gives the 1,161 `Cargo.lock` packages.

### 12.2 Results (log `logs/supply-chain-audit.log`, 17,290,301 bytes)

```text
cargo-deny 0.22.3
cargo-audit-audit 0.23.0
=== cargo deny check advisories bans licenses sources ===
advisories ok, bans ok, licenses ok, sources ok
EXIT: 0
=== cargo deny check ===
advisories ok, bans ok, licenses ok, sources ok
EXIT: 0
=== cargo audit ===
    Fetching advisory database from `https://github.com/RustSec/advisory-db.git`
    Loaded 1688 security advisories
    Updating crates.io index
    Scanning Cargo.lock for vulnerabilities (1161 crate dependencies)
EXIT: 0
== supply-chain audit finished (status=0) ==
```

- `cargo-deny`: **green** on both the release-check subset and full `cargo
  deny check`; 0 vulnerability, yanked, unmaintained, license, source, or bans
  errors. Only the 4 existing non-failing duplicate-version warnings
  (`getrandom`, `hashbrown`, `syn`, `windows-sys`; two entries each) remain.
  No `deny.toml` ignore/license/bans-skip exceptions were added or changed
  (`ignore = []`).
- `cargo-audit`: **green**; 1,688 RustSec advisories loaded, 1,161 lockfile
  crates scanned, 0 vulnerabilities and 0 warnings.
- Tool-install output contained crates.io yanked warnings for the audit
  tools' own locked build dependencies (`serde`/`serde_core`/`serde_derive`
  1.0.229, `pin-project-lite` 0.2.17); these are tool-build dependencies, not
  pgrust findings.
- **No Cargo.lock/dependency/`deny.toml` changes were needed.**

### 12.3 Syft inventory and real-artifact scans

See [`sbom-validation.md`](sbom-validation.md) §12: pinned
`anchore/syft@sha256:1be4f32a...` (syft 1.58.0) whole-checkout inventory via
`scripts/release/generate_sbom.sh --mode syft --version 0.4-beta --output ...`
exited 0 in 7.921 s and validated: CycloneDX 1.7, 17,234 components (1,710
unique name/version), 2 licensed, 1,161/1,161 root `Cargo.lock` packages
covered, SHA-256
`20ccb7233d5b2f1024cc2e0b270231a3cc4e467ea5916f520f11bbcb4b4ca727`.
Scans of W157 aarch64 and W160 x86_64 extracted tarballs and the W160
tarball archive each yielded 0 components (stripped binary-only artifacts
without OS package DB/embedded metadata recognized by syft).

### 12.4 Remaining blockers after W162

Hosted GitHub Actions (`release.yml`, `release-dry-run.yml`,
`supply-chain.yml`) is still disabled (`HTTP 422`) and unexecuted; no tag,
release, signing/notarization, provenance attestation/verification, container
image SBOM, or Docker publish exists; remaining Actions are still tag-pinned;
macOS build/smoke/signing and container runtime SBOM/provenance remain GA
blockers. W162 evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w162-supplychain/` (`README.md`,
`logs/`, `out/`, `out/syft-archive-results/`, `cache/`).

## 13. W166 local macOS arm64 release/signing scaffolding (2026-12-23)

With hosted GitHub Actions still disabled (`HTTP 422`) and no Apple
credentials configured (`security find-identity -v -p codesigning` → `0
valid identities found`; no `APPLE_NOTARY_*` env), W166 validated the macOS
release path locally on a macOS arm64 host with pinned Rust 1.96.0 and no
host package installs:

- Built from clean base commit `46e2a10abc1698d2236fdf116bce7f663f029fe4`
  (`--profile dist --locked --offline --features main_main/full`, 526 s) all
  six Mach-O arm64 binaries + 876-file `share/`; `otool -L` links only system
  `libSystem.B.dylib`, `libiconv.2.dylib` and (for three binaries)
  `libc++.1.dylib`. Host lacks `brew re2`/pkg-config, so an isolated static
  RE2 2021-11-01 archive + local pkg-config shim satisfied `regexp_alt`'s
  release-family RE2 requirement (workflow uses `brew install re2
  pkg-config`; hosted confirmation still pending).
- Packaged `pgrust-0.4-beta-macos-arm64.tar.gz` (32,620,645 B, SHA-256
  `c3f475c1cbcbae0ea824d0c2b3929217d9b1f494de35928f99b83ee3395179ca`,
  byte-identical rerun, `dirty: false`, `BUILD_INFO.json` SHA-256
  `e58be494f164fda489b11b57f6a99c1e06e9a55e4e57858335c14205e78a2c66`) and
  passed native `smoke_release_tarball.sh` (`SMOKE_OK`: checksum/layout,
  six-binary version/help, fresh `initdb`, `pg_controldata` 1800,
  `pg_checksums` 0 bad/version 1, live SQL/columnar server build `46e2a10`,
  clean shutdown, bounded `pg_waldump`). Baseline signatures are linker ad
  hoc (`flags=0x20002(adhoc,linker-signed)`), **not Developer ID signed and
  not notarized**; no release/smoke script fixes were needed.
- Added `scripts/release/sign_macos.sh`, `scripts/release/notarize_macos.sh`,
  and `scripts/release/test_sign_macos.sh`, and wired signing before
  packaging + notarization of a staged `ditto` zip of signed binaries/share
  after smoke into `.github/workflows/release.yml` `build-macos`. `sign_macos.sh` supports
  parameterized Developer ID identity/keychain/`--import-cert` temporary
  keychain/entitlements/`--options runtime`/timestamp, `codesign --verify
  --deep --strict` + authority/runtime/timestamp gate, and
  `--check`/`--dry-run`/`--verify-only`/`--adhoc-test`; output/reports mark
  ad-hoc tests non-production and NOT notarized. `notarize_macos.sh` uses
  App Store Connect API key env (`APPLE_NOTARY_KEY_ID`,
  `APPLE_NOTARY_ISSUER_ID`, `APPLE_NOTARY_KEY_P8_BASE64`) or
  `--key-file`/`--keychain-profile`, writes secret key material only to a
  0600 temp file passed by path (deleted on exit, never printed), requires
  `"status": "Accepted"` from `xcrun notarytool submit --wait`, and supports
  optional `.pkg`/`.dmg` `stapler staple`/`validate` while rejecting
  tarball/zip stapling.
- Local validation: `scripts/release/test_sign_macos.sh` offline shim suite
  + real ad-hoc codesign round trip PASS; real `--adhoc-test` run on copies
  of all six built binaries verified `flags=0x10002(adhoc,runtime)` /
  `Signature=adhoc` and `codesign --verify --deep --strict` PASS
  (`out/adhoc-signing-report.json` marks `ad_hoc_test: true`,
  `notarized: false`; shipped tarball binaries were not modified). Host
  `sign_macos.sh --check` developer-id fails closed (no identity);
  `notarize_macos.sh --check` fails closed (tarball rejected; no
  `APPLE_NOTARY_*` credentials configured; Xcode `xcrun notarytool` exists
  but was never invoked with credentials). **No Developer ID signature or
  Apple notarization was produced or faked**, and no
  `Cargo.lock`/`deny.toml`/dependency changes were made.
- Evidence: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w166-macos/`
  (`README.md`, `logs/`, `out/`, `out-rerun/`, `re2-prefix/`, `bin/`).
- Remaining blockers after W166: real Apple Developer ID/notary secrets +
  first real signing/notarytool acceptance + stapling/`spctl` verification,
  hosted `macos-15` run (and Homebrew `re2` confirmation), tag-triggered
  `release.yml` draft run + provenance attestation verification, container
  SBOM/Docker publish, remaining Action SHA pinning, macOS x86_64/universal/
  PGO artifacts.

## 14. W168 local container image packaging + container SBOM evidence (2026-12-23)

With hosted GitHub Actions still disabled (`HTTP 422`) and no registry
credentials used, W168 added a local prebuilt-tarball container packaging
path on branch `swarm/w168-container-release` based on clean current-main
commit `f1f6ea6c2e23d1c32b43e26bc33e9bb0c806820b` (`Cargo.lock` SHA-256
`eca614ee89e6023e83eb31ac839071bec1a7ecb9c5e53acf0c2de243c0bbf823`, 1,161
packages). New files:
`scripts/release/build_container_image.sh`,
`scripts/release/container/Dockerfile`,
`scripts/release/container/entrypoint-wrapper.sh`,
`scripts/release/smoke_container_image.sh`,
`scripts/release/generate_container_sbom.sh`,
`scripts/release/test_build_container_image.sh`; offline tests/help wired
into `scripts/ci/verify-all.sh --lane script-dry-runs`. No crates,
`Cargo.lock`, `deny.toml`, or existing root `Dockerfile`/`scripts/build-image.sh`
were changed. No GitHub tag/release, signing, provenance attestation,
registry push, or `cosign`/attestation action was performed.

### 14.1 Source artifacts and builder pins

Fresh Linux dist artifacts for both architectures were built from a clean
`git archive` snapshot of `f1f6ea6c2e` (includes W165 `pg_checksums` behavior;
unlike the older W157/W160 binaries) in digest-pinned Debian 12 builder
images with Rust `rustc 1.96.0 (ac68faa20 2026-05-25)` / `cargo 1.96.0
(30a34c682 2026-05-25)` and `--profile dist --locked --offline --features
main_main/full`:

- arm64 builder `w168-arm64-builder:rust1.96` (built from
  `rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`,
  image ID `sha256:50985ea8dd727acc7e8bf48c38761656fd9fc516f716fa242b8bc2c388e29912`):
  9m03s.
- x86_64 builder `w160-x86-builder:rust1.96` (existing W160 builder from the
  same pinned rust base, image ID
  `sha256:b9238145198e7778b7ca9d5e78d5219645b483b66e693bb9036713b5e12743fe`):
  15m10s under emulation.
- All six binaries per arch max `GLIBC_2.34`; packaged from a clean clone
  (`dirty: false`, `source_date_epoch: 1798023154`, tag `v0.4-beta`) with
  byte-identical reruns:
  - `pgrust-0.4-beta-linux-aarch64.tar.gz`: 33,809,557 B, SHA-256
    `97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`.
  - `pgrust-0.4-beta-linux-x86_64.tar.gz`: 36,500,462 B, SHA-256
    `6b35166893e621feab67c211ea6c9fa007c30fcf8361a643eb4e2677db575cb9`.
- Fresh source SBOM (`cargo-cyclonedx 0.5.10`, local arm64 builder, 27 s):
  CycloneDX 1.5, root `main_main 0.1.0`, 1,046 components (916 path + 130
  registry) all in 1,161-package `Cargo.lock`, SHA-256
  `909f50e74935b1a411dab65d6743da048824daf51d1c1a399e8c363173527a7a`
  (`sbom/pgrust-0.4-beta-source.cdx.json`).

### 14.2 Image build design, digests, reproducibility

`scripts/release/build_container_image.sh` validates tarball sidecar/internal
SHA256SUMS/BUILD_INFO/layout/six ELF64 binaries/share tree, stages a
minimal deterministic context (normalized modes/mtimes), and runs buildx
against `scripts/release/container/Dockerfile` with pinned runtime base
`postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`
(PostgreSQL `18.7-1.pgdg13+5`, Debian 13.8 trixie, glibc 2.41). The image
ships all six pgrust binaries + share tree + docs/BUILD_INFO/SHA256SUMS
(W260 operator payload dirs stay in the release tarball and are not copied
into the runtime image), removes conflicting stock binaries, sets
OCI/`dev.pgrust.build.*` labels,
`USER postgres` (uid 999), `pg_isready` healthcheck, PG18
`PGDATA=/var/lib/postgresql/18/docker` / `VOLUME /var/lib/postgresql`, and
uses `entrypoint-wrapper.sh` (sources unmodified `docker/entrypoint.sh`,
overrides internal SQL helper with `PGHOST=/var/run/postgresql` because
pgrust `psql` defaults to `/tmp` for bare sockets). No push path exists;
`--push` is rejected.

| Item | linux/arm64 | linux/amd64 (emulated Docker) |
| --- | --- | --- |
| local tag | `pgrust-local:0.4-beta-arm64` | `pgrust-local:0.4-beta-amd64` |
| build duration | 9 s | 11 s |
| OCI archive bytes | 202,885,120 | 206,508,032 |
| OCI archive SHA-256 | `083f74d12a7764913daa4cf8e8e8838bfb6ef753462ad2439996212587fba9c1` | `151fbc711ae9ba48eb5f3a4b19fbdcab7f7242cd400a15c3ac971f97a348c53c` |
| manifest/image ID digest | `sha256:ea26eb2a18d7a029168a3e567b11a484e32ce66bee20c7e11291ace3e4e2c1e5` | `sha256:b358e83eb736dd16f3338c4d57f1645aad26af17a99a4b81f4d3ea89d5c9a7fd` |
| config digest | `sha256:7c3c5d8c93676b1f0250c398a26615a3103ede115f647d0e31cef4a523f42c2d` | `sha256:2473a153e0a2bac5ce626cd394da276e49fb3e447386accb661dc4e94dc53263` |
| uncompressed image bytes / layers | 806,186,378 / 17 | 793,818,782 / 17 |
| rerun OCI | byte-identical (`cmp`) | byte-identical (`cmp`) |

Both OCI exports use `rewrite-timestamp=true` and `SOURCE_DATE_EPOCH=1798023154`;
two builds per arch matched archive bytes, manifest digest, and config digest.
`--docker-archive` was additionally exercised for arm64 (docker-save 202,887,168
B, SHA-256 `8fd0532b...8fb8`; OCI remains canonical/reproducible). Smoke:
`scripts/release/smoke_container_image.sh` PASS on both arch (`uid=999
postgres`, six-binary versions/help, fresh initdb, pg_controldata 1800,
pg_checksums 0 bad/version 1, live SQL/columnar server build `f1f6ea6`,
bounded pg_waldump, clean SIGINT; detached default entrypoint with
POSTGRES_PASSWORD, PG18 PGDATA layout, psql SQL, pg_isready, clean stop exit
0; `--network none`, no host mounts, temp containers removed).

### 14.3 Container SBOM results

Scanned the OCI archives with pinned
`anchore/syft@sha256:1be4f32a53fdf0e20751603b88a26853044648089a017cc5cad7f5778a9fda03`
(syft 1.58.0) via `scripts/release/generate_container_sbom.sh`:

- aarch64 SBOM 400,105 B, SHA-256
  `3fc83d0dec82d644e9c796561908024905d5bd25443ae20285e4c6d0b7fda86f`.
- x86_64 SBOM 399,774 B, SHA-256
  `14ed985fe613b521821ab39b96b095ac38fe4f4eb80e2c7ff3a3737d84bd6670`.
- Both CycloneDX 1.7, root `pgrust 0.4-beta`, **153 components** = 148
  `pkg:deb` OS packages + Debian 13.8 OS component + 4 gosu Go modules.
  syft did not identify pgrust binaries as package components (documented
  gap; labels/BUILD_INFO/root carry identity). Comparison to fresh source
  SBOM (1,046 components): `(name, version)` overlap 0, expected. Syft output
  serial/timestamp makes SBOM SHA-256 run-dependent; stored file hash
  recorded. Full details in `docs/release/sbom-validation.md` §13.

### 14.4 Remaining blockers after W168

No registry push/published immutable image digest/multi-arch manifest tag
promotion or registry digest recording exists; no hosted workflow job or
GitHub Actions run evidence (`HTTP 422`); no cosign/notation image signature,
SLSA/provenance attestation, or container SBOM attestation/upload/verification;
`syft 1.58.0` does not identify pgrust binaries as package components; base
image 18.7 client tools vs pgrust 18.6 compatibility should be reviewed/pinned
before GA; root source-build `Dockerfile` still has tag-pinned `RUST_IMAGE`
and old 18.6 base; x86_64 image smoke ran under QEMU emulation on arm64 host;
existing macOS signing/notarization, tag-triggered release run, Action SHA
pinning, and tuned/PGO/universal blockers remain. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/` (`README.md`,
`logs/`, `out/`, `image/`, `sbom/`).
