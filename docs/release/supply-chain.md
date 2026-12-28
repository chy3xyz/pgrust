# pgrust Supply-Chain Security Plan

Status: baseline supply-chain plan for `v0.4-beta` (W12, 2026-12-22);
dependency advisories remediated by W52 (2026-12-22); pinned online
cargo-deny/cargo-audit gates wired into CI/release workflow config by W54
(2026-12-22; **no GitHub Actions execution evidence yet**); source SBOM
generation locally validated with pinned cargo-cyclonedx 0.5.10 and syft
1.58.0 plus [`scripts/release/generate_sbom.sh`](../../scripts/release/generate_sbom.sh)
by W76 (2026-12-22); W93 (2026-12-22) made the source SBOM required, wired
draft-release SBOM attachment + `SHA256SUMS`/`MANIFEST.txt` inclusion, and
added pinned `actions/attest-build-provenance` attestation + fail-closed
`gh attestation verify` in the release workflow config (local validation
only; **hosted workflow still unexecuted**, no tag/release published).
W209 (2026-12-28) pinned all workflow `uses:` references to full commit SHAs
and enforced `scripts/release/check_action_pins.sh --strict --check` locally
in `verify-all.sh --lane script-lint`; W213 (2026-12-28) added the
owner-gated container build/SBOM/cosign sign+verify path to
`.github/workflows/release.yml` and an offline `action-pins` job to
`.github/workflows/supply-chain.yml` (local static/offline validation only;
no hosted push, signature, container SBOM upload, or workflow run claimed).
This
document records
the current state and the target controls for the
pgrust toolchain, dependency graph, build artifacts, SBOM, provenance,
reproducibility, signing keys, vulnerability response, and AGPL/license
distribution. It intentionally distinguishes what is wired today from
**TODO / BLOCKING** work; do not claim controls that are not implemented.

Related documents:

- [`docs/release/process.md`](process.md) — release runbook, artifact matrix,
  signing/notarization flow, rollback/yank policy.
- [`docs/release/supply-chain-baseline.md`](supply-chain-baseline.md) — W47
  online cargo-deny/cargo-audit baseline results, W52 dependency remediation
  and green re-run, remaining blockers, and concrete
  SBOM/signing/provenance/CI implementation plan.
- [`docs/release/sbom-validation.md`](sbom-validation.md) — W76 local Docker
  validation of cargo-cyclonedx 0.5.10 and syft 1.58.0 SBOM generation,
  component/lock coverage counts, script usage, workflow fix, and remaining
  SBOM attachment/signing/container gaps.
- [`docs/release/release-artifact-validation.md`](release-artifact-validation.md)
  — local Linux aarch64 release-artifact validation (tarballs, release/dist
  profile builds, glibc symbol floor, Docker runtime/entrypoint).
- [`scripts/release/supply_chain_audit.sh`](../../scripts/release/supply_chain_audit.sh)
  — helper running the pinned online baseline in Docker or with local tools.
- [`RELEASE_CHECKLIST.md`](../../RELEASE_CHECKLIST.md) — operator checklist.
- `SECURITY.md` (W4, on `main`; merge prerequisite for this worktree) —
  vulnerability disclosure policy, supported versions, response targets,
  severity, coordinated disclosure.
- `deny.toml` (W4, on `main`; merge prerequisite) — cargo-deny
  configuration.
- `docs/security/hardening.md` and `docs/security/threat-model.md` (W4, on
  `main`) — operator hardening and threat model.
- [`docs/production/GOALS.md`](../production/GOALS.md) — G2/G4 supply-chain
  goals.
- [`NOTICE`](../../NOTICE), [`LICENSE`](../../LICENSE),
  [`ACKNOWLEDGEMENTS.md`](../../ACKNOWLEDGEMENTS.md) — license/attribution
  baseline.

## 1. Current baseline

Present in this checkout:

- `rust-toolchain.toml` pins Rust `1.96.0` with `rustfmt` and `clippy`.
  Its comment records that 1.96.0/LLVM 22 is required for aarch64 (LLVM 21
  SIGTRAPs on thin-LTO). README says rustup fetches the pinned toolchain
  automatically; CI uses `dtolnay/rust-toolchain@1.96.0`.
- `Cargo.lock` is committed and every CI/release build uses `--locked`
  (`ci.yml`, `nightly.yml`, `Dockerfile`, README build command,
  `scripts/release/build_release.sh` does not build).
- Workspace dependency versions are centralized in `Cargo.toml`
  `[workspace.dependencies]`, enforced by
  `cargo xtask check workspace-deps --enforce` (CI and nightly).
- Two crates.io dependencies are vendored as `[patch.crates-io]` path
  dependencies under `third_party/`: `libmimalloc-sys` (mimalloc v3.3.2,
  nine local patches documented in `Cargo.toml`, including the
  CVE-2026-74674 decommit fix) and `allocator-api2` (MIT OR Apache-2.0).
  `Cargo.toml` states a mimalloc bump must port all nine patches.
- `Dockerfile` pins the runtime base `postgres@sha256:f1ea2a1a...`
  (PostgreSQL 18.6) but uses `RUST_IMAGE=rust:1.96.0-bookworm` by tag, not
  digest.
- `.github/workflows/release.yml` (new in W12; updated W54; hardened W60;
  SBOM attachment + provenance wired W93) runs a `supply-chain` job before
  building artifacts with pinned `cargo-deny 0.22.3` (`cargo deny check
  advisories bans licenses sources` against `deny.toml`), pinned
  `cargo-audit 0.23.0` (`cargo audit`), and a required fail-closed
  CycloneDX source-SBOM step using the W76-validated
  `scripts/release/generate_sbom.sh` (cargo-cyclonedx 0.5.10; see
  [`sbom-validation.md`](sbom-validation.md)); the SBOM is uploaded as the
  `source-sbom` workflow artifact (`vars.ENABLE_SBOM` is retired). W93 adds
  an `attest` job (`contents: read`, `id-token: write`, `attestations:
  write` only) that downloads platform artifacts + `source-sbom`, runs
  `scripts/release/assemble_release_assets.sh` to fail-closed validate
  tarballs/sidecars/`BUILD_INFO.json`/SBOM and write aggregate `SHA256SUMS` +
  `MANIFEST.txt` (including the SBOM SHA-256), attests the 12 exact subject
  paths (tarballs, `.sha256` sidecars, `BUILD_INFO.json`, source SBOM,
  `SHA256SUMS`, `MANIFEST.txt`) with pinned
  `actions/attest-build-provenance@4d101475d8b20a2381f78447822ac1eab6504dd8`
  (v4.2.2), and uploads `release-bundle`. The `release` job (`contents:
  write`, `attestations: read`) re-verifies the bundle byte-for-byte, runs
  `gh attestation verify` for every subject, and creates the draft release
  with the SBOM attached. These W93 changes are locally validated only; the
  hosted workflow still has no GitHub Actions run evidence.
  W213 adds owner-gated container jobs: `container-release-plan` evaluates
  `vars.ENABLE_CONTAINER_RELEASE == 'true'` plus explicit
  `CONTAINER_REGISTRY`/`CONTAINER_REPOSITORY`/`CONTAINER_SIGN_MODE` vars,
  registry/cosign secrets, and tools (disabled skips with notice; enabled
  fails closed when misconfigured); `container-build` packages validated
  Linux x86_64/aarch64 tarballs into digest-pinned-base reproducible OCI
  archives + syft 1.58.0 CycloneDX container SBOMs; `container-release`
  pushes per-arch `v<version>-amd64`/`-arm64` tags (immutable-tag refusal,
  never `latest`, no combined index), resolves `@sha256:` digests, signs +
  attests SBOMs with pinned cosign 2.4.1 (keyless OIDC or key secrets),
  verifies with `verify_container_image_signature.sh`, and uploads
  `container-release-evidence`. Offline-tested only; hosted execution is
  owner/credential-gated and not claimed (see `container-signing.md`).
  W60 builds Linux artifacts in the digest-pinned Debian 12 container
  `rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`
  with the exact pinned Rust 1.96.0 toolchain and a fail-closed
  `GLIBC_<=2.34` symbol check, keeps macOS arm64 on `macos-15`, and adds a
  disposable live `initdb`/server/`psql` SQL+columnar smoke to the packaged
  tarball step. macOS signing/notarization, container SBOM/provenance, and
  hosted workflow validation remain explicit TODO gates.
- `.github/workflows/supply-chain.yml` (new in W54; W213 adds offline
  `action-pins`) is a scheduled (weekly, Mondays 04:23 UTC) +
  `workflow_dispatch` online audit workflow with `permissions: contents:
  read`, separate `cargo-deny 0.22.3` and `cargo-audit 0.23.0` jobs on
  `ubuntu-24.04` (cached binaries, pinned `cargo install --locked`, version
  checks, fail-closed commands), log artifacts, and `$GITHUB_STEP_SUMMARY`
  output. W213's `action-pins` job runs
  `scripts/release/check_action_pins.sh --strict --check` offline with no
  secrets and a SHA-pinned checkout. Like the release workflow, it is
  validated only by local YAML/actionlint/offline tests and has **not yet
  run on GitHub Actions**.
- `scripts/release/build_release.sh` records commit, target triple, profile,
  features, rustc/cargo versions, `SOURCE_DATE_EPOCH`, dirty state, and
  binary layout in `BUILD_INFO.json`, and produces SHA-256 checksums and a
  normalized tarball (sorted members, normalized modes/mtimes/owner,
  `gzip -n`). It does not sign anything. W57 validated it on Linux aarch64
  with both `fast-profile` and `release` `main_main/full` binaries: a rerun
  produced a byte-identical tarball on GNU tar, the macOS bsdtar branch
  produced equivalent contents but different archive bytes, and the unpacked
  tarball passed live `initdb`/server/`psql` smoke in a fresh container; see
  [`release-artifact-validation.md`](release-artifact-validation.md).

Not present / not wired yet (TODO / blocking for GA):

- SBOM attachment and provenance attestations are implemented in
  `.github/workflows/release.yml` config (W93: required source SBOM
  `source-sbom`, `scripts/release/assemble_release_assets.sh`, pinned
  `actions/attest-build-provenance`, `gh attestation verify` gate, SBOM
  attached to draft release) but are **not hosted-validated** (no GitHub
  Actions run yet). W168/W207/W213 add container SBOM generation (syft
  1.58.0 from local OCI archive) and cosign sign/attest/verify wiring in the
  owner-gated release workflow, but no hosted registry push, published image
  SBOM attestation, or hosted container run exists yet; no all-features
  inventory SBOM, and no SBOM path reproducibility fix. Do not treat local
  tests as release evidence.
- No hosted container provenance or published cosign signature yet; no
  Sigstore/cosign/GPG detached artifact signatures beyond the GitHub
  artifact-attestation store; no macOS Developer ID signing/notarization.
- Pinned `cargo-audit` and the scheduled online audit workflow are wired in
  workflow config (W54) plus the offline `action-pins` job (W213) but have no
  GitHub Actions run evidence yet; no `cargo-vet` audit store.
- Dependabot configuration is present (`.github/dependabot.yml`, grouped
  weekly Cargo/Actions PRs; hosted Dependabot runs pending). All 164 workflow
  `uses:` references are pinned to full commit SHAs by W209 and enforced by
  `scripts/release/check_action_pins.sh --strict --check` (local
  `script-lint` and supply-chain `action-pins` job) and the W213 workflow
  test.
- No release signing keys or documented custody; macOS binaries are signed
  ad hoc and not notarized; tags are not GPG/SSH signed by default.
- No full bit-reproducible build guarantee; PGO/tuned builder scripts
  referenced by `benchmarks/pgo/README.md` are absent.
- Container publish/digest automation is wired only as an owner-gated
  workflow path (W213) and has never executed on hosted Actions; no
  registry-published digest, container SBOM attestation, or combined
  multi-arch index exists yet.

## 2. Pinned toolchain and build environment

Target controls:

- **Rust toolchain:** `rust-toolchain.toml` (`channel = "1.96.0"`) is the
  single source of truth; release builds must use exactly 1.96.0. CI/release
  workflows use `dtolnay/rust-toolchain@1.96.0`; do not use floating
  `stable`/`nightly` for releases (the wasm gate uses a separate pinned
  nightly `nightly-2026-07-17`, which is not part of native release
  artifacts). Record the exact `rustc --version`/`cargo --version` in
  `BUILD_INFO.json` (done by the workflow/script).
- **Rust build image:** `Dockerfile` `ARG RUST_IMAGE=rust:1.96.0-bookworm`
  is tag-pinned. **TODO:** capture and pin the image digest in `Dockerfile`
  and `scripts/build-image.sh`, and record it in release metadata. Rebuild
  only with a reviewed digest change. The release workflow's Linux build jobs
  already use the digest-pinned Debian 12 image
  `rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`
  (W60); the apt package set inside that container is not version-pinned.
- **Runtime base image:** `POSTGRES_BASE` is already pinned to
  `postgres@sha256:f1ea2a1a4fb7b68d4836be1fdcb8a6466a89b072158bf9d97663600538c294c5`
  (PostgreSQL 18.6); upgrade only with a compatibility-matrix run.
- **GitHub Actions:** W209 pinned all workflow `uses:` references
  (`actions/checkout`, `actions/upload-artifact`,
  `actions/download-artifact`, `actions/cache`, `Swatinem/rust-cache`,
  `dtolnay/rust-toolchain`, `actions/attest-build-provenance`) to full
  40-hex commit SHAs, enforced by `check_action_pins.sh --strict --check`
  locally and in the W213 supply-chain `action-pins` job. Dependabot config
  exists (`.github/dependabot.yml`, grouped weekly Cargo/Actions PRs);
  hosted Dependabot runs remain owner-gated (**TODO**). Workflow permissions
  stay minimal (top level `contents: read`; `attest` job adds only
  `id-token: write`/`attestations: write`; `container-release` adds
  `id-token: write`/`packages: write` only when owner-enabled; `release` job
  has `contents: write`/`attestations: read`).
- **Runner images:** GitHub-hosted runner images (`ubuntu-24.04`,
  `ubuntu-24.04-arm`, `macos-15`) are mutable over time. For reproducibility
  and glibc-floor control, Linux release artifacts are built inside the
  digest-pinned Debian 12 container above (W60) with a fail-closed
  `GLIBC_<=2.34` symbol check; this decouples the artifact glibc floor from
  the Ubuntu host runner's newer glibc. macOS arm64 still builds on the
  mutable `macos-15` image (record image/linker versions before GA); Linux
  x86_64 has not yet been locally validated or hosted-run (see process.md §1
  blocker #6).
- **System libraries:** `main_main/full` enables `vendored-openssl`
  (openssl-src; `.cargo/config.toml` sets `OPENSSL_SRC_PERL` to
  `scripts/openssl-src-perl.sh`). RE2 is a system library
  (`libre2-dev`/`brew re2`) and its version varies by distro/brew; record
  the RE2 version and build container package set, or vendor/pin RE2 for
  reproducible builds (**TODO**). Other system tools used by builds
  (`perl`, C toolchain, `pkg-config`) must be pinned by the build image.
- **Cargo configuration:** `.cargo/config.toml` aliases and the OpenSSL
  perl wrapper are part of the build environment; changes to `.cargo/`,
  `rust-toolchain.toml`, or `scripts/openssl-src-perl.sh` require release
  review because they can change binaries without changing Rust source.
  Release builds should set `CARGO_INCREMENTAL=0`, `TZ=UTC`, `LC_ALL=C`,
  and a clean `CARGO_HOME`/target directory.

## 3. `Cargo.lock` auditing

- `Cargo.lock` is committed and authoritative. All CI/release/Docker builds
  use `--locked`; never regenerate the lockfile implicitly during a release.
- Every `Cargo.lock` change is reviewed like code: identify added/removed/
  upgraded packages, check license/advisory/source impact, and confirm the
  change is needed. Do not run blanket `cargo update` on a release branch.
- `cargo xtask check workspace-deps --enforce` (CI/nightly) prevents
  version drift across workspace members. Use `cargo tree -d --locked` to
  inspect duplicates; cargo-deny `[bans] multiple-versions = "warn"`
  surfaces them.
- Per `deny.toml`, the baseline lockfile has 1,158 packages: 946
  path/workspace packages (944 workspace members plus the 2 vendored
  `[patch.crates-io]` path crates) and 212 crates.io packages, with 0 git
dependencies.
  Workspace crates are unpublished (`[workspace.package] publish = false`);
  W47 added `publish.workspace = true` to the 38 workspace members that
  previously omitted both `publish` and `license` metadata, so all
  workspace crates are covered by `[licenses.private] ignore = true` without
  guessing license expressions. Do not paper over license errors with
  guessed clarifications.
- `[sources]` in `deny.toml` allows only the crates.io registry
  (`https://github.com/rust-lang/crates.io-index`), denies unknown
  registries and git sources, and allows no git dependencies. Adding a git
  dependency or alternate registry requires explicit review and a
  `deny.toml` change (owned by W4).
- The two `[patch.crates-io]` vendored crates (`third_party/libmimalloc-sys`,
  `third_party/allocator-api2`) must be re-audited whenever bumped: diff
  against upstream, re-check the nine documented mimalloc patches (including
  CVE-2026-74674), confirm license files/notices, and record the review in
  the PR/CHANGELOG.
- `Cargo.lock` hash should be recorded in build/provenance metadata and
  verified by rebuilds (TODO: add `Cargo.lock` sha256 to `BUILD_INFO.json`
  or attestation materials).

## 4. Dependency audit tooling: cargo-deny, cargo-audit, cargo-vet

### cargo-deny (W4 `deny.toml`, on `main`)

- `deny.toml` is owned by W4; W47 made only minimal baseline/license-list
  comment updates and no advisory ignores. The release workflow pins
  cargo-deny `0.22.3` and runs:

  ```bash
  cargo deny check advisories bans licenses sources
  ```

- Policies in `deny.toml`: graph uses `all-features = true` and
  `no-default-features = false` so the shipped `main_main/full` graph and
  optional/test-feature crates are covered; `[advisories]` uses the RustSec
  database, sets `unmaintained = "all"` (warn) and `yanked = "warn"`, and
  `ignore = []` (vulnerabilities are always errors in cargo-deny 0.22);
  `[licenses]` allowlists permissive licenses (MIT, Apache-2.0,
  Apache-2.0 WITH LLVM-exception, BSD-2-Clause, BSD-3-Clause, 0BSD, ISC,
  Zlib, Unlicense, Unicode-3.0) with `confidence-threshold = 0.8` and
  `[licenses.private] ignore = true`; `[bans]` warns on multiple
  versions/wildcards; `[sources]` denies unknown registries/git.
- **Online baseline executed (W47, 2026-12-22):** cargo-deny `0.22.3`
  against the committed lockfile reports **advisories FAILED: 53 errors
  (46 `wasmtime 48.0.2` optional oracle-only, 3 `serde_json 1.0.151`
  shipped, 4 `zstd`/`zstd-safe`/`zstd-sys` shipped) and 4 yanked warnings**;
  bans ok with 4 duplicate warnings; licenses ok after the 38 manifest
  metadata fixes; sources ok. No advisory exceptions were added.
- **Remediated (W52, 2026-12-22):** `Cargo.lock` was refreshed to fixed
  releases (`serde_json 1.0.157`; `zstd 0.13.6` / `zstd-safe 7.4.2` /
  `zstd-sys 2.2.0+zstd.1.6.0`; `wasmtime 48.0.12`; `rustix 1.1.6`;
  `serde`/`serde_core`/`serde_derive 1.0.230`; `pin-project-lite 0.2.19`)
  without changing workspace version requirements or `deny.toml` policy
  (`ignore = []` unchanged). The full online
  `scripts/release/supply_chain_audit.sh --full` re-run is green:
  advisories/bans/licenses/sources all ok (bans reports only the 4 existing
  duplicate-version warnings) and `cargo-audit` reports 0 vulnerabilities,
  0 warnings, 0 yanked crates. The existing release supply-chain job should
  now pass; see [`docs/release/supply-chain-baseline.md`](supply-chain-baseline.md)
  for exact update commands, package diffs, and verification logs.
- Run locally/in Docker:
  `scripts/release/supply_chain_audit.sh` (Docker default) or
  `cargo deny check` after `cargo install --locked cargo-deny --version
  0.22.3`; keep the online run in release/nightly CI.

### cargo-audit (baseline green; wired fail-closed, execution evidence pending)

- Baseline `cargo-audit 0.23.0` executed online by W47: **53
  vulnerabilities found, 15 allowed warnings** (11 `unsound` advisories + 4
  yanked crates; same vulnerability set as cargo-deny, plus unsound findings
  cargo-deny 0.22.3 did not emit). W52 re-ran `cargo-audit 0.23.0` online
  after the lockfile refresh: **0 vulnerabilities, 0 warnings, 0 yanked
  crates**. Details in
  [`docs/release/supply-chain-baseline.md`](supply-chain-baseline.md).
- W54 wired pinned `cargo-audit 0.23.0` fail-closed into both
  `.github/workflows/release.yml` (release `supply-chain` job, after
  cargo-deny) and the new weekly/manual `.github/workflows/supply-chain.yml`
  (dedicated `cargo-audit` job, log artifact, step summary). Both install
  with `cargo install --locked --version 0.23.0`, verify
  `cargo audit --version`, and run `cargo audit` (network fetch of the
  RustSec advisory DB). Neither workflow has run on GitHub Actions yet.
- **TODO:** after the first hosted run, record the run URL/version/output in
  `RELEASE_CHECKLIST.md` and the baseline report; confirm version output and
  RustSec DB fetch on `ubuntu-24.04`; retune cadence/caching if runner cost
  is high. Failures must be triaged before publishing; document any accepted
  risk in `deny.toml`/the release record with rationale and expiry. Do not
  ignore shipped `serde_json`/`zstd` advisories.

### cargo-vet (evaluate; TODO)

- No committed cargo-vet audit store or configuration exists; W47 checked
  candidate `cargo-vet 0.10.5` but did not install/evaluate it. Evaluate
  `cargo vet` for third-party dependency trust/audit evidence (especially
  for the ~212 crates.io crates and vendored patches) before GA; if adopted,
  commit the audit store, document the trust policy, and wire `cargo vet
  --locked` into release preflight. Not a beta blocker, but recommended for
  G4/GA supply-chain maturity.

### Other hygiene

- Enable Dependabot/Renovate for Cargo and GitHub Actions (**TODO**), plus
  GitHub dependency graph, secret scanning, and push protection. No
  automated dependency PR bot is configured in this checkout.
- Any dependency change must keep `Cargo.lock`, `NOTICE`/license inventory,
  and (once available) SBOM in sync.

## 5. SBOM generation (validated locally; attachment/attestation wired W93, hosted unexecuted)

**Current state:** W76 validated local Docker source-SBOM generation with
pinned `cargo-cyclonedx 0.5.10` (CycloneDX 1.5; 1,046 components for
`main_main/full --target all`, all present in `Cargo.lock`; 994 for host
target) and `syft 1.58.0` (repo inventory 17,215 components; root
`Cargo.lock` 1,158/1,158; release tarball/extracted tree 0 components), added
[`scripts/release/generate_sbom.sh`](../../scripts/release/generate_sbom.sh),
and fixed the optional `vars.ENABLE_SBOM` step in
`.github/workflows/release.yml` (previously `.cdx.json.json` filename/output
location bug). **W93 (2026-12-22)** made source SBOM generation/validation
required in the `supply-chain` job (artifact `source-sbom`; no
`vars.ENABLE_SBOM` gate/`continue-on-error`), added
[`scripts/release/assemble_release_assets.sh`](../../scripts/release/assemble_release_assets.sh)
to validate the SBOM against `Cargo.lock` and include its SHA-256/metadata in
`SHA256SUMS`/`MANIFEST.txt`, and wired SBOM attachment to the draft release
plus provenance attestation/verification (see §6 and
[`sbom-validation.md`](sbom-validation.md) §9). These are **local
validation/workflow config only**: no tag was pushed, no release was
published, and the workflow has **not run on GitHub Actions**. Do not attach a
placeholder SBOM to a release or claim hosted evidence before a draft run
passes.

**Target:**

- Produce a CycloneDX JSON SBOM (1.5/1.6) for each release, covering the
  shipped dependency graph (`main_main/full` plus workspace crates; align
  with `deny.toml`'s all-features graph and call out feature-specific
  crates), exact versions from `Cargo.lock`, licenses, and the vendored
  `third_party/` patches. Include the source commit/tag, `Cargo.lock`
  sha256, rustc/cargo versions, and target triple in metadata.
- Also produce a container SBOM for the published Docker image
  (`malisper/pgrust@sha256:...`), including the PostgreSQL 18 base image
  contents and client tools.
- Candidate tooling (pick and **pin exact versions** before enabling):
  - `cargo-cyclonedx` (`cargo cyclonedx --format json ...`) for the Rust
    workspace/dependency SBOM;
  - `syft` (`syft dir:. -o cyclonedx-json=...`, `syft malisper/pgrust@sha256:...`)
    for filesystem/container SBOMs and license inventory;
  - optionally `cargo sbom`/RustSec tooling as a cross-check.
- **W93 (implemented in workflow config; hosted draft run pending):** the
  required `source-sbom` artifact from the `supply-chain` job is downloaded,
  validated, listed in aggregate `SHA256SUMS`/`MANIFEST.txt` (SBOM SHA-256,
  size, CycloneDX/generator/component metadata, `Cargo.lock` SHA-256), and
  attached as `pgrust-<version>-source.cdx.json` to the draft GitHub Release;
  a dedicated `attest` job creates keyless build-provenance attestations for
  tarballs, `.sha256` sidecars, `BUILD_INFO.json`, the SBOM, `SHA256SUMS` and
  `MANIFEST.txt`, and the `release` job verifies them before creating the
  draft. Remaining TODO/GA blockers: first hosted tag-run evidence (draft
  only), hosted container SBOM (`syft` scan of the pushed immutable
  `@sha256:` image, wired owner-gated in W213 via OCI archive), all-features
  inventory SBOM, and workspace-path reproducibility fix. Action SHA pinning
  is complete (W209).
- Generation must run from the clean tagged checkout with the pinned
  toolchain; no network beyond fetching pinned tooling/dependencies in the
  workflow. Record the generator name/version and checksum in the release
  notes. Validate JSON and that the workspace package count/commit match
  `Cargo.lock` before publishing.

## 6. Artifact provenance and SLSA-style attestations (wired W93; hosted unexecuted)

**Current state:** `BUILD_INFO.json` inside each tarball, per-tarball
`.sha256`, aggregate `SHA256SUMS`, and `MANIFEST.txt` provide metadata and
integrity. W93 wired keyless GitHub artifact-attestation provenance into
`.github/workflows/release.yml`: a separate `attest` job with
`contents: read`, `id-token: write`, `attestations: write` runs pinned
`actions/attest-build-provenance` (v4.2.2, commit
`4d101475d8b20a2381f78447822ac1eab6504dd8`) over the exact 12 subject paths
(tarballs, `.sha256` sidecars, `BUILD_INFO.json`, source SBOM, `SHA256SUMS`,
`MANIFEST.txt`), uploads `release-bundle`, and the `release` job verifies
every subject with `gh attestation verify --repo "$GITHUB_REPOSITORY"
--signer-workflow "$GITHUB_REPOSITORY/.github/workflows/release.yml"
--source-digest "$COMMIT" --source-ref "refs/tags/$TAG"` before creating the
draft. This is **locally validated workflow config only** (no hosted run,
no real attestation published/verified); checksums stored beside artifacts on
the same release channel are still not authenticity proof on their own, and
there is no SLSA level claim (a normal GitHub-hosted workflow with
provenance is L2-like at best until builder isolation is reviewed).

**Target:**

- Generate a signed provenance statement per artifact (and container image)
  attesting: source repository + commit + tag, workflow/builder identity,
  build invocation/inputs (toolchain, `Cargo.lock` hash, feature set,
  profile, container digests), and outputs (artifact sha256 digests). Map to
  SLSA Build Provenance (in-toto Statement with SLSA predicate) where
  practical.
- Prefer **keyless Sigstore** with GitHub Actions OIDC:
  - job permissions `id-token: write`, `attestations: write`,
    `contents: read` (plus `contents: write` only for release creation);
  - `actions/attest-build-provenance` (or pinned `cosign attest-blob`)
    pinned to a commit SHA; publish attestations to the transparency log and
    attach/link them in the release;
  - document verification: `gh attestation verify <artifact> --repo
    <owner>/<repo>` or `cosign verify-blob ...` plus the expected
    workflow/ref.
- Container provenance/SBOM: W213's owner-gated `release.yml` path scans
  each per-arch OCI archive with pinned syft 1.58.0, signs the immutable
  `@sha256:` image and attaches a CycloneDX SBOM attestation via pinned
  cosign 2.4.1, verifies it, and uploads `container-release-evidence`
  (digests, SBOM SHA-256, metadata, logs). Hosted execution is not run/
  claimed; image digest/SBOM attachment into `MANIFEST.txt`/release notes is
  still manual (no combined multi-arch index).
- Be honest about SLSA level: a normal GitHub-hosted workflow with
  provenance is at best L2-like until builder isolation/hardened
  non-falsifiable provenance is evaluated/audited; do not advertise L3
  without review. **W93 status:** workflow implementation is in place and
  locally validated, but verification on a hosted draft release has not been
  executed; first hosted draft run + recorded verification output remain GA
  blockers. **W213 container status:** workflow wiring/scripts are locally
  validated offline only; no hosted push/signature/attestation exists yet.

## 7. Reproducible build goals

**Current state:**

- `scripts/release/build_release.sh` makes the *packaging* deterministic-ish:
  fixed `SOURCE_DATE_EPOCH` (default HEAD commit time), sorted tar member
  list, ustar format, normalized `0755`/`0644` modes and root/0 ownership,
  normalized mtimes, and `gzip -n` (no gzip timestamp/name). A repeat
  packaging run with identical inputs and epoch produced an identical tarball
  hash in the W12 dry-run validation and in the W57 Linux aarch64 validation
  (fast-profile tarball SHA-256 `4bb12454...ff04d66`, byte-identical rerun;
  release tarball SHA-256 `ec79763a...d8733ef`; see
  [`release-artifact-validation.md`](release-artifact-validation.md)). The
  macOS bsdtar packaging branch also produced valid, content-equivalent
  tarball bytes with a different archive hash, so cross-platform byte identity is
  still not guaranteed. A local Debian 12 `rust:1.96-bookworm` release build
  (`main_main/full`, aarch64) produced binaries whose highest required glibc
  symbol version is `GLIBC_2.34`; the release workflow now builds Linux
  artifacts in a digest-pinned Debian 12 container (W60), while the
  `Dockerfile` `RUST_IMAGE` is still tag-pinned.
  A real Docker build (release profile, 176 s) validated the build stage,
  runtime base digest, entrypoint, and image smoke, but the Docker-built
  `postgres` hash differed from the worktree release binary (`/src` vs
  `/repo` build path) while `initdb` matched exactly — concrete evidence
  that path remapping is still needed for reproducibility.
- The *compiled binaries* are not yet guaranteed bit-reproducible:
  workspace paths can be embedded (panic/source paths, even with
  `debug = 0`, `strip = "symbols"` in `profile.dist`); linker/build-id and
  system library versions (RE2, libc, Apple linker) vary; the Rust build
  image is tag-pinned; GitHub runner images change; PGO/tuned builds depend
  on profiles/corpus; macOS ad-hoc/Developer ID signing and Apple timestamps
  change bytes after linking.
- `Cargo.lock` pins crates.io versions, but sources are not vendored in the
  repository (builds fetch crates over the network unless cached); only
  `third_party/` patches are vendored.

**Goals (priority order):**

1. **Hermetic inputs:** pin Rust toolchain 1.96.0, `rust:1.96.0-bookworm`
   image digest, Linux build container image digest and package set
   (including RE2), `Cargo.lock`, `.cargo/config.toml`/
   `scripts/openssl-src-perl.sh`, and `third_party/` patches. Vendor crates
   (`cargo vendor`) or use a checksum-verified offline cache/mirror so
   release builds can run `cargo build --offline --locked` (**TODO**).
2. **Path/timestamp normalization:** adopt `--remap-path-prefix` (e.g.
   map the checkout/workspace path to `/build/pgrust`) and evaluate
   `-C trim-paths` on pinned Rust 1.96.0 before enabling; set
   `CARGO_INCREMENTAL=0`, `TZ=UTC`, `LC_ALL=C`, stable `CARGO_HOME`, and
   `SOURCE_DATE_EPOCH` from the commit. Avoid embedding build timestamps.
3. **Pinned linker/toolchain:** record linker and C compiler versions in
   `BUILD_INFO.json`; prefer lld/GNU ld consistent per target and avoid
   nondeterministic build-id/timestamp flags. The dormant x86_64 DT_RELR
   switch in `main_main/build.rs` stays off until validated (see comment).
4. **Reproducibility verification:** add a release/reproducibility job that
   builds the same commit twice in two clean environments (or compares
   against a rebuild from source) and compares `SHA256SUMS`/binary hashes;
   investigate and document any differences. Start with the unsigned Linux
   tarballs; macOS signed artifacts and PGO builds may legitimately differ —
   document allowed variance and compare the unsigned/input profile hashes
   instead.
5. **PGO/tuned builds:** pin the PGO training corpus (`PGO-CORPUS sha256=...`
   logged by `benchmarks/pgo/gen-corpus.sh`), profdata, and compiler
   versions; restore the missing builder scripts referenced by
   `benchmarks/pgo/README.md` (`scripts/release/linux-builder.sh`,
   `pgo-train.sh`, `benchmarks/build-pgo.sh`) or remove those README claims
   until reproducible (**TODO**, tied to process.md artifact matrix gap).
6. **Documentation:** document the exact reproducibility recipe and
   verification command in this file/release notes once a reproducible build
   is demonstrated; do not claim bit-for-bit reproducibility before a
   two-build comparison passes.

## 8. Signing keys and custody

**Current state:** no release signing keys or custody process are recorded
in this repository. macOS binaries are signed ad hoc only (README Gatekeeper
note); tags are not signed by default; no artifact/SBOM/provenance
signatures exist. W207/W213 provide digest-pinned cosign sign/verify scripts
and an owner-gated release workflow path (keyless OIDC or base64 key secrets
to 0600 temp files, never echoed/argv), but they are locally tested offline
only: no cosign key material or registry credentials are configured and no
image signature/attestation has been published.

**Target controls:**

- **Prefer keyless signing** (Sigstore/Fulcio/Rekor via GitHub OIDC) for
  artifact, SBOM, and provenance signatures. No long-lived artifact signing
  key to lose; identity is bound to the repository/workflow/environment and
  signatures are transparency-logged. Requires `id-token: write` and
  `attestations: write` only in the release job, protected environment, and
  pinned tooling; document verification commands. **TODO.**
- **macOS Developer ID and notarization:** create/own the Developer ID
  Application certificate and App Store Connect API key in the Apple
  Developer account; store the certificate (P12 + password), identity, and
  notary key as encrypted GitHub Actions secrets scoped to a protected
  `release` environment with required reviewers. Restrict secret access to
  release maintainers; use a temporary keychain in the job and delete it in
  an `always()` step; never echo secrets or commit key material. Rotation:
  revoke/reissue the Developer ID cert or API key via Apple, update secrets,
  and record the change; removal of the old key from the job is immediate.
- **Docker Hub:** use a scoped read/write token (or OIDC/trusted publishing
  if available) stored in the protected `release` environment; never use a
  personal password; rotate on maintainer changes; separate credentials per
  registry/repository if expanded. **TODO.**
- **Tag/GPG signing (optional/if adopted):** use hardware-backed keys
  (YubiKey/HSM) or an offline maintainer key with subkeys and expiration;
  publish the fingerprint in the repository/security docs; keep an offline
  encrypted backup and a pre-generated revocation certificate; require
  multi-maintainer approval for releases and key changes. Do not store
  private keys in the repository or CI secrets unless the workflow requires
  them (prefer keyless).
- **Repository controls:** protect `v*` tags against moves/deletes, protect
  `main` and `release/*` branches, require reviews/status checks, enable
  2FA/secret scanning/push protection, pin Actions by SHA, and restrict who
  can approve the `release` environment. **TODO:** these are repository
  settings outside this worktree.
- **Compromise response:** revoke/rotate keys and tokens immediately,
  revoke affected attestations/signatures, publish a security advisory per
  `SECURITY.md`, withdraw/yank affected artifacts per process.md §11, and
  rebuild/release under a new version. Preserve logs/hashes for forensics.

## 9. Vulnerability response integration with `SECURITY.md`

W4's `SECURITY.md` (on `main`; merge prerequisite) defines:

- **Supported versions:** `v0.4-beta` best effort only; older/pre-v0.4-beta
  builds unsupported; no production/LTS version, no backport window, no bug
  bounty, no SLA.
- **Reporting:** GitHub private vulnerability reporting preferred (TODO:
  confirm canonical upstream repo/enable it and replace the placeholder);
  maintainer contact is a placeholder to designate before public reliance.
  Do not open public issues/PRs for suspected vulnerabilities.
- **Targets:** initial acknowledgement within 5 business days, triage/
  severity within 10 business days, remediation plan within 30 days
  (Critical/High) or 90 days (other), coordinated disclosure default 90 days
  from report or agreed date; severity rubric (Critical/High/Medium/Low).
  These are best-effort targets, not contractual SLAs.

Supply-chain process integration:

1. **Detection:** RustSec/GitHub advisories (via cargo-deny/cargo-audit and
   repository notifications), maintainer reports, and security disclosures
   through the `SECURITY.md` private channel. Monitor advisories for the
   pinned dependency graph and container base image; triage
   `unmaintained`/`yanked` warnings in `deny.toml` too.
2. **Triage:** assign severity per `SECURITY.md`; determine whether the
   vulnerable code/feature is reachable in shipped `main_main/full` builds
   (and in the Docker image/client tools), whether a workaround exists, and
   whether an advisory/embargo applies. Record decisions and expiry for any
   `deny.toml` ignore/exception (W4 owns the file).
3. **Fix and verify:** fix on `main` (update `Cargo.lock`/dependency or patch
   `third_party/`, add regression tests), run CI/nightly and release gates,
   and add a `Security` entry to `CHANGELOG.md` once disclosure timing
   allows. For dependency vulnerabilities, rebuild with the new lockfile and
   regenerate SBOM/provenance.
4. **Release:** ship the fix in a new version/tag (never mutate a published
   tag/asset; see process.md §11). Draft release notes must respect the
   coordinated-disclosure date; include advisory link, affected/fixed
   versions, severity, and mitigation. If a release is already public and
   affected, follow the yank/rollback policy and notify users via the
   advisory/website channels.
5. **Post-incident:** update threat model/hardening docs, add/adjust audit
   gates, rotate any credentials if compromise is suspected, and record
   lessons in the CHANGELOG/advisory. Until the `SECURITY.md` contact/
   private-reporting placeholders are resolved, treat security intake as
   incomplete and track it as a release blocker for public/GA releases.

## 10. License and AGPL distribution

pgrust is licensed under **AGPL-3.0** (`LICENSE`). Portions derived from
PostgreSQL remain under the PostgreSQL License; the JIT code generator
(`crates/tpde/`) is ported from TPDE (Apache-2.0 WITH LLVM-exception),
Fadec, and Disarm (BSD-3-Clause); vendored PostgreSQL reference/proof C code,
Snowball, Ryu, Henry Spencer regex, Bison/flex output, IANA tzdata, and
other third-party notices are recorded in [`NOTICE`](../../NOTICE) and
[`ACKNOWLEDGEMENTS.md`](../../ACKNOWLEDGEMENTS.md). `crates/bin/initdb/share/PROVENANCE.md`
records the provenance of initdb share data.

Distribution requirements and controls:

- **Binary tarballs:** `scripts/release/build_release.sh` stages
  `LICENSE`, `NOTICE`, `README.md`, `ACKNOWLEDGEMENTS.md`, and
  `CHANGELOG.md` alongside the binaries; `BUILD_INFO.json` records the exact
  source commit/tag. Do not strip license/notice files or distribute a
  binary without its corresponding source tag/commit and third-party
  notices. Each release tag/source must remain publicly available for the
  life of the artifacts (AGPL source-offer obligation).
- **Network use (AGPL §13):** if a modified pgrust is offered as a network
  service, operators must offer users the corresponding source of the
  modified version. Document this in operator/deployment guidance and keep
  the source URL/commit visible in the binary/version metadata.
- **Docker images:** distributing the image is distribution of AGPL-covered
  binaries and the PostgreSQL base/client tools. **TODO:** ensure the image
  or its accompanying release includes `LICENSE`, `NOTICE`, third-party
  notices (including the PostgreSQL base image/client tools' license
  material), and a clear source offer/link (`PGRUST_SOURCE_URL` label
  exists; `org.opencontainers.image.source`/`revision` labels are stamped by
  `Dockerfile`). Verify license files are present/available before GA.
- **Dependency licenses:** `deny.toml`'s allowlist is limited to permissive
  licenses compatible with AGPL distribution; do not add copyleft/
  AGPL-incompatible licenses without legal review. Fix the 38 workspace
  crates lacking `publish`/`license` metadata rather than guessing
  clarifications; complete an online license audit (108 external crates
  lacked offline license data in W4's baseline). Generate a third-party
  license inventory/bundle (e.g., via SBOM license data or `cargo about`)
  as part of the SBOM work (**TODO**).
- **Vendored patches/notices:** `third_party/libmimalloc-sys` (MIT,
  mimalloc v3.3.2) and `third_party/allocator-api2` (MIT OR Apache-2.0)
  must keep their upstream license files/notices when updated; confirm
  `NOTICE` stays accurate when dependencies/vendored code change.
- **SBOM/license inventory:** once SBOM generation is wired (§5), include
  license expressions per component and review the inventory at release
  time. Legal review of AGPL/notice compliance (including the Docker image
  and website downloads) is **TODO / blocking for GA**.

## 11. Open items checklist

| Control | Owner | Status / next action |
| --- | --- | --- |
| Pinned Rust 1.96.0 (`rust-toolchain.toml`) + `--locked` | Maintainers | In place; record rustc/cargo in `BUILD_INFO.json` |
| `deny.toml` (W4) + cargo-deny 0.22.3 release job | W4/W12 | On `main`; W47 baseline recorded 53 advisories + 4 yanked warnings; W52 lockfile remediation makes the full online audit green (advisories/bans/licenses/sources ok; 0 yanked; no ignores); W54 wired fail-closed release + weekly/manual workflow config, GitHub Actions run evidence pending |
| Pin `RUST_IMAGE` and Linux build container/package set by digest | W12/release-eng | Release workflow Linux jobs now build in digest-pinned Debian 12 `rust@sha256:a339861...` with exact Rust 1.96.0 and a `GLIBC_<=2.34` check (W60); `Dockerfile` `RUST_IMAGE` still tag-pinned, apt package set not version-pinned, x86_64 and hosted run pending |
| Pin GitHub Actions by SHA; Dependabot/Renovate | W12/maintainers | W209 pinned all 164 workflow `uses:` refs to full 40-hex SHAs; W213 adds offline `supply-chain.yml` `action-pins` job + local strict gate; Dependabot config present (hosted runs owner-gated) |
| Pinned `cargo-audit` gate | W12 | W47 baseline run with 0.23.0 (53 vulns, 15 warnings); W52 online re-run green (0 vulnerabilities, 0 warnings); W54 wired fail-closed in `release.yml` + scheduled/manual `supply-chain.yml`; GitHub Actions run evidence pending |
| Scheduled online audit workflow (weekly + `workflow_dispatch`) | W12/W54 | Workflow config added (`.github/workflows/supply-chain.yml`, cargo-deny + cargo-audit + W213 offline `action-pins` job); local YAML/actionlint/offline validation only, no hosted run yet |
| `cargo-vet` evaluation | W12/W4 | TODO (recommended for GA) |
| SBOM via pinned cargo-cyclonedx 0.5.10 / syft v1.58.0 + container SBOM | W12/release-eng | W76 validated local generation/validation and added `scripts/release/generate_sbom.sh`; W93 made source SBOM required (`source-sbom`), added deterministic `assemble_release_assets.sh` (SBOM in SHA256SUMS/MANIFEST), attached it to the draft release, and added local tests; **hosted workflow unexecuted**. W168/W213 wire container SBOM generation (pinned syft 1.58.0 from reproducible OCI archives) into owner-gated `release.yml` `container-build`/`container-release` (offline tests only; no hosted container SBOM upload/attestation yet; GA blocking) |
| SLSA-style provenance/Sigstore attestations | W12/release-eng | W93 added least-privilege `attest` job with pinned `actions/attest-build-provenance` and fail-closed `gh attestation verify` in release job (exact 12 subjects); locally validated only, **hosted draft verification pending**. W207/W213 add digest-pinned cosign sign/verify scripts + owner-gated workflow container sign/attest/verify/report path (offline tests only; no hosted container signature/attestation yet; GA blocking) |
| Reproducible build recipe (path remap, vendoring, two-build check) | W12/release-eng | TODO; packaging deterministic-ish now |
| Restore PGO/tuned builder scripts or fix README claims | W11/W12 | Open gap |
| Signing keys/custody (macOS Developer ID/notary, Sigstore, Docker, tag signing) | W12/maintainers | W207/W213 cosign keyless/key hooks + owner-gated workflow wiring exist offline only; keys/registry secrets, macOS Developer ID, tag signing, and hosted signing runs remain TODO; documented plan above |
| SECURITY.md intake placeholders (repo/contact) resolved | W4/maintainers | TODO before public reliance |
| AGPL license/notice/source in tarballs + Docker image + legal review | Maintainers/W12 | Tarballs include license/notice; W213 container image includes docs/LICENSE/NOTICE via W168 staging but registry/AGPL source-offer policy and legal review remain TODO |
