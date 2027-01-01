# pgrust Release Process and Runbook

Status: baseline release-engineering runbook for `v0.4-beta` (W12, 2026-12-22).
This document describes how releases are versioned, gated, packaged, verified,
signed, published, and rolled back. It is a **scaffold plus plan**: several
steps (macOS Developer ID signing/notarization, container SBOM/provenance,
Docker publish automation, full release-gate proofs, tuned/PGO artifacts) are
explicitly **TODO / blocking** and are called out below. Do not treat a
planned step as done. W93 (2026-12-22) wired source-SBOM attachment and
keyless provenance attestation/verification into `.github/workflows/release.yml`
and added `scripts/release/assemble_release_assets.sh`; these are **locally
validated only** and the hosted release workflow still has no GitHub Actions
run evidence. W137 (2026-12-23) adds an opt-in hosted release **dry-run**
workflow (`.github/workflows/release-dry-run.yml`) on branch
`workflow_dispatch` to exercise the real dist build/package/SBOM/assemble/
smoke/glibc flow without a tag, without creating a release, and without
signing or faking attestations; it too has only local validation evidence
until a hosted run is recorded. W157 (2026-12-23) ran a **local Linux aarch64
release dry-run equivalent** on clean commit `43a5936828eb` (dist build,
reproducible six-binary tarball, source SBOM via `cargo-cyclonedx 0.5.10`,
deterministic assembly/`--verify-only`, and `postgres:18 --network none`
unpacked live smoke all PASS; artifact SHA-256 `05eceb3ac14a7f6d...`,
evidence outside the repo under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w157-release/`). No release
script change was needed; hosted Actions remains disabled (`HTTP 422`), so
this is local-only dry-run evidence and does not replace a hosted dry-run or
tag-triggered release run. See
[`release-artifact-validation.md`](release-artifact-validation.md) §9. W160
(2026-12-23) then ran the **local Linux x86_64** dry-run equivalent on clean
commit `f781be701d` under Docker `--platform linux/amd64` (dist build 950.52 s
under emulation, all six binaries max `GLIBC_2.34`, reproducible tarball
SHA-256 `4212f691...d855c`, SBOM SHA-256 `bae53c94...07e7`, assembly and
`postgres:18 --network none` smoke PASS; evidence under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w160-x86/`, see
[`release-artifact-validation.md`](release-artifact-validation.md) §10). No
script fix was needed; hosted Actions remains disabled (`HTTP 422`). W162
(2026-12-23) locally reran the pinned `cargo-deny 0.22.3` + `cargo-audit
0.23.0` gates (all green, 0 findings, 1,688 advisories loaded) and `syft
1.58.0` repo inventory (17,234 components, 1,161/1,161 root lock coverage)
on current tree with no Cargo.lock/script changes; hosted execution,
container SBOM/provenance, Docker publish, and macOS signing remain open
(`docs/release/supply-chain-baseline.md` §12,
`docs/release/sbom-validation.md` §12). W168 (2026-12-23) added a local
prebuilt-tarball container packaging path (`scripts/release/build_container_image.sh`,
`scripts/release/container/Dockerfile`, `entrypoint-wrapper.sh`,
`smoke_container_image.sh`, `generate_container_sbom.sh`,
`test_build_container_image.sh`): validated release tarballs are packaged
into a non-root (`USER postgres`) image on digest-pinned
`postgres@sha256:5bf055c7...` (PostgreSQL 18.7, Debian 13.8), built as
byte-reproducible OCI archives for Linux aarch64/amd64, smoke-tested live
(non-root binaries + entrypoint/initdb/psql/pg_isready), and scanned with
pinned `syft 1.58.0` (container SBOMs 153 components / 148 Debian OS
packages; source SBOM comparison). Local-only evidence: no registry push,
published digest, signing, or provenance attestation occurred; hosted
Actions remains disabled (`HTTP 422`). See
[`release-artifact-validation.md`](release-artifact-validation.md) §12 and
[`sbom-validation.md`](sbom-validation.md) §13. W213 (2026-12-28) wired an
**owner-gated container release path** into `.github/workflows/release.yml`
(`container-release-plan` -> `container-build` per-arch matrix ->
`container-release`) using the W168 packager/SBOM generator and W207
digest-pinned cosign sign/verify scripts, and added an offline `action-pins`
job to `.github/workflows/supply-chain.yml` running
`scripts/release/check_action_pins.sh --strict --check`. The container path
is disabled unless `vars.ENABLE_CONTAINER_RELEASE == 'true'` plus explicit
repo variables/secrets are configured; it fails closed when enabled but
misconfigured. Hosted execution is still pending (owner registry credentials/
approval and GitHub Actions currently disabled on the fork); no image push,
signature, SBOM attestation, or hosted workflow run is claimed. See
[`container-signing.md`](container-signing.md).

Related documents:

- [`README.md`](../../README.md) — user-facing install, tarball, Docker, and
  runtime claims (glibc 2.34+, macOS 11+, ad-hoc signing, tarball layout).
- [`docs/production/GOALS.md`](../production/GOALS.md) — production-readiness
  goals and the W1–W12 workstream backlog.
- [`docs/production/verification-gaps.md`](../production/verification-gaps.md)
  — what is actually runnable today and what the nightly workflow does not
  claim to verify.
- [`docs/release/supply-chain.md`](supply-chain.md) — dependency audit, SBOM,
  provenance, reproducibility, keys/custody, AGPL notes.
- [`RELEASE_CHECKLIST.md`](../../RELEASE_CHECKLIST.md) — operator checklist
  for tagging a release.
- [`CHANGELOG.md`](../../CHANGELOG.md) — Keep-a-Changelog release notes.
- [`scripts/release/build_release.sh`](../../scripts/release/build_release.sh)
  — tarball/checksum/build-metadata packager.
- [`scripts/release/build_container_image.sh`](../../scripts/release/build_container_image.sh),
  [`scripts/release/container/Dockerfile`](../../scripts/release/container/Dockerfile),
  [`scripts/release/container/entrypoint-wrapper.sh`](../../scripts/release/container/entrypoint-wrapper.sh),
  [`scripts/release/smoke_container_image.sh`](../../scripts/release/smoke_container_image.sh),
  [`scripts/release/generate_container_sbom.sh`](../../scripts/release/generate_container_sbom.sh)
  — W168 local prebuilt-tarball container image packager, runtime image,
  entrypoint wrapper, non-root/entrypoint smoke, and container SBOM generator.
- [`docs/release/release-artifact-validation.md`](release-artifact-validation.md)
  — local Linux aarch64 validation of `build_release.sh` tarballs (fast-profile
  and release), unpacked live smoke, `release`/`dist` profile builds, glibc
  symbol check, and Docker runtime/entrypoint validation.
- `.github/workflows/release.yml` — release workflow scaffold (preflight,
  supply-chain, Linux/macOS build matrix, packaging, attestation, draft GitHub
  Release, plus the W213 owner-gated container release path).
- [`docs/release/container-signing.md`](container-signing.md) — container
  image SBOM/sign/verify script hooks, owner-gated release workflow gates,
  required variables/secrets, action-pin policy, and honest remaining gaps.
- `.github/workflows/release-dry-run.yml` — opt-in branch
  `workflow_dispatch` release **dry-run** validation path (W137; no tag,
  no release creation, no signing/attestation). `scripts/release/smoke_release_tarball.sh`
  is the shared unpacked-tarball smoke runner used by the dry-run workflow.
- W4 (on `main`, merge prerequisite for this worktree):
  `SECURITY.md`, `deny.toml`, `docs/security/hardening.md`,
  `docs/security/threat-model.md`. W12 does not edit those files.

## 1. Current baseline and blockers

At `v0.4-beta` the project is a beta and **not recommended for production**
(`README.md`, "Status"). Native PostgreSQL 18 should remain the source of
truth for data that cannot be lost.

What exists in this checkout:

- Source builds with the pinned Rust 1.96.0 toolchain
  (`rust-toolchain.toml`; LLVM 22 is required for aarch64), `--locked`,
  `main_main/full` for the shipped feature set, and `--profile dist`
  (fat LTO) for published binaries. The server binary is `postgres`
  (from crate `main_main`); `initdb`, `psql`, the read-only
  `pg_controldata` tool, the offline `pg_checksums` tool, and the offline
  read-only `pg_waldump` tool are separate crates in `crates/bin/`
  (`pg_controldata` package `pg_controldata_cli`, which validates the
  control-file CRC/WAL segment size and reports `PGRUST_FORMAT`;
  `pg_checksums` package `pg_checksums_cli`, which checks, enables, or
  disables PG18 data page checksums on a shut-down cluster; `pg_waldump`
  package `pg_waldump_cli`, which decodes and displays PG18-compatible WAL
  records/statistics).
  `main_main`'s build script stages `share/` at
  `target/<triple>/<profile>/share/` (initdb share files, contrib/pl
  extension files, tsearch data, timezone data).
- The root `Dockerfile` builds a fork image from the checkout; its runtime
  base is pinned to a `postgres@sha256:...` digest, while the build image
  `rust:1.96.0-bookworm` is still tag-pinned (TODO: pin by digest).
  `scripts/build-image.sh` is the local image builder.
- W168 adds a separate **prebuilt-tarball** container packaging path:
  `scripts/release/build_container_image.sh` + `scripts/release/container/`
  validates a six-binary + W260 operator-payload release tarball, packages it onto digest-pinned
  `postgres@sha256:5bf055c7...` (PostgreSQL 18.7-1.pgdg13+5, Debian 13.8),
  sets non-root `USER postgres` (uid 999), labels OCI/`dev.pgrust.build.*`
  metadata, exports reproducible `type=oci,rewrite-timestamp=true` archives
  (and optional `--load`/`--docker-archive`/`--metadata-out`), and never
  pushes to a registry. `scripts/release/container/entrypoint-wrapper.sh`
  sources `docker/entrypoint.sh` and sets `PGHOST=/var/run/postgresql` for
  pgrust `psql` inside the entrypoint. `scripts/release/smoke_container_image.sh`
  and `scripts/release/generate_container_sbom.sh` (pinned `syft 1.58.0`)
  provide bounded live smoke and container SBOM validation; offline tests
  run in `verify-all.sh --lane script-dry-runs`. Locally validated on
  current commit `f1f6ea6c2e` for Linux aarch64 and x86_64 (emulated Docker)
  with byte-identical OCI rebuilds and live non-root/entrypoint smoke PASS;
  evidence under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/`.
  Still TODO: registry publish/digest recording, hosted workflow wiring,
  signing/provenance attestations, and the existing root `Dockerfile` build
  image digest pin.
- `scripts/release/build_release.sh` (new in W12; `pg_controldata` added to
  the staged binary set in W108, `pg_checksums` in W117, and `pg_waldump` in
  W120; W260 adds the repository operator payload) stages
  `bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}`
  plus docs and `scripts/ops/`, `deploy/`, `docs/runbooks/`, writes
  `BUILD_INFO.json` (including `payload_dirs` and the updated `layout`) and
  `SHA256SUMS`, and creates a deterministic-ish `.tar.gz` with a `.sha256`
  sidecar. Locally validated on Linux aarch64 (2026-12-22,
  W57) against `fast-profile` and `release` `main_main/full` binaries:
  byte-identical rerun, verified sidecar/internal/aggregate checksums, clean
  layout, and unpacked `initdb` → server → `psql` live smoke; see
  [`release-artifact-validation.md`](release-artifact-validation.md). W108
  updated packaging, the release workflow build/verify/smoke steps, the
  assembler `BUILD_INFO.json` validation, and the offline fixture test for
  `bin/pg_controldata`; W117 extended the same packaging, workflow
  build/verify/smoke steps (including a fresh-cluster `pg_checksums --check`),
  assembler validation, and offline fixtures to `bin/pg_checksums`; W120
  extended them to `bin/pg_waldump` (staging, BUILD_INFO binaries/layout,
  assembler, negative fixtures, workflow build/verify/glibc/smoke with
  post-run bounded first-record and `--stats --limit 25` checks) and updated
  `preflight_upgrade.sh` to report packaged `pg_checksums`/`pg_waldump`
  availability/version without running them. The full `dist` build with the
  added packages and the hosted tag workflow have not been run here (local
  fixture packaging and script tests only).
  W260 stages the operator payload `scripts/ops/`, `deploy/`, and
  `docs/runbooks/` as well: payload symlinks and missing required
  preflight/systemd/backup/runbook files fail the build; directories are
  normalized to 0755 and files to 0644/0755; `BUILD_INFO.json` records
  `"payload_dirs": ["deploy", "docs/runbooks", "scripts/ops"]` and
  `"layout": "bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}, deploy/, docs/runbooks/, scripts/ops/"`.
  This makes the packaged `scripts/ops/single_node_preflight.sh` resolve the
  tarball's `deploy/` by default (`SCRIPT_DIR/../..`). Official PostgreSQL 18
  tools are still **not** bundled, and some helpers/tests still expect
  repo-only paths (`scripts/replication`, `scripts/ci`, `crates/`,
  `docs/production`). W263 audited an unpacked W262 tarball and fixed the
  minimal standalone blockers: packaged `bin/share` fallback in
  `preflight_upgrade.sh`, `mawk`-compatible `test_wal_archive_crypt.sh`,
  packaged-runbook-only HA unit `Documentation=`, explicit repo-only SKIP
  (exit 77 / `skipTest`) for source-dependent Python contract tests, and
  explicit artifact-dir requirement for `live_observability_drill.sh`; all 29
  packaged `scripts/ops/test_*.sh` suites pass in Debian 12 with `--network
  none` (see [`release-artifact-validation.md`](release-artifact-validation.md)
  §15). W264 then added the repo-only `scripts/release/check_packaged_payload.sh`
  standalone audit helper (+ negative tests), neutralized repo-only markdown
  links in packaged runbooks, and rebuilt all three W260-layout tarballs from
  clean `755441d3c7` (see §16). `scripts/release/smoke_release_tarball.sh`, both inline smoke steps
  in `.github/workflows/release.yml`, and
  `scripts/release/assemble_release_assets.sh` were updated to require the new
  layout/payload (assembly also validates `payload_dirs` in `BUILD_INFO.json`);
  new `scripts/release/test_build_release.sh` covers fixture packaging,
  modes, checksums, default tarball `deploy/` resolution, absence of official
  PG18 tools, byte-identical rerun, and fail-closed missing-payload/symlink
  negatives. **W260 evidence itself was offline fixture-only;** W261 and W262
  subsequently rebuilt and live-smoke-tested the new layout locally on macOS
  arm64 and Linux aarch64/x86_64 respectively (below); hosted runs, uploads,
  and signing remain pending. Historical W57/W157/W160/W166 tarballs predate
  W260 and do not cover the payload layout.
- `.github/workflows/release.yml` (new in W12; supply-chain updates in W54;
  build/smoke hardening in W60; SBOM attachment + provenance wired in W93) is
  a draft workflow scaffold: it validates the tag and clean tree, runs pinned
  fail-closed `cargo-deny 0.22.3` (requires W4's `deny.toml`),
  `cargo-audit 0.23.0`, and a required pinned `cargo-cyclonedx 0.5.10` source
  SBOM step (uploaded as artifact `source-sbom`; `vars.ENABLE_SBOM` is
  retired), builds the Linux x86_64/aarch64 tarballs inside the digest-pinned
  Debian 12 container
  `rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`
  (exact Rust 1.96.0 installed via rustup per `rust-toolchain.toml`, with a
  fail-closed check rejecting GLIBC symbols newer than 2.34) and macOS arm64
  on `macos-15`, smoke-tests the unpacked tarball (layout, checksums,
  `--version`/`--help`, fresh-cluster `pg_controldata -D <data>` and
  `pg_checksums --check -D <data>` checks, then
  a disposable `initdb` -> server -> `psql` `SELECT version()` plus
  SQL/columnar checks, and post-shutdown bounded `pg_waldump` first-record and
  `--stats --limit 25` checks; Linux runs as unprivileged `pgrust` because the
  server refuses root), assembles/validates release
  assets + SBOM with `scripts/release/assemble_release_assets.sh`, attests
  the exact release subjects with pinned `actions/attest-build-provenance`
  in a least-privilege `attest` job (`id-token: write`, `attestations:
  write`), verifies every attestation with `gh attestation verify` in the
  `release` job, and creates a **draft** GitHub Release including the source
  SBOM (`pgrust-<version>-source.cdx.json`) and its hash in
  `SHA256SUMS`/`MANIFEST.txt`. W213 adds the owner-gated container release
  path (`container-release-plan`, `container-build`, `container-release`):
  disabled by default (`vars.ENABLE_CONTAINER_RELEASE` != `true` skips with a
  notice, no build); when enabled it fails closed on missing
  `vars.CONTAINER_REGISTRY` / `CONTAINER_REPOSITORY` / `CONTAINER_SIGN_MODE`,
  registry secrets (`CONTAINER_REGISTRY_USERNAME`/`CONTAINER_REGISTRY_TOKEN`),
  key-mode cosign key secrets, or tools; builds per-arch OCI archives +
  container SBOMs from validated Linux tarballs with digest-pinned bases,
  refuses existing destination tags, pushes per-arch `v<version>-amd64` /
  `v<version>-arm64` (never `latest`, no combined index), resolves immutable
  digests, signs/attests the CycloneDX SBOM via cosign 2.4.1 (keyless or key
  mode), verifies the signature/attestation, and uploads
  `container-release-evidence` (report JSON, SBOMs, metadata, logs). Hosted
  execution has not happened and depends on owner registry/credentials and
  Actions being enabled. `.github/workflows/supply-chain.yml` (W54) runs the
  same pinned audits weekly and on `workflow_dispatch`, and W213 adds an
  offline `action-pins` job running
  `scripts/release/check_action_pins.sh --strict --check`; none of these
  workflows has GitHub Actions run evidence yet. All workflow `uses:`
  references are pinned to full 40-hex commit SHAs (W209), enforced locally
  and by the new supply-chain job. The release workflow still does **not**
  sign/notarize macOS artifacts (credentials gated) and does not attach
  container digests to the draft release automatically.
- `.github/workflows/release-dry-run.yml` (W137) is an opt-in branch
  `workflow_dispatch` dry-run of the release build/package/SBOM/assemble/smoke/
  glibc flow: no tag is required/created, no GitHub Release is created, no
  secrets are referenced, and no signing/notarization or provenance attestation
  is performed/faked. It is locally validated (YAML/actionlint, extracted
  `bash -n`, shellcheck, offline assembler tests, fixture packaging/assembly)
  but has not yet been dispatched on GitHub Actions.
- CI (`ci.yml`) runs Ubuntu checks/lint/test subset; nightly (`nightly.yml`)
  runs offline verification lanes and records known gaps. See
  [`docs/production/verification-gaps.md`](../production/verification-gaps.md).

Blocking gaps for a production/GA release (not all block a beta prerelease;
see §4):

1. **Verification gaps (W1).** `regress/isolation-overlay/` has no executable
   runner (lane exits 78); `proofs/check-ledger-completeness.py` currently
   fails (duplicate/unexplained ledger oids); the full `proofs/run-suite.sh`
   release-gate tier is not wired (documented known time is on the order of
   hours/days under a mandatory serial 6 GiB protocol); live-server
   crash-simulator and fuzzgen modes need a DUT/cell; the full workspace test
   suite and sanitizers are not wired.
2. **macOS signing/notarization.** Current binaries are signed ad hoc, not
   notarized (`README.md`, Gatekeeper note). No Apple Developer credentials
   or signing automation exist in the repository. The workflow gates on
   secrets and fails closed for non-prerelease tags once secrets are present
   but automation is still a TODO.
3. **SBOM and provenance.** W93 wired required source-SBOM attachment and
   keyless provenance attestations/verification into `release.yml` config
   (locally validated only; no hosted GitHub Actions run yet). Remaining GA
   blockers: first hosted draft tag run evidence, container SBOM/provenance,
   pinning remaining Actions by commit SHA, and all-features/reproducibility
   SBOM gaps; pinned `cargo-deny` + `cargo-audit` gates (W54) also still lack
   hosted execution evidence (cargo-deny config comes from W4).
4. **Docker publishing.** No automated multi-arch build/push, digest
   recording, or container SBOM/provenance.
5. **Artifact matrix drift.** `README.md` lists tuned/PGO artifacts
   (`linux-x86_64-znver3`, `linux-aarch64-neoverse-v2`) and macOS x86_64 and
   universal tarballs for `v0.4-beta`, but the baseline workflow only builds
   Linux x86_64/aarch64 and macOS arm64. `benchmarks/pgo/README.md` references
   `scripts/release/linux-builder.sh`, `scripts/release/pgo-train.sh`, and
   `benchmarks/build-pgo.sh`, none of which are present in this checkout, so
   the README's tuned/PGO artifacts are not reproducible from this tree yet.
6. **Linux glibc floor and x86_64 evidence.** `README.md` claims Linux
   binaries need glibc 2.34+ (Debian 12, Ubuntu 22.04, RHEL/Rocky 9). W57
   measured `readelf --version-info`/`objdump -T` max symbol version
   **`GLIBC_2.34`** on all three binaries then shipped (pre-W108; the
   workflow glibc check now also covers the added `pg_controldata`,
   `pg_checksums`, and `pg_waldump` binaries, which have not been measured in
   a hosted/local `dist` build here) from a
   Debian 12 (`rust:1.96-bookworm`, glibc 2.36) `release`/`dist` aarch64
   build; W157 (2026-12-23) measured all six current-tree `dist` binaries on
   Linux aarch64 (max `GLIBC_2.34` each) from the same pinned image; W160
   (2026-12-23) measured all six current-tree `dist` binaries on Linux
   **x86_64** (Docker `--platform linux/amd64`, same pinned image; max
   `GLIBC_2.34` each, live smoke PASS); see
   [`release-artifact-validation.md`](release-artifact-validation.md) §9–§10.
   W60 moved the Linux release jobs from Ubuntu 24.04 runners (which needed
   `GLIBC_2.38`) into the digest-pinned Debian 12 container
   `rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`
   and added a fail-closed `objdump -T` check rejecting any symbol newer than
   `GLIBC_2.34`. Remaining before GA: the hosted workflow has not run, and
   runtime testing on the oldest supported distro is still pending. Do not
   silently ship a different floor than documented.
7. **Runtime layout/verification.** Tarballs use `bin/share/` (README and
   deploy templates set `PGRUST_PGSHAREDIR=/opt/pgrust/bin/share`); keep that
   layout and run a full unpacked `initdb` → server start → `psql SELECT
   version()` smoke before publishing. W60 added this live SQL/columnar smoke
   to both release workflow build jobs (with cleanup) and simulated it locally
   against the W57 release tarball; operators must still independently
   smoke-test downloaded release assets before publishing.

## 2. Versioning and channels

pgrust uses SemVer-like versions with pre-release suffixes:

| Form | Example | Channel | Notes |
| --- | --- | --- | --- |
| `MAJOR.MINOR.PATCH-beta` / `-beta.N` | `0.4-beta` | Beta pre-release | Current beta line. `README.md` and `PGRUST_VERSION` say `0.4-beta`. |
| `MAJOR.MINOR.PATCH-rc.N` | `0.4.0-rc.1` | Release candidate | Pre-release; only for a commit that is expected to become the final release. |
| `MAJOR.MINOR.PATCH` | `0.4.0` | GA/stable | Only after all GA blocking gates in §4 are closed. |

Rules:

- The git tag is `v<version>` (`v0.4-beta`, `v0.4.0-rc.1`, `v0.4.0`); the
  artifact filename uses `<version>` without the leading `v`
  (`pgrust-0.4-beta-linux-x86_64.tar.gz`). The release workflow strips the
  leading `v` and derives `version`, `tag`, and `prerelease` (a `-` in the
  version marks a prerelease).
- The server version string is compiled from
  `PGRUST_VERSION` in
  `crates/backend/utils/misc/guc_tables/src/consts.rs` (currently
  `"0.4-beta"`). Bump that constant (and any tests/README claims that pin
  it) in the release commit. Do not rely on the tag alone: `postgres
  --version` and `select version()` report the compiled constant.
- The build id beside the version comes from `PGRUST_BUILD_ID` at build
  time, falling back to the short git HEAD in a checkout
  (`main_main/build.rs`; max 40 chars of `[0-9A-Za-z._+-]`). Release builds
  set `PGRUST_BUILD_ID` to the short commit (`git rev-parse --short=7 HEAD`)
  in CI so the tarball and `select version()` identify the source commit.
- Published versions are immutable. Never move, delete, or re-point a
  published tag, re-upload a published asset under the same name, or reuse a
  version for different content. Fixes ship as a new pre-release or patch
  version.
- `latest` channels: do not move Docker `latest` (or any website "latest"
  pointer) for a prerelease/beta. `README.md` notes `malisper/pgrust:latest`
  still points at v0.3; moving it is a separate, deliberate GA action.
- Dates in `CHANGELOG.md` are filled in only when a release is published;
  the v0.4-beta entry is marked TBD because this checkout records no release
  date.

## 3. Branching and tagging

- Development happens on `main` (`README.md`, "Developing in the open").
  Release tags are cut from `main` (or from an optional `release/vX.Y`
  stabilization branch created at freeze).
- For a stabilization period, create `release/vX.Y` from `main`; land only
  release fixes there (cherry-picked from `main` where possible). Do not
  rewrite shared history.
- Hotfixes: fix on `main` first, then cherry-pick to the active release branch
  if one exists, and tag a new patch/pre-release version. `SECURITY.md`
  (W4) states there is no LTS branch and no backport window yet; fixes target
  the current beta/`main` on a best-effort basis.
- Tagging procedure (operator runs this; see
  [`RELEASE_CHECKLIST.md`](../../RELEASE_CHECKLIST.md)):
  1. Ensure the release commit is on `main`/release branch, CI is green,
     and the working tree is clean.
  2. Update `PGRUST_VERSION`, `CHANGELOG.md` (move `Unreleased` entries to
     the new version, fill notes/TBD only when known), and README claims if
     needed.
  3. Create an annotated tag (`git tag -a v<version> -m "pgrust <version>"`);
     use a signed tag (`git tag -s ...`) once release signing keys/custody
     are established (TODO; see `docs/release/supply-chain.md`).
  4. Push the tag (`git push origin v<version>`). Pushing a `v*` tag triggers
     `.github/workflows/release.yml`. Alternatively, run the workflow via
     `workflow_dispatch` **from the tag ref** (select the tag in "Use
     workflow from"); preflight rejects a branch ref or a tag that does not
     point at HEAD.
  5. The workflow creates a **draft** GitHub Release. Review and publish it
     manually only after the checklist and post-build checks pass.
- Tag protection: configure repository tag rulesets so `v*` tags cannot be
  moved/deleted by accident (TODO: repository settings, not in this
  checkout). GitHub Actions secrets should be scoped to a protected
  `release` environment with required reviewers (TODO).

## 4. Pre-release gates

A release candidate must have evidence on the exact commit being tagged.
"Green" means the command ran and passed; known gaps are not green evidence
and must be listed in the release notes/checklist as waivers for a beta.

| Gate | Workflow / command | What it covers today | v0.4-beta / prerelease | GA / stable |
| --- | --- | --- | --- | --- |
| PR CI | `.github/workflows/ci.yml` | Ubuntu 24.04: `xtask` workspace-deps + test-registry hygiene, `check-fast`, `lint-fast`, `check-dev`, 8-crate core lib test subset | Required green on the tagged commit | Required green |
| Nightly verification (W1) | `.github/workflows/nightly.yml`, `scripts/ci/verify-all.sh` | static gates (`proofs-manifest`, gap inventory), workspace hygiene/tests, offline crash-simulator, offline fuzzgen + `sitediff smoke --dry-run`, one Kani proof smoke | Required green or explicit documented waiver for known gaps | Required green with no unresolved gap waivers |
| Proofs (W1) | `proofs/lint-suite-rows.py`, `proofs/run-suite.sh` tiers, Kani 0.67.0 | Manifest lint passes; one per-commit harness runs nightly; full `per-commit` (~4.36 h known) and `release-gate` (~19.7 h known with `per-commit`) are **not wired**; `check-ledger-completeness.py` currently **fails** (211 duplicate oids, 44 unexplained at baseline `dde30f9049`) | Waiver required; record proof ledger status and the single smoke result in release notes | **Blocking**: fix ledger, wire `release-gate` tier on a dedicated serial runner, record results |
| Crash simulator (W1) | `scripts/ci/verify-all.sh --lane crash-simulator` | Offline standalone workspace tests + `simharness validate-profile profiles/default.json` | Required green (offline) | **Blocking**: live-server/fault drills against a built DUT |
| Fuzzgen (W1) | `scripts/ci/verify-all.sh --lane fuzzgen` | `cargo test -p fuzzgen --locked` + offline `sitediff smoke --dry-run` | Required green (offline) | **Blocking**: live differential/cell runs (missing `sitediff-cell.sh`, `covloop.sh`) |
| Regression/isolation (W1) | `scripts/ci/verify-all.sh --lane isolation-overlay` | Data-only overlay (444 specs, 407 expected, schedule.extra); no runner; exits 78 (GAP) | Waiver required; not verified | **Blocking**: real executable driver + DUT + expected-output pass |
| Workspace tests / sanitizers (W1) | `ci.yml` tests, nightly `workspace-tests` | 8-crate core lib subset; full 943-member suite and sanitizer wrappers are **not wired** | Core subset required green; note gap | **Blocking**: broader test shards + sanitizer lane |
| Supply-chain audit (W4/W12/W54/W93) | `release.yml` `supply-chain` job: `cargo deny check advisories bans licenses sources` (cargo-deny 0.22.3) + `cargo audit` (cargo-audit 0.23.0) + required source SBOM (`source-sbom` artifact, cargo-cyclonedx 0.5.10), all fail closed using `deny.toml`/`Cargo.lock`; `attest` job with pinned `actions/attest-build-provenance`; `release` job with `assemble_release_assets.sh --verify-only` + `gh attestation verify`; weekly/manual `.github/workflows/supply-chain.yml` | Wired in workflow config only (no GitHub Actions run evidence yet); W52 online baseline run was green (see `docs/release/supply-chain-baseline.md`); W93 SBOM/attestation code locally tested only | Required green for all tags (SBOM + provenance no longer waived for prerelease); hosted draft run pending | **Blocking**: first hosted workflow run evidence, container SBOM/provenance, remaining Action SHA pinning, macOS signing/notarization |
| Packaging + smoke | `scripts/release/build_release.sh`, release workflow smoke step | Staging, tarball layout, SHA256SUMS, BUILD_INFO.json, `--version` checks, unpacked `initdb` + server start + `psql` `SELECT version()` + SQL/columnar smoke with cleanup (W60); Linux glibc `<= 2.34` symbol check in build container; W108 added `bin/pg_controldata` staging, `--help`/`--version` smoke, and a read-only `pg_controldata -D <tmp>/data` check on the fresh cluster; W117 added `bin/pg_checksums` staging, `--help`/`--version` smoke, and a fresh-cluster `pg_checksums --check -D <tmp>/data` check; W120 added `bin/pg_waldump` staging, `--help`/`--version` smoke, glibc check, and post-shutdown bounded `pg_waldump` first-record/`--stats --limit 25` checks (workflow config and offline fixtures locally validated only) | Required green | Required green on all targets, including hosted execution (local x86_64/aarch64 dry-run PASS, W157/W160) |
| macOS signing/notarization | release workflow gated TODO step | Currently ad-hoc signed only | Waiver (README Gatekeeper note); warning emitted | **Blocking**: Developer ID + hardened runtime + notarization verified |
| Docker image | `release.yml` owner-gated `container-release-plan`/`container-build`/`container-release` jobs (W213) + `scripts/release/build_container_image.sh`/`generate_container_sbom.sh`/`sign_container_image.sh`/`verify_container_image_signature.sh`; root `Dockerfile`/`scripts/build-image.sh` source-build fork path | W168 local packaging of validated six-binary tarballs into non-root digest-pinned `postgres@sha256:5bf055c7...` reproducible OCI archives with local smoke + syft 1.58.0 container SBOM (`w168-container` evidence). W213 wires per-arch Linux x86_64/aarch64 build + SBOM + immutable tag push + cosign sign/attest + verification into `release.yml`, disabled unless `vars.ENABLE_CONTAINER_RELEASE == 'true'` and explicit registry/cosign variables/secrets are present; fail-closed on missing config/tools; offline-tested only (no hosted push/sign/verify yet). Root `Dockerfile` source build still uses old pinned 18.6 base + unpinned `RUST_IMAGE` | Offline validation + owner-enabled hosted run; record `container-release-evidence` digest/SBOM/metadata in notes | **Blocking**: owner-approved registry + registry/cosign secrets, hosted container-release run evidence, combined multi-arch index (optional; currently per-arch only) + digest/SBOM attachment to draft release/MANIFEST, AGPL/source metadata review, base image policy; `latest` never moved |
| Release checklist | [`RELEASE_CHECKLIST.md`](../../RELEASE_CHECKLIST.md) | Manual operator review of draft release, notes, checksums, artifacts | Required | Required |

Notes:

- Known W1 gaps are tracked in
  [`docs/production/verification-gaps.md`](../production/verification-gaps.md).
  The nightly workflow deliberately emits warnings for them; do not copy
  "workflow succeeded" into release notes as proof that those assets passed.
- The release workflow preflight runs the fast offline proofs manifest lint
  and script syntax checks; it does **not** rerun the entire nightly or the
  full proof tiers. Operators must attach/link the CI/nightly run URLs for
  the tagged commit in the release checklist.
- Supply-chain tooling/network: `cargo deny` and `cargo audit` need the
  RustSec advisory database (network access in CI) and a resolved dependency
  graph. The online baseline was executed locally/in Docker (W47, W52) and
  is green; W162 (2026-12-23) locally reran pinned `cargo-deny 0.22.3` +
  `cargo-audit 0.23.0` in digest-pinned `rust@sha256:a339861...` against the
  current 1,161-package `Cargo.lock` (all green, 0 findings, 1,688 advisories
  loaded; `deny.toml` unchanged) and pinned `syft 1.58.0` repo inventory
  (17,234 components, 1,161/1,161 root lock packages covered); the
  release/scheduled workflows are wired fail-closed (W54) but have not yet
  run on GitHub Actions (see `docs/release/supply-chain.md`,
  `docs/release/supply-chain-baseline.md` §12, and
  `docs/release/sbom-validation.md` §12). A failure is a release blocker
  unless triaged and documented.

### 4.1 Release dry-run workflow (hosted `workflow_dispatch`, no tag)

`.github/workflows/release-dry-run.yml` (W137) is an **opt-in, safe hosted
dry-run** for validating release changes on a branch before tagging. Dispatch
it manually from a branch in Actions (`Release dry-run` → "Run workflow"),
optionally setting `include_macos: true`, or locally with:

```bash
gh workflow run release-dry-run.yml --ref <branch> [-f include_macos=true]
```

What it does (mirrors the real release build/package/assembly/smoke path):

1. `preflight` (`ubuntu-24.04`): requires `workflow_dispatch`, checks a clean
   checkout, derives `version` from the compiled `PGRUST_VERSION` in
   `crates/backend/utils/misc/guc_tables/src/consts.rs` (no tag lookup/creation;
   metadata tag `v<version>` is a placeholder only), runs `bash -n`/`--help`
   checks for the release scripts plus `test_assemble_release_assets.sh`, and
   runs the `proofs-manifest` lane.
2. `supply-chain` (`ubuntu-24.04`): same pinned fail-closed cargo-deny 0.22.3
   + cargo-audit 0.23.0 checks and required `cargo-cyclonedx 0.5.10` source SBOM
   generation/validation (`scripts/release/generate_sbom.sh`) as `release.yml`;
   uploads `source-sbom`.
3. `build-linux` (`ubuntu-24.04` + digest-pinned Debian 12 container
   `rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`):
   exact Rust 1.96.0, dist-profile `main_main/full` build of
   `postgres`/`initdb`/`psql`/`pg_controldata`/`pg_checksums`/`pg_waldump`,
   fail-closed `<= GLIBC_2.34` symbol check on all six, packaging with
   `scripts/release/build_release.sh`, and unpacked-tarball smoke via
   `scripts/release/smoke_release_tarball.sh` (layout, sidecar/in-tarball
   checksums, `--version`/`--help`, fresh-cluster `pg_controldata`/
   `pg_checksums`, live `initdb` → server → `psql` SQL/columnar, bounded
   `pg_waldump` checks). Uploads `release-linux-x86_64`.
4. `build-macos` (optional via `include_macos`, `macos-15`): same dist build,
   verify, package, and smoke for `macos-arm64`; **explicitly ad-hoc signed
   only** — the Developer ID signing/notarization TODO is skipped, not faked
   (no Apple secrets referenced). Uploads `release-macos-arm64`.
5. `dry-run-bundle` (`ubuntu-24.04`, `contents: read` only): downloads
   platform artifacts + `source-sbom`, runs
   `scripts/release/assemble_release_assets.sh` then `--verify-only`, verifies
   aggregate `SHA256SUMS` with `sha256sum -c`/`shasum -a 256 -c`, rejects any
   invented signature/attestation files, writes an explicit dry-run report
   (`release-dry-run-report`), and uploads `release-dry-run-bundle`
   (`release-dry-run-*` artifacts, 14-day retention).

Safety boundary (what it deliberately does **not** do): no `contents: write`,
no `id-token: write`/`attestations: write`, no `gh release create`, no
`gh attestation verify`, no `actions/attest-build-provenance`, no Developer ID
signing/notarization, no Docker publish, and no tag ref requirement. Dry-run
artifacts/reports are **evidence only** and do **not** replace the
tag-triggered `release.yml` draft-release run, signed/notarized macOS
artifacts, or provenance attestation verification. Record the hosted run
URL/report in the release record; first hosted dry-run and tag release runs
remain TODO until executed.

Local validation evidence (2026-12-23, W137, macOS host, no hosted dispatch):
`ruby -ryaml` parse and `actionlint` on all workflows (clean); extracted `run:`
blocks from `release-dry-run.yml` (28 blocks) and `release.yml` (31 blocks)
`bash -n` clean; `shellcheck 0.12.0` clean on `scripts/release/**`; offline
`test_assemble_release_assets.sh` PASS; `test_preflight_upgrade.sh` PASS;
`verify-all.sh --lane script-lint` PASS (107 scripts `bash -n`, 31 scripts
shellcheck, 10 workflow YAML + actionlint, 116 Python py_compile);
`verify-all.sh --lane doc-paths` PASS (3841 citations, 0 missing);
`verify-all.sh --lane security-ratchet` PASS (no increase; 4451 files / 945
crates); a clean temporary git fixture exercised `build_release.sh`
(byte-identical rerun, six-binary layout, `dirty: false`) followed by
`assemble_release_assets.sh` + `--verify-only` + aggregate checksum
verification (PASS, fixture-only binaries; no full dist build or live smoke
run). Hosted dry-run execution and full dist build remain pending.

W157 local equivalent (2026-12-23, no hosted dispatch): on clean
`43a5936828eb` in Docker with the pinned Debian 12 image + Rust 1.96.0, the
current-tree Linux **aarch64** path ran end-to-end: dist `main_main/full`
build of all six binaries (359 s, max `GLIBC_2.34`), reproducible tarball
packaging (`SHA-256 05eceb3ac14a7f6dfb5819bb0ec45cdc688e2b9976edeee59e6aef9341604b7d`),
source SBOM (`cargo-cyclonedx 0.5.10`, `SHA-256
b5845a3f5891006f2129aca3dcc3e009ca88cb30f8401482730d54bfe896d526`),
`assemble_release_assets.sh` + `--verify-only` + `sha256sum -c SHA256SUMS`,
and `smoke_release_tarball.sh` in `postgres:18 --network none --user
postgres` (`SMOKE_OK`, live SQL/columnar + `pg_controldata`/`pg_checksums`/
`pg_waldump`). No scripts needed fixes; no tag/release/signing/attestation
was created. Evidence is outside the repo at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w157-release/`.

W160 local equivalent (2026-12-23, no hosted dispatch): on clean current-main
`f781be701d` under Docker `--platform linux/amd64` with the same pinned
Debian 12 image + Rust 1.96.0, the Linux **x86_64** path ran end-to-end: dist
`main_main/full` build of all six binaries (950.52 s under emulation, max
`GLIBC_2.34`), reproducible tarball
`pgrust-0.4-beta-linux-x86_64.tar.gz` (SHA-256
`4212f691b3060c9a7206fe77a42721f8a38074b955b9fab3b8de51e98efd855c`), source
SBOM (`cargo-cyclonedx 0.5.10`, SHA-256
`bae53c94efb64576fa5887cb88c38eb6f3d0d336952ec6b2f16685ef6afe07e7`),
`assemble_release_assets.sh` + `--verify-only` + `sha256sum -c SHA256SUMS`,
and `smoke_release_tarball.sh` in amd64 `postgres:18 --network none --user
postgres` (`SMOKE_OK`, live SQL/columnar + `pg_controldata`/`pg_checksums`/
`pg_waldump`; root→`runuser` re-exec also PASS). No scripts needed fixes; no
tag/release/signing/attestation was created. Evidence is outside the repo at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w160-x86/`. Hosted dispatch,
macOS build/smoke/signing, and tag-triggered `release.yml`/attestation
verification remain pending (Actions disabled, `HTTP 422`).

W166 local macOS equivalent (2026-12-23, no hosted dispatch): on a macOS
arm64 host (Darwin 27.2.0, pinned Rust 1.96.0) the current-tree macOS
**aarch64** path ran end-to-end from clean `46e2a10abc`: dist `main_main/full`
build of all six binaries (526 s / 8m46s, `--locked --offline`, isolated
target under the external W166 evidence dir; host lacks `brew re2`/pkg-config,
so an isolated static RE2 2021-11-01 archive + local pkg-config shim stood in
for `libre2-dev`/brew re2), reproducible tarball packaging
`pgrust-0.4-beta-macos-arm64.tar.gz` (32,620,645 B, SHA-256
`c3f475c1cbcbae0ea824d0c2b3929217d9b1f494de35928f99b83ee3395179ca`,
byte-identical rerun, `dirty: false`), and packaged `smoke_release_tarball.sh`
PASS (`SMOKE_OK`: sidecar + 888 in-tarball checksums, six-binary
version/help, fresh `initdb`, `pg_controldata` 1800, `pg_checksums` 0
bad/version 1, live SQL/columnar server `PostgreSQL 18.6 (pgrust 0.4-beta,
build 46e2a10) on aarch64-apple-darwin, 64-bit`, clean SIGINT, bounded
`pg_waldump`). All six binaries are Mach-O arm64 linking only system
`libSystem.B.dylib`, `libiconv.2.dylib` and (for `postgres`, `pg_checksums`,
`pg_waldump`) `libc++.1.dylib`; they are **linker-signed ad hoc**
(`flags=0x20002(adhoc,linker-signed)`), not Developer ID signed, not
notarized. No existing release script needed macOS fixes. W166 also added
`scripts/release/sign_macos.sh` + `notarize_macos.sh` +
`test_sign_macos.sh` and wired them into `release.yml` (see §7); offline tests
and a real ad-hoc runtime-signing round trip on binary copies PASS, while
real Developer ID signing/notarization could not run (host has
`0 valid identities found`, no `APPLE_NOTARY_*` secrets, no hosted Actions).
Evidence is outside the repo at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w166-macos/`.

**W260 note:** the W157/W160/W166 tarballs above are pre-W260 six-binary
artifacts and do not contain `scripts/ops/`, `deploy/`, or `docs/runbooks/`;
their checksum/layout measurements are not measurements of the W260 tarball.
W260's own evidence was offline fixture packaging/assembly/lint testing only
(see §3 script notes and [`release-artifact-validation.md`](release-artifact-validation.md)).
**W261 and W262 then ran real rebuilds + packaged live smoke of the W260
layout locally on macOS arm64 and Linux aarch64/x86_64 respectively**
(below); hosted runs, uploads, and signing are still pending.

W261 local macOS W260-payload rebuild (2026-12-31, no hosted dispatch): on a
macOS arm64 host (Darwin 27.2.0, pinned Rust 1.96.0) the **current W260
layout** ran end-to-end from clean `32d7a0a702` (W261 committed docs only; no
Rust/Cargo.lock/release-script changes): dist `main_main/full` build of all
six binaries (406.52 s / 6m46s, `--locked --offline`, target dir under the
external W261 evidence dir seeded by CoW clone of the W166 `target/` cache
so not cold; reused static RE2 2021-11-01 archive + local pkg-config shim),
`build_release.sh` packaging without
`--allow-dirty` (`dirty: false`) producing
`pgrust-0.4-beta-macos-arm64.tar.gz` **35,358,482 B**, SHA-256
`b21b44effc6c5dcead761f4ea8672defc6ae4dc374ffd8086edd36f33f8c8e94`
(byte-identical rerun; `BUILD_INFO.json` 748 B SHA-256
`b54db98a6b82e9f09b46856e26abef38fdc7e9a7ebd7707e5e52a1a44674a936` with
`payload_dirs`/new layout and `source_date_epoch` 1798692037 /
`2026-12-31T04:40:37Z`), and packaged `smoke_release_tarball.sh --build-id
32d7a0a` **PASS** (`SMOKE_OK`: sidecar + 1,012 in-tarball checksums, payload
dirs/key files/`BUILD_INFO`, packaged preflight `--help` + missing-tree
`--json` default `<root>/deploy` resolution, official PG18 tools absent, six
binary version/help, fresh `initdb`, `pg_controldata` 1800, `pg_checksums`
0 bad/version 1, live SQL/columnar `PostgreSQL 18.6 (pgrust 0.4-beta, build
32d7a0a) on aarch64-apple-darwin, 64-bit`, clean SIGINT, bounded
`pg_waldump`). Extraction found 1,056 tar members (1,013 files + 43 dirs,
single top-level dir), 124 payload files (scripts/ops 74, deploy 43,
docs/runbooks 7), 79 executable files, no symlinks, all dirs 0755 and
non-executable files 0644, no official PG18 tools. Packaged preflight
against the extracted tree with official PG18.7 tools on host (default
`deploy`, optional inputs omitted) exited 0: 22 PASS / 2 WARN / 0 FAIL.
Binaries are Mach-O arm64 linking only system dylibs; **linker ad-hoc
signed, not Developer ID signed/notarized**. Evidence outside the repo at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w261-macos-w260-tarball/`.
W261 itself was local macOS arm64 evidence only (no upload, tag/release, or
hosted Actions run); Linux x86_64/aarch64 real W260-layout rebuild/smoke was
subsequently covered by W262 below.

W262 local Linux W260-payload rebuild (2026-12-31, no hosted dispatch): on
clean `cacf4547c72a2b7fe1dbb030bc2f513878c7d838` (current `main` after W261;
W262 commits only docs, no Rust/`Cargo.lock`/release-script changes) inside
digest-pinned Debian 12 builder images (`rust@sha256:a339861...`, exact
`rustc/cargo 1.96.0`) with `--network none` and isolated `CARGO_HOME`/`target`
dirs seeded by CoW clone from W157/W160 caches (so **not** cold builds),
`cargo build --profile dist --locked --offline` (`main_main/full`,
`PGRUST_BUILD_ID=cacf454`) built all six ELF64 binaries: `linux-aarch64`
native arm64 (`w168-arm64-builder:rust1.96`) `real 552.84 s`, `linux-x86_64`
under `linux/amd64` emulation (`w160-x86-builder:rust1.96`) `real 803.84 s`
(parallel total wall 862 s). All six binaries per arch have max symbol
`GLIBC_2.34` and clean `--version`/`--help`. `build_release.sh` without
`--allow-dirty` (`dirty: false`, `source_date_epoch` 1798694776 /
`2026-12-31T05:26:16Z`) produced
byte-identical reruns:
`pgrust-0.4-beta-linux-aarch64.tar.gz` **36,739,563 B** SHA-256
`24cb35ca7f46d4b63ef4684fa054bba3547f255689d256000da1ce0e0b19c131` and
`pgrust-0.4-beta-linux-x86_64.tar.gz` **39,590,690 B** SHA-256
`4ceead49ded71b13d98e1a1081b95a981ab0e4fb36b4f0aa5cc74bb2f480048b`.
Fresh source SBOM (`cargo-cyclonedx 0.5.10`, offline arm64 builder, 1,942,179 B,
SHA-256 `0359c053d0b6ab6e740fa052431fb81de7b3f78e6b960d96606158f0e0249b1f`,
1,046 components all in 1,162-package `Cargo.lock`), plus
`assemble_release_assets.sh` for both Linux platforms, `--verify-only`, and
`SHA256SUMS` check all passed. Packaged `smoke_release_tarball.sh` passed
(`SMOKE_OK`) both in `postgres` digest-pinned containers with
`--network none --user postgres` and in root→`runuser` mode in builders;
server `version()` reported build `cacf454` on `aarch64-unknown-linux-gnu` and
`x86_64-unknown-linux-gnu`. Both unpacked tarballs have 1,056 members, 1,013
files + 43 dirs, 1,012 `SHA256SUMS` entries OK, 124 payload files, 79
executables, 0 symlinks, no official PG18 tools. Extracted preflight run inside
`postgres` with official PG18.7 tools at `/usr/lib/postgresql/18/bin`
and default `deploy` resolution exited 0 on both platforms: 22 PASS / 2 WARN /
0 FAIL, with all nine `tools.pg.*` checks and all eight unit/env checks PASS.
Evidence under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w262-linux-w260-tarball/`; full
detail in [`release-artifact-validation.md`](release-artifact-validation.md)
§14. Limits: local Docker on an arm64 host (x86_64 emulated, target caches
seeded), no upload/tag/release/hosted run, official PG18 tools not bundled.

W263 packaged-payload standalone audit (2026-12-31, no hosted dispatch):
extracted the W262 `linux-aarch64` tarball and ran the packaged shell/Python
tests in the `--network none` arm64 Debian 12 builder as non-root `tester`.
Pre-fix 28/30 shell suites passed; `test_preflight_upgrade.sh` missed the
packaged `bin/share` fallback and `test_wal_archive_crypt.sh` failed under
Debian `mawk` (`{64}` interval). Minimal payload fixes (no file-count change:
still 124 payload files) added `<root>/bin/share` fallback (with a new
`share-fallback` test case), POSIX/mawk 64-hex check, packaged-only HA unit
`Documentation=`, explicit repo-only SKIP (exit 77 / `skipTest`) for
`test_memory_views.py`, `test_monitoring_dashboards.py`, and one
`deploy/monitoring/tests/test_dashboards.py` case when the tarball lacks
source trees, and `--artifact-dir`/`PGRUST_ARTIFACT_DIR` requirement in
`live_observability_drill.sh` (no `/Users/` default). Re-verification on the
overlaid unpack tree: 29/29 packaged `test_*.sh` suites PASS
(`test_wal_archive_crypt.sh` 182/0, `test_single_node_preflight.sh` 238/0,
`test_preflight_upgrade.sh` with `share-fallback` PASS),
`test_memory_views.py` exit 77 SKIP, `test_monitoring_dashboards.py --json`
SKIP exit 77 / `--self-test` 10/0, packaged monitoring unittest 17 tests
`OK (skipped=1)`. `scripts/release/test_build_release.sh` now **93 passed /
0 failed** and asserts these packaged behaviors using the fixture tarball.
Limits: no tarball rebuild, so W261/W262 artifacts retain pre-W263 payloads;
full detail in [`release-artifact-validation.md`](release-artifact-validation.md)
§15.

W264 rebuilt W260/W263/W264 payload tarballs + standalone audit helper
(2027-01-01, no hosted dispatch): from clean
`755441d3c78d09b5de9d281e3933e45911cb5582` (W264 adds
`scripts/release/check_packaged_payload.sh` and
`scripts/release/test_check_packaged_payload.sh`, wires them into
`test_build_release.sh` **94 passed / 0 failed** and
`verify-all.sh --lane script-dry-runs`, and neutralizes repo-only markdown
links in packaged runbooks; no Rust/`Cargo.lock` change) rebuilt all three
tarballs with `PGRUST_BUILD_ID=755441d`, `source_date_epoch` 1798777314,
`dirty: false`, and byte-identical reruns from CoW-seeded target caches (not
cold): macOS arm64 native **35,361,001 B** SHA-256
`9630049794d1bfc094eab7e15ee452b9bf9f04f8ccfecbdd762d79611b48668d`
(`real 710.22 s`); Linux aarch64 **36,740,222 B** SHA-256
`46c968b9873dfc7a6fb9e48febe4d5498c7d91b52bb01482d142bac5e8dc2ac0`
(`real 758.20 s`); Linux x86_64 **39,596,524 B** SHA-256
`272aae36809d89626528de43dcdb24b95c01f229ac1086dd0532084cee344788`
(`real 1171.72 s` emulated, parallel wall 1238 s); all 12 Linux binaries max
`GLIBC_2.34`. Fresh source SBOM (`cargo-cyclonedx 0.5.10`, 1,942,179 B,
SHA-256 `fc9c00e80da8a1a9de689de2742014305e8ab9dd4b78fc05bda8a7d1d469d95e`,
1,046 components); `assemble_release_assets.sh` (two Linux platforms) +
`--verify-only` + `SHA256SUMS` check passed (`SHA256SUMS` SHA-256
`506953e55cbb99e8686f46946cc020accc914f5f3bbace4a7a4abc80a3bf141c`,
`MANIFEST.txt` SHA-256
`cffba7006f20a87cc65dbaf19cc26978b7d7881f798bfd94bf833bc2b75fcef9`).
All three: 1,056 members, 1,013 files, 1,012 checksums, 124 payload files
(74/43/7), 79 executables, 0 symlinks, no official PG18 tools; packaged
smoke `SMOKE_OK` (macOS host, Linux `postgres` non-root `--network none`, and
root→`runuser` builders); extracted preflight 22 PASS / 2 WARN / 0 FAIL on
all three (all nine official `tools.pg.*` checks PASS on Linux against
PostgreSQL 18.7). New repo-only audit helper passed on fresh extracted trees:
aarch64 full **41 passed / 0 failed**, x86_64 full **41 passed / 0 failed**, macOS
static (`--skip-shell-suites`) **12 passed / 0 failed**. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w264-rebuild-payload/`; full
detail in [`release-artifact-validation.md`](release-artifact-validation.md)
§16. Limits: local emulated/seeded/host-only evidence; no upload, tag,
release, signing/notarization, provenance, or hosted Actions run; official
PG18 tools, `docs/production/`, and repo-only trees remain unpackaged.

## 5. Artifact matrix

Baseline workflow matrix (`.github/workflows/release.yml`):

| Artifact platform | Rust target triple | Runner (W60) | Tarball name | Runtime claim / notes |
| --- | --- | --- | --- | --- |
| Linux x86_64 | `x86_64-unknown-linux-gnu` | `ubuntu-24.04` runner + digest-pinned Debian 12 `rust@sha256:a339861...` container | `pgrust-<version>-linux-x86_64.tar.gz` | README claims glibc 2.34+; workflow verifies max GLIBC symbol `<= 2.34` in the container. W160 local x86_64 dry-run PASS and W262 local real rebuild/smoke of the W260 operator-payload layout PASS (both max `GLIBC_2.34`, live smoke; W262 under `linux/amd64` emulation); hosted validation pending. |
| Linux aarch64 | `aarch64-unknown-linux-gnu` | `ubuntu-24.04-arm` runner + same digest-pinned Debian 12 container | `pgrust-<version>-linux-aarch64.tar.gz` | Same glibc `<= 2.34` check; requires arm64 runner (public-repo hosted label or self-hosted). Local aarch64 validation in W57/W60 and W262 real rebuild/smoke of the W260 operator-payload layout (local container on arm64 host, max `GLIBC_2.34`, live smoke). |
| macOS arm64 | `aarch64-apple-darwin` | `macos-15` (hosted Apple Silicon) | `pgrust-<version>-macos-arm64.tar.gz` | README claims macOS 11+; W166 local native build/smoke PASS and W261 local real rebuild/smoke of the W260 operator-payload layout PASS (six Mach-O arm64, system dylibs only), currently linker/ad-hoc signed, not notarized. Developer ID + notarization automation added (W166) but secrets/hosted run pending. |

Each tarball contains:

```
pgrust-<version>-<platform>/
  README.md
  LICENSE
  NOTICE
  ACKNOWLEDGEMENTS.md
  CHANGELOG.md
  BUILD_INFO.json
  SHA256SUMS
  bin/postgres
  bin/initdb
  bin/psql
  bin/pg_controldata
  bin/pg_checksums
  bin/pg_waldump
  bin/share/...        # postgres.bki, timezone/, extension/, tsearch_data/, ...
  deploy/...           # W260 operator payload: systemd/backup/monitoring templates
  docs/runbooks/...    # W260 operator payload: operations/backup/upgrade/HA runbooks
  scripts/ops/...      # W260 operator payload: preflight, backup, soak, drill helpers
```

W260 layout note: `BUILD_INFO.json` records
`"payload_dirs": ["deploy", "docs/runbooks", "scripts/ops"]` and `"layout":
"bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}, deploy/, docs/runbooks/, scripts/ops/"`.
Payload directories are mode 0755, executable payload files 0755, and other
payload files 0644; payload symlinks or missing required
preflight/systemd/backup/runbook files fail packaging. `docs/production/`,
`scripts/replication/`, `scripts/ci/`, `crates/`, and official PostgreSQL 18
tools are **not** packaged; some helpers still reference those repo-only
paths and are not all standalone from an unpacked tarball (W263 fixed the
payload audit blockers for the packaged shell test subset and added explicit
repo-only SKIP semantics for Python contract tests; W264 added the repo-only
`check_packaged_payload.sh` audit helper, fixed repo-only markdown links in
packaged runbooks, and rebuilt all three W260-layout tarballs from clean
`755441d3c7`; see §15/§16 of
[`release-artifact-validation.md`](release-artifact-validation.md)).

Binary contract: `postgres` (crate `main_main`, bin `postgres`), `initdb`
(crate/bin `initdb`), `psql` (crate/bin `psql`, the Rust client port),
`pg_controldata` (crate/bin `pg_controldata`, package `pg_controldata_cli`,
read-only control-file CRC/WAL-segment and `PGRUST_FORMAT` display),
`pg_checksums` (crate/bin `pg_checksums`, package `pg_checksums_cli`, offline
PG18 data page checksum `--check`/`--enable`/`--disable`), and `pg_waldump`
(crate/bin `pg_waldump`, package `pg_waldump_cli`, offline read-only
PG18-compatible WAL record/statistics decode/display with pgrust `pgrc`
descriptions). `pg_walsummary`, `pg_combinebackup`, `waldesc`, and `pagemask`
source crates remain workspace utilities and are **not** part of the published
tarball contract; the tarball does not include `pg_dump`, `pg_restore`,
`pg_basebackup`, `pg_ctl`, or other native PostgreSQL server/backup tools
(use official PostgreSQL 18 client tools or the Docker image where the
runbooks say so). Root `README.md`'s tarball tool list matches this six-binary
contract, now plus the W260 operator payload directories described above; this
process doc and `scripts/release/build_release.sh` are the authoritative
packaging contract. Official PostgreSQL 18 client/server/backup tools remain
outside the tarball.

Additional artifacts described in `README.md` for `v0.4-beta` but **not**
produced by the scaffold workflow:

- `linux-x86_64-znver3` and `linux-aarch64-neoverse-v2`: CPU-tuned builds
  (AMD Zen 3+ / Neoverse-V2); require target-cpu flags and profile-guided
  optimization. The PGO training corpus lives in `benchmarks/pgo/` and logs a
  `PGO-CORPUS sha256=...`; the release builder/PGO scripts referenced there
  are absent in this checkout. **TODO**: restore/document the PGO builder,
  pin the profile/corpus hashes, and add matrix entries (or stop claiming
  these artifacts until reproducible).
- `macos-x86_64` (Intel) and `macos-universal` (both architectures via lipo):
  need an x86_64 macOS runner/build plus universal packaging and the same
  signing/notarization work. **TODO**.
- Website downloads (`https://pgrust.com/downloads/v<version>/`):
  `MANIFEST.txt` plus per-tarball `.sha256` files. The GitHub Release draft
  carries aggregate `SHA256SUMS` and `MANIFEST.txt`; uploading to the website
  is a manual follow-up until automated.

Docker image:

- Published image name per README: `malisper/pgrust`; tags
  `v<version>` (multi-arch amd64+arm64), `v<version>-amd64`,
  `v<version>-arm64`. Root `Dockerfile` builds a fork image from source
  using `postgres@sha256:f1ea...` as the runtime base and removes stock
  server-side binaries while keeping PostgreSQL 18 client tools (`psql`,
  `pg_dump`, `pg_restore`, `pg_isready`, ...) and pgrust's `postgres`/
  `initdb` plus entrypoint.
- Baseline image build: `scripts/build-image.sh` with
  `PGRUST_CARGO_PROFILE=dist` (default), `PGRUST_BUILD_ID` short commit,
  `PGRUST_SOURCE_URL`; see README "Building a fork image". The pinned
  `postgres@sha256:f1ea...` base declares `VOLUME /var/lib/postgresql` and
  default `PGDATA=/var/lib/postgresql/18/docker`; README/Dockerfile/comments
  document that layout (W60 corrected the stale pre-PG18
  `/var/lib/postgresql/data` text).
- **TODO**: pin `RUST_IMAGE` (`rust:1.96.0-bookworm`) by digest, add a
  release workflow job (gated on `DOCKERHUB_USERNAME`/`DOCKERHUB_TOKEN` and
  multi-arch buildx) that builds/pushes and records the resulting digest(s).
  Also include license/NOTICE/source metadata in the image (AGPL; see
  `docs/release/supply-chain.md`).

## 6. Packaging and checksums

The packaging script does not build binaries and never uses the network.
Build first (heavy; fat-LTO `dist` profile over a ~943-member workspace; do
not run in light validation):

```bash
cargo build --profile dist --locked --target <triple> \
  -p main_main -p initdb -p psql -p pg_controldata_cli \
  -p pg_checksums_cli -p pg_waldump_cli --features main_main/full
```

Prerequisites: pinned Rust 1.96.0 (`rust-toolchain.toml`), RE2
(`libre2-dev` on Debian/Ubuntu; `brew install re2` on macOS), `pkg-config`,
C toolchain and perl for vendored OpenSSL (`main_main/full` activates
`vendored-openssl`; `.cargo/config.toml` wires
`scripts/openssl-src-perl.sh`). The build stages the share tree at
`target/<triple>/dist/share/`.

Package:

```bash
scripts/release/build_release.sh \
  --version <version> \
  --commit <full-git-sha> \
  --target <triple> \
  --platform <platform-label> \
  --bin-dir target/<triple>/dist \
  --share-dir target/<triple>/dist/share \
  --out-dir target/release-artifacts \
  --profile dist --features main_main/full \
  --source-date-epoch <git-commit-epoch> \
  --rustc "$(rustc --version)" --cargo "$(cargo --version)"
```

Script behavior:

- Refuses a dirty git worktree (tracked or untracked changes), a non-git
  tree, or a `--commit` that does not match HEAD unless `--allow-dirty` is
  passed; records `dirty` in `BUILD_INFO.json` (`true`, `false`, or `null`
  for non-git). Real releases must be clean (`dirty: false`).
- Requires executable `postgres`, `initdb`, `psql`, `pg_controldata`,
  `pg_checksums`, `pg_waldump` (or `--bin NAME=PATH` overrides for each) and a
  share tree containing `postgres.bki`, `timezone/`, and `extension/`.
- Copies `README.md`, `LICENSE`, `NOTICE` (required) plus
  `ACKNOWLEDGEMENTS.md` and `CHANGELOG.md` when present; normalizes modes
  (`0755` binaries/dirs, `0644` files), normalizes mtimes to
  `SOURCE_DATE_EPOCH` (default: HEAD commit time), sorts the tar member list,
  uses ustar with root/0 ownership, and compresses with `gzip -n` (no
  timestamp/name in the gzip header). Re-running with the same inputs/epoch
  produces the same tarball hash in practice; cross-platform byte-identical
  builds are a goal, not a guarantee (see `docs/release/supply-chain.md`).
- Writes inside the tarball:
  - `BUILD_INFO.json` — schema version, name, version, tag, commit, target
    triple, platform label, profile, features, dirty flag,
    `source_date_epoch`/`source_date_utc`, rustc/cargo versions, binaries,
    layout.
  - `SHA256SUMS` — sorted SHA-256 of every payload file relative to the
    tarball root (excluding `SHA256SUMS` itself).
- Writes next to the tarball in `--out-dir`:
  - `pgrust-<version>-<platform>.tar.gz`
  - `pgrust-<version>-<platform>.tar.gz.sha256` (standard
    `<64-hex>  <basename>` sidecar; works with `sha256sum -c` and
    `shasum -a 256 -c`)
  - `pgrust-<version>-<platform>.BUILD_INFO.json`
  - `SHA256SUMS` — aggregate tarball checksums, updated/sorted per run.
- The release workflow's `attest` job downloads all platform artifacts plus
  the `source-sbom` artifact, validates tarballs/sidecars/`BUILD_INFO.json`/
  SBOM, writes aggregate `SHA256SUMS` (tarballs + SBOM) and `MANIFEST.txt`
  (including the SBOM SHA-256/metadata and `Cargo.lock` SHA-256) with
  `scripts/release/assemble_release_assets.sh`, and attests the exact release
  subjects; the `release` job re-verifies the bundle byte-for-byte and the
  attestations before attaching the files to the draft release. These W93
  steps are locally validated only; the hosted workflow has not run.

Verification commands (Linux / macOS):

```bash
# From the directory containing the downloaded tarball and .sha256 sidecar:
sha256sum -c pgrust-<version>-<platform>.tar.gz.sha256
# macOS: shasum -a 256 -c pgrust-<version>-<platform>.tar.gz.sha256

tar -xzf pgrust-<version>-<platform>.tar.gz
cd pgrust-<version>-<platform>
sha256sum -c SHA256SUMS        # or: shasum -a 256 -c SHA256SUMS
bin/postgres --version
bin/initdb --version
bin/psql --version
bin/pg_controldata --version
bin/pg_controldata --help >/dev/null
bin/pg_checksums --version
bin/pg_checksums --help >/dev/null
bin/pg_waldump --version
bin/pg_waldump --help >/dev/null
cat BUILD_INFO.json
# after creating a disposable cluster with bin/initdb -D <tmp>/data:
bin/pg_controldata -D <tmp>/data
bin/pg_checksums --check -D <tmp>/data
# after clean shutdown (bounded: current pgrust WAL has a zeroed tail):
WAL_SEG="$(ls <tmp>/data/pg_wal | grep -E '^[0-9A-F]{24}$' | sort | head -n 1)"
bin/pg_waldump -p <tmp>/data/pg_wal "$WAL_SEG" --limit 1
bin/pg_waldump -p <tmp>/data/pg_wal "$WAL_SEG" --stats --limit 25
```

Checksums protect against accidental corruption and mirror tampering, not a
compromised release channel. Authenticity requires signed checksums/tags or
provenance attestations. W93 wired keyless GitHub artifact-attestation
provenance into the release workflow config (locally validated only, not yet
run on Actions); verify a downloaded release artifact with:

```bash
gh attestation verify pgrust-<version>-<platform>.tar.gz \
  --repo <owner>/<repo> \
  --signer-workflow <owner>/<repo>/.github/workflows/release.yml
gh attestation verify pgrust-<version>-source.cdx.json \
  --repo <owner>/<repo> \
  --signer-workflow <owner>/<repo>/.github/workflows/release.yml
```

Never publish a release whose `.sha256` does not match the uploaded tarball.

Local validation evidence (Linux aarch64, 2026-12-22, W57): both a
`fast-profile` and a `release` `main_main/full` tarball packaged cleanly from
a clean worktree, reruns produced a byte-identical tarball (GNU tar), the
macOS bsdtar branch produced equivalent contents, and extraction in a fresh
unprivileged container passed the full `initdb` → server start → `psql`
core/columnar/full-feature smoke. The `release` tarball (34,417,428 bytes,
SHA-256 `ec79763a...d8733ef`) carried `build 40a2cf0` in `select version()`.
W60 added the full live SQL/columnar smoke to the release workflow's Linux
and macOS build jobs and simulated the workflow smoke command locally against
the W57 release tarball in the pinned Debian 12 container (PASS). W120 added
`pg_waldump` release packaging/fixtures and live-validated `pg_checksums`/
`pg_waldump` on a Linux pgrust data directory (fresh-cluster checksums PASS;
heap+`pgrcolumnar` cluster fails `pg_checksums` on non-8 KiB `pgrc_*` files;
`pg_waldump` bounded reads PASS, unbounded to-end `--stats` hits the zeroed
WAL tail with `invalid record length`, exit 1). See
[`release-artifact-validation.md`](release-artifact-validation.md). Hosted
workflow execution remains pending; local Linux x86_64 dry-run PASS is
recorded in W160 (§10). Details and exact commands:
[`release-artifact-validation.md`](release-artifact-validation.md) and its
W60 section (§7).

## 7. Signing and notarization

### macOS

Current state (`README.md`, "A note on Gatekeeper"): released macOS binaries
are **ad-hoc signed, not notarized** (W166 local build confirms linker ad-hoc
signatures `flags=0x20002(adhoc,linker-signed)` on all six Mach-O binaries).
Downloads via `curl` do not get the quarantine flag so Gatekeeper stays out
of the way; browser downloads are refused until the user clears quarantine or
approves each binary. Do not describe current artifacts as "signed and
notarized".

Signing/notarization automation added in W166 (locally validated with
offline shims + a real ad-hoc codesign round trip; **never executed against
Apple with real Developer ID/notary credentials or on hosted Actions**):

- `scripts/release/sign_macos.sh` signs the six Mach-O binaries
  (`postgres`, `initdb`, `psql`, `pg_controldata`, `pg_checksums`,
  `pg_waldump`) with `codesign --force --sign IDENTITY --options runtime
  --timestamp[=URL]` plus optional `--entitlements`, then gates each binary
  with `codesign --verify --deep --strict` and a `codesign -dv` check for
  Developer ID authority, team identifier, hardened runtime and timestamp.
  `--import-cert` imports `MACOS_SIGN_CERT_P12_BASE64` +
  `MACOS_SIGN_CERT_PASSWORD` into a 0700 temporary keychain removed on exit;
  `--check`/`--dry-run` make no changes; `--verify-only` re-checks existing
  signatures; `--adhoc-test` signs with `-`, `--options runtime`,
  `--timestamp=none` and labels output/report non-production / NOT notarized.
  Signing must happen **before** packaging/checksums.
- `scripts/release/notarize_macos.sh` submits a signed `.zip`/`.pkg`/`.dmg`
  with `xcrun notarytool submit --wait --output-format json` using
  `APPLE_NOTARY_KEY_ID`, `APPLE_NOTARY_ISSUER_ID`,
  `APPLE_NOTARY_KEY_P8_BASE64` (or `--key-file`/`--keychain-profile`),
  requires `"status": "Accepted"`, and optionally runs `xcrun stapler staple`
  + `validate` for `.pkg`/`.dmg` (`--staple`; tarballs and zip archives cannot
  be stapled). The API key secret is written to a 0600 temp file passed by
  path and deleted on exit; secrets are never printed. Modes:
  `--check`/`--dry-run`/`--submit`.
- `scripts/release/test_sign_macos.sh` offline shim tests both scripts +
  optional real ad-hoc codesign round trip; `release.yml` `build-macos` now
  calls `sign_macos.sh` (Developer ID, import temp keychain) before packaging
  and `notarize_macos.sh --submit` on a `ditto` zip of the signed `dist`
  binaries/share (not build cache) after smoke. When all Apple secrets are absent, prerelease tags emit a
  warning and ship the current ad-hoc-signed (not notarized) artifacts;
  non-prerelease tags and partial secret configurations fail closed.

Required GitHub Actions secrets (names are placeholders until configured in
the repository/organization `release` environment; do not create fake
values): `MACOS_SIGN_CERT_P12_BASE64`, `MACOS_SIGN_CERT_PASSWORD`,
`MACOS_SIGN_IDENTITY`, `APPLE_NOTARY_KEY_ID`, `APPLE_NOTARY_ISSUER_ID`,
`APPLE_NOTARY_KEY_P8_BASE64`. Real Developer ID signing, notarytool
submission/acceptance, any pkg/dmg stapling decision, and hosted workflow
execution remain open GA blockers. Note a zip of signed binaries is submitted
by the workflow; if maintainers instead choose a `.pkg`/`.dmg`, wire
`notarize_macos.sh --artifact ... --staple` and verify with `spctl -a -vv`.

Key custody and rotation: see `docs/release/supply-chain.md` §"Signing keys
and custody".

### Linux and tags

- Tag signing: use GPG/SSH-signed annotated tags (`git tag -s`) once release
  signing keys are established; currently unsigned annotated tags are the
  baseline. Publish the public key/fingerprint in the repository/security
  docs.
- Artifact signing/attestations: prefer Sigstore keyless (GitHub OIDC
  `id-token: write`, `attestations: write`). W93 wired keyless provenance via
  pinned `actions/attest-build-provenance` for tarballs, `.sha256` sidecars,
  `BUILD_INFO.json`, source SBOM, `SHA256SUMS`, and `MANIFEST.txt` in the
  `attest` job, plus fail-closed `gh attestation verify` in the `release` job;
  hosted execution is unvalidated and container provenance remains TODO.
  Detached GPG/minisign signatures over `SHA256SUMS` are optional and not
  wired; verification commands must be documented next to any signatures.

## 8. Docker image digest publishing

Current state: README documents published `malisper/pgrust` tags
(`v0.4-beta`, `v0.4-beta-amd64`, `v0.4-beta-arm64`); the repository has the
root `Dockerfile` and `scripts/build-image.sh` for building a fork image, and
W168 added a local **prebuilt-tarball** packager
(`scripts/release/build_container_image.sh` + `scripts/release/container/`)
with reproducible OCI export, non-root live smoke, and container SBOM
(`scripts/release/generate_container_sbom.sh`). W213 wires the owner-gated
release-workflow path (`container-release-plan` / `container-build` /
`container-release` in `.github/workflows/release.yml`) that builds
per-arch Linux OCI images + SBOMs from validated release tarballs, refuses
existing destination tags, pushes per-arch `v<version>-amd64` /
`v<version>-arm64` tags when enabled, resolves immutable digests, signs +
attests the CycloneDX SBOM with pinned cosign 2.4.1 (keyless or key mode),
verifies the signature/attestation, and uploads `container-release-evidence`.
It is disabled unless `vars.ENABLE_CONTAINER_RELEASE == 'true'` plus
owner-set vars/secrets (see [`container-signing.md`](container-signing.md))
and is locally validated offline only: no hosted workflow run, registry
push, published digest, cosign signature, or container SBOM attestation
exists yet, and no combined multi-arch manifest index is created.

W168 local prebuilt-tarball validation (2026-12-23, clean base commit
`f1f6ea6c2e`, Linux aarch64 + emulated x86_64; evidence under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/`):

- Base: `postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`
  (PostgreSQL 18.7-1.pgdg13+5, Debian 13.8, glibc 2.41). Six pgrust binaries
  are copied to `/usr/local/bin/` with `bin/share/`; stock conflicting
  binaries are removed; docs/LICENSE/NOTICE/BUILD_INFO/SHA256SUMS go to
  `/usr/share/doc/pgrust/`. Runtime `USER postgres` (uid 999), healthcheck
  `pg_isready -h /var/run/postgresql`, `STOPSIGNAL SIGINT`, PG18 PGDATA
  `/var/lib/postgresql/18/docker`, `VOLUME /var/lib/postgresql`.
- Entrypoint: `entrypoint-wrapper.sh` sources `docker/entrypoint.sh` and
  sets `PGHOST=/var/run/postgresql` for the internal pgrust `psql` helper
  (pgrust `psql` bare-socket default is `/tmp`); no change to
  `docker/entrypoint.sh`.
- Commands:
  `scripts/release/build_container_image.sh --tarball <tarball> --arch
  {arm64|x86_64} --tag pgrust-local:0.4-beta-{arm64|amd64} --load
  --output-oci <oci.tar> --metadata-out <metadata.json>`, then
  `scripts/release/smoke_container_image.sh --image <tag> --version 0.4-beta
  --build-id f1f6ea6`, then `scripts/release/generate_container_sbom.sh
  --archive <oci.tar> --archive-format oci --version 0.4-beta --output
  <cdx.json> --source-sbom <source.cdx.json>`.
- Image results (local tags only, no push):
  - aarch64: OCI archive SHA-256
    `083f74d12a7764913daa4cf8e8e8838bfb6ef753462ad2439996212587fba9c1`
    (202,885,120 B), manifest/image ID
    `sha256:ea26eb2a18d7a029168a3e567b11a484e32ce66bee20c7e11291ace3e4e2c1e5`,
    config digest
    `sha256:7c3c5d8c93676b1f0250c398a26615a3103ede115f647d0e31cef4a523f42c2d`,
    806,186,378 B uncompressed, 17 layers.
  - x86_64 (Docker `--platform linux/amd64` emulation): OCI archive SHA-256
    `151fbc711ae9ba48eb5f3a4b19fbdcab7f7242cd400a15c3ac971f97a348c53c`
    (206,508,032 B), manifest/image ID
    `sha256:b358e83eb736dd16f3338c4d57f1645aad26af17a99a4b81f4d3ea89d5c9a7fd`,
    config digest
    `sha256:2473a153e0a2bac5ce626cd394da276e49fb3e447386accb661dc4e94dc53263`,
    `793,818,782 B` uncompressed, 17 layers.
  - Two builds per arch produced byte-identical OCI archives (reproducible
    with `rewrite-timestamp=true` and `SOURCE_DATE_EPOCH=1798023154`).
  - Non-root + entrypoint live smoke PASS on both arch (arm64 direct +
    detached initdb/psql/`pg_isready`/SIGINT stop; x86_64 under emulation);
    no host mounts, `--network none`, temp containers removed.
  - Container SBOMs (syft 1.58.0): 153 components each (148 `pkg:deb` OS
    packages, Debian 13.8 OS, 4 gosu Go modules), root `pgrust 0.4-beta`;
    pgrust binaries are not individually identified by syft (stripped Rust
    binaries; labels/BUILD_INFO cover identity) — see
    `sbom-validation.md` §13.
  - Fresh source SBOM at `f1f6ea6c2e`: 1,046 components, root
    `main_main 0.1.0`, SHA-256
    `909f50e74935b1a411dab65d6743da048824daf51d1c1a399e8c363173527a7a`;
    overlap with container SBOM `(name,version)` = 0.

Release procedure (W213 workflow wired, owner-gated; manual fallback until a
hosted run is recorded):

1. Ensure the release commit is clean and tagged. Preferred automated path:
   set repository variables `ENABLE_CONTAINER_RELEASE=true`,
   `CONTAINER_REGISTRY`, `CONTAINER_REPOSITORY`, `CONTAINER_SIGN_MODE`
   (`keyless`/`key`) and the registry + cosign secrets in the protected
   `release` environment, then push/dispatch the tag release. The
   `container-build` jobs consume the already-built Linux release tarballs
   and `source-sbom`, build reproducible OCI archives on the digest-pinned
   `postgres@sha256:5bf...` base, generate container SBOMs with pinned syft
   1.58.0, and `container-release` pushes per-arch tags, refuses to
   overwrite existing tags, signs/attests the immutable digest, verifies,
   and uploads `container-release-evidence` (report JSON with digest and
   SBOM SHA-256, logs, SBOMs, metadata). When disabled, the plan job records
   a skip notice and no container job runs. Manual fallback: package the
   already-built release tarball locally with
   `scripts/release/build_container_image.sh --tarball <tarball> --arch
   {arm64|x86_64}` (no in-image build, reproducible OCI archive/metadata) and
   push by hand only with owner approval. The root `Dockerfile` source-build
   path still needs `POSTGRES_BASE` digest pinning and a digest-pinned
   `RUST_IMAGE` (**TODO**).
2. Build multi-arch (`linux/amd64`, `linux/arm64`) with `docker buildx`
   (QEMU or native arm runners) and push by tag. Suggested tags:
   `malisper/pgrust:v<version>` (manifest list),
   `malisper/pgrust:v<version>-amd64`,
   `malisper/pgrust:v<version>-arm64`. Never move `latest` for a prerelease;
   GA promotion of `latest` is a separate decision.
3. Record the immutable digest(s) from `docker buildx imagetools inspect
   malisper/pgrust:v<version>` (or the push output) in the release notes,
   `CHANGELOG.md`/release record, and `MANIFEST.txt`. Consumers should pin
   production candidates by digest (`malisper/pgrust@sha256:...`); README
   already recommends pinning base images by digest.
4. Verify the image: `docker run --rm malisper/pgrust:v<version> postgres
   --version`, check `initdb --version`, start a container with
   `POSTGRES_PASSWORD`, connect with `psql`, and verify the entrypoint and
   `PGDATA` volume behavior (PostgreSQL 18 layout: `VOLUME
   /var/lib/postgresql`, default `PGDATA=/var/lib/postgresql/18/docker`).
   Record results.
5. **Still GA blocking after W213 code wiring:** configure the owner-approved
   registry + `CONTAINER_REGISTRY_USERNAME`/`CONTAINER_REGISTRY_TOKEN` and
   either keyless Sigstore permissions or `CONTAINER_COSIGN_PRIVATE_KEY_BASE64`/
   `CONTAINER_COSIGN_PUBLIC_KEY_BASE64` (optional
   `CONTAINER_COSIGN_PASSWORD`) in the protected `release` environment, run
   the tag workflow on hosted Actions (currently disabled), record the
   `container-release-evidence` report digest/SBOM/metadata in release notes
   /`MANIFEST.txt` (not attached automatically), decide on a combined
   multi-arch index (currently per-arch only), and complete
   `LICENSE`/`NOTICE`/source-offer label review per AGPL (see
   `docs/release/supply-chain.md`). No hosted container push/sign/verify has
   been executed or faked.

## 9. Release notes generation

- Source of truth: [`CHANGELOG.md`](../../CHANGELOG.md) (Keep a Changelog
  structure: Added, Changed, Deprecated, Removed, Fixed, Security, plus
  upgrade notes/known gaps for this project). Move `Unreleased` entries into
  the new version section at release time; never invent dates or versions.
- The release workflow currently runs `gh release create ... --generate-notes`
  to seed the **draft** with GitHub's commit/PR list. Before publishing,
  replace/augment that with curated notes:
  - summary from the CHANGELOG section for this version;
  - upgrade/compatibility notes (e.g., v0.3 columnar tables require
    dump/restore; supported server encodings; unsupported columnar
    `ON CONFLICT`/`MERGE`);
  - known gaps/waivers from `docs/production/verification-gaps.md` and the
    checklist (verification gaps, signing/SBOM status, glibc floor, missing
    tools);
  - artifact list with SHA-256 checksums, `BUILD_INFO.json` commit/target,
    and Docker image digest(s);
  - security advisories/fixes per `SECURITY.md` (W4);
  - verification instructions (checksum commands, smoke steps) and links to
    CI/nightly runs for the tagged commit.
- Do not publish auto-generated notes unedited: they omit known gaps and
  upgrade caveats that beta users need.
- Website/downloads `MANIFEST.txt` and release post links are updated as a
  follow-up to publishing the GitHub Release; keep them consistent with the
  attached `SHA256SUMS`/`BUILD_INFO.json`.

## 10. Publish procedure (summary)

1. Complete [`RELEASE_CHECKLIST.md`](../../RELEASE_CHECKLIST.md) and collect
   CI/nightly/gate evidence URLs for the commit.
2. Tag and push (or dispatch the workflow from the tag). Wait for preflight,
   supply-chain (including required source SBOM), all platform builds, smoke
   tests, `attest` (assembly + provenance), and the draft release.
3. Review the draft release assets: one tarball per platform, `.sha256`
   sidecar, `BUILD_INFO.json`, `pgrust-<version>-source.cdx.json`, aggregate
   `SHA256SUMS`, `MANIFEST.txt`; verify checksums locally (`sha256sum -c
   SHA256SUMS` / `shasum -a 256 -c SHA256SUMS`), verify SBOM SHA-256 against
   `SHA256SUMS`/`MANIFEST.txt`, confirm `dirty: false` and the expected
   commit in every `BUILD_INFO.json`, and verify provenance attestations with
   `gh attestation verify` (see §6).
4. Perform the full unpacked smoke test per target (at minimum Linux
   x86_64/aarch64 and macOS arm64 where available): `initdb`, start server
   with README runtime settings (`ulimit -s 65520`, `RUST_MIN_STACK=33554432`,
   `io_method=sync`, `max_stack_depth=60000`), connect with `psql`, check
   `select version()` and `postgres --version`, and confirm `bin/share`
   resolution.
5. Edit the draft notes (see §9), confirm prerelease flag is set for
   `-beta`/`-rc`, and publish.
6. Build/verify the Docker image and record digests (§8) if the release
   includes an image; update website downloads/manifest; announce.
7. Post-release: verify downloads/checksums from the public URL, watch
   issues/security reports, and ensure any follow-up fixes use a new version
   (never mutate the published release).

## 11. Rollback and yank policy

- **Tags and published artifacts are immutable.** Do not delete or re-point a
  published tag, and do not replace an asset under the same name. Any fix or
  rebuild gets a new pre-release/patch version (for example
  `v0.4.0-rc.2` or `v0.4.1`) so users can distinguish artifacts.
- **Bad but not security-critical release** (packaging bug, regression,
  wrong docs):
  1. Stop promotion (do not move `latest`/website "latest"; if a release was
     just published and is clearly unusable, mark the GitHub Release as a
     pre-release or clearly annotate it as superseded — do not silently
     rewrite its assets).
  2. Publish a fixed version with notes explaining the affected version and
     workaround.
  3. Update `CHANGELOG.md` with a "Yanked"/"Superseded" note for the bad
     version and keep the old artifacts available for reproducibility.
- **Security issue or compromised artifact/key:**
  1. Follow `SECURITY.md` (W4) coordinated-disclosure and severity
     handling; rotate any exposed signing/registry/notary credentials
     immediately; revoke compromised signatures/attestations.
  2. Remove affected downloads from primary channels (GitHub Release assets
     can be deleted only with explicit maintainer approval after preserving
     hashes/evidence; website downloads withdrawn), publish an advisory with
     affected versions, fixed version, and mitigations.
  3. Rebuild from a clean, audited commit with new keys if necessary and
     publish a new version; never reuse the compromised version/tag.
- **Docker:** tags are mutable pointers, digests are immutable. To yank an
  image, stop pointing tags at the bad digest, push a fixed digest under a
  new version tag, and document the retracted digest in the advisory/release
  notes. Keep `latest` on the last known-good digest (currently v0.3 per
  README) until a GA promotion.
- **User rollback guidance:** keep the previous unpacked tree (e.g.
  `/opt/pgrust` copy) and a verified backup; stop the server gracefully,
  restore the previous binary tree, and if an on-disk format changed restore
  the matching backup (see `docs/runbooks/operations.md` and
  `docs/runbooks/backup-restore-pitr.md`). v0.3 columnar data requires the
  documented dump/restore; do not downgrade in place without format guidance
  (W7 owns the format/upgrade policy).

## 12. Open items and ownership

| Item | Owner | Status |
| --- | --- | --- |
| Fix proof ledger; wire full release-gate proofs; regression/isolation runner; live crash-sim/fuzz; sanitizer lane | W1 | Open; beta waivers recorded, GA blocking |
| Security policy, threat model, hardening baseline, `deny.toml` | W4 | On `main`; merge prerequisite for release workflow supply-chain job |
| macOS Developer ID signing + notarization automation + Apple secrets | W12/release-eng | W166 added `scripts/release/sign_macos.sh` + `notarize_macos.sh` + `test_sign_macos.sh` (offline shims + real ad-hoc codesign test PASS) and wired them into `release.yml` (secrets-gated; absent secrets keep prerelease ad-hoc with warning and fail closed for non-prerelease/partial secrets). **Still blocking GA**: real Apple Developer ID cert/notary API key secrets, notarytool submission/acceptance, stapling decision (zip vs pkg/dmg), hosted run validation, and removing README Gatekeeper caveat |
| macOS arm64 local build/smoke | W166 | Local native dist build + packaged tarball smoke PASS on `46e2a10abc` (`pgrust-0.4-beta-macos-arm64.tar.gz` SHA-256 `c3f475c1cbcbae0ea824d0c2b3929217d9b1f494de35928f99b83ee3395179ca`, six Mach-O arm64, system dylibs only; linker ad-hoc, not notarized); evidence under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w166-macos/`. Hosted `macos-15` run pending |
| macOS arm64 W260-payload tarball live rebuild | W261 | Real full local rebuild from clean `32d7a0a702` on 2026-12-31 (406.52 s) + `build_release.sh` packaging of the W260 operator-payload layout + packaged `smoke_release_tarball.sh` PASS (`SMOKE_OK`, 1,012 checksums, payload/preflight defaults, live SQL/columnar, bounded `pg_waldump`); tarball 35,358,482 B SHA-256 `b21b44effc6c5dcead761f4ea8672defc6ae4dc374ffd8086edd36f33f8c8e94`, byte-identical rerun, `dirty: false`, 124 payload files, no official PG18 tools; packed preflight 22 PASS/2 WARN/0 FAIL. Evidence under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w261-macos-w260-tarball/`. **Limits:** local macOS arm64 only, linker ad-hoc/not notarized (Linux real rebuild/smoke covered by W262 below), no hosted run |
| Linux aarch64/x86_64 W260-payload tarball live rebuild | W262 | Real local Docker rebuild from clean `cacf4547c7` on 2026-12-31 in Debian 12 builders with `--network none` (`real` 552.84 s aarch64 native / 803.84 s x86_64 emulated, max `GLIBC_2.34`) + `build_release.sh` packaging + fresh source SBOM (`cargo-cyclonedx 0.5.10`) + `assemble_release_assets.sh`/`--verify-only` PASS + packaged `smoke_release_tarball.sh` PASS (`SMOKE_OK` in both `postgres` non-root `--network none` and root→`runuser` modes). Tarballs byte-identical on rerun (`dirty: false`): aarch64 36,739,563 B SHA-256 `24cb35ca7f46d4b63ef4684fa054bba3547f255689d256000da1ce0e0b19c131`; x86_64 39,590,690 B SHA-256 `4ceead49ded71b13d98e1a1081b95a981ab0e4fb36b4f0aa5cc74bb2f480048b`; 1,012 checksums each, 124 payload files each, 0 official PG18 tools; extracted preflight vs official PG18.7 `/usr/lib/postgresql/18/bin` PASS 22/2 WARN/0 FAIL (all 9 `tools.pg.*` PASS). Evidence under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w262-linux-w260-tarball/`. **Limits:** local Docker on arm64 host (x86_64 emulated), seeded target caches not cold, no upload/tag/release/hosted run |
| W260/W263/W264 payload tarball rebuild + standalone audit helper | W264 | Local rebuild from clean `755441d3c7` on 2027-01-01 with CoW-seeded W262/W261 target caches (not cold): macOS arm64 **35,361,001 B** SHA-256 `9630049794d1bfc094eab7e15ee452b9bf9f04f8ccfecbdd762d79611b48668d` (`real 710.22 s`); Linux aarch64 **36,740,222 B** SHA-256 `46c968b9873dfc7a6fb9e48febe4d5498c7d91b52bb01482d142bac5e8dc2ac0` (`real 758.20 s`); Linux x86_64 **39,596,524 B** SHA-256 `272aae36809d89626528de43dcdb24b95c01f229ac1086dd0532084cee344788` (`real 1171.72 s` emulated); all byte-identical reruns `dirty: false`, 1,056 members, 1,012 checksums, 124 payload files, max `GLIBC_2.34`, no official PG18 tools; fresh source SBOM (1,942,179 B SHA-256 `fc9c00e80da8a1a9de689de2742014305e8ab9dd4b78fc05bda8a7d1d469d95e`), `assemble_release_assets.sh`/`--verify-only`/`SHA256SUMS` PASS, packaged smoke `SMOKE_OK` all three, preflight 22 PASS/2 WARN/0 FAIL all three; new `scripts/release/check_packaged_payload.sh` audit helper (+ `test_check_packaged_payload.sh` 6/0, `test_build_release.sh` 94/0): Linux full audit aarch64 41/0, x86_64 41/0, macOS static 12/0. Evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w264-rebuild-payload/`. **Limits:** local host/Docker (x86_64 emulated), seeded caches, ad-hoc macOS signature, no upload/tag/release/hosted/signing/provenance; official PG18 tools, `docs/production/`, repo-only trees unpackaged |
| SBOM (CycloneDX via pinned cargo-cyclonedx/syft) + attachment | W12/release-eng | W93 wired required source SBOM (`source-sbom`), deterministic `assemble_release_assets.sh`, SBOM in `SHA256SUMS`/`MANIFEST.txt`, and draft-release attachment (locally validated only; hosted draft run pending). W168 added local container-image SBOM generation/validation (`scripts/release/generate_container_sbom.sh`, syft 1.58.0; 153 components/148 OS packages per arch) from locally built OCI archives, with per-run syft timestamp caveat and pgrust binary non-identification documented. Hosted SBOM upload/attachment, all-features SBOM, and registry-image SBOM remain TODO, blocking GA |
| SLSA-style provenance / Sigstore attestations | W12/release-eng | W93 wired least-privilege `attest` job (pinned `actions/attest-build-provenance`, exact 12 subjects) + fail-closed `gh attestation verify` in `release` job (locally validated only; hosted draft verification pending). W209 pinned all workflow actions to full SHAs; W213 wired owner-gated container cosign sign/attest/verify + SBOM report in `release.yml` (scripts W207; offline tests only). Still blocking GA: actual owner registry/credentials and hosted container push/sign/verify run evidence, combined multi-arch index/attachment to draft release |
| Pinned `cargo-audit` gate and scheduled online audit workflow | W12/W4/W54 | Online baseline green (W47/W52); W162 locally reran pinned cargo-deny 0.22.3 + cargo-audit 0.23.0 on current 1,161-package lockfile, green (0 findings); fail-closed workflow config wired (W54); GitHub Actions run evidence pending |
| Docker multi-arch build/publish workflow, digest recording, container SBOM/provenance | W12/release-eng | W168 added local prebuilt-tarball packager + Dockerfile + entrypoint wrapper + smoke + SBOM scripts; local Linux aarch64 and x86_64 (emulated) OCI builds are byte-reproducible, non-root/entrypoint live smoke and container SBOM validation PASS on base commit `f1f6ea6c2e`, evidence under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/`. W213 wired owner-gated per-arch container build/SBOM/push/sign/verify into `release.yml` (`container-release-plan`/`container-build`/`container-release`) + `supply-chain.yml` `action-pins`, offline-tested with `test_release_container_workflow.py` (54 assertions) and `test_container_signing.sh` (29 cases); evidence `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w213-release-container-signing/`. **Still blocking GA**: owner-approved registry + secrets, hosted workflow run/push/sign evidence, combined multi-arch index + digest/SBOM attachment to draft release/MANIFEST, base-image policy/AGPL review |
| PGO/tuned/universal/x86_64-macOS artifacts and missing PGO builder scripts | W11/W12 | Gap vs README v0.4-beta claims |
| Resolve glibc 2.34 vs GLIBC_2.38 discrepancy; pin build container/toolchain digests | W12/release-eng | W60 workflow now builds Linux in digest-pinned Debian 12 `rust@sha256:a339861...` container with Rust 1.96.0 and fail-closed `<= GLIBC_2.34` check; W157/W160 local aarch64/x86_64 dry-runs PASS (all six max `GLIBC_2.34`), hosted run remains |
| Full unpacked initdb/start/psql smoke in release workflow | W12/release-eng | W60 added live SQL/columnar smoke to both workflow build jobs; local simulation PASS against W57 aarch64 release tarball; W137 added shared `scripts/release/smoke_release_tarball.sh` and dry-run workflow; hosted execution pending |
| Hosted release dry-run workflow execution (`release-dry-run.yml`) | W137/release-eng | Workflow configured + locally validated only (actionlint, extracted bash -n, shellcheck, offline/fixture packaging+assembly); W157/W160 ran local Linux aarch64/x86_64 equivalents (dist build/package/SBOM/assemble/smoke PASS on `43a5936828eb`/`f781be701d`, evidence outside repo); first hosted dry-run run/evidence pending — does not replace tag-triggered release.yml |
| Repository tag protection, protected `release` environment, action SHA pinning | Maintainers | TODO |

## W207: container signing, SBOM attestation, and action-pin audit hooks

`scripts/release/sign_container_image.sh` / `verify_container_image_signature.sh`
provide digest-pinned cosign sign + CycloneDX SBOM attestation + verification
(key or keyless identity/issuer modes, `--check`/`--dry-run`, no registry
mutation, no key material printed); `scripts/release/check_action_pins.sh`
audits workflow `uses:` references for full commit-SHA/digest pinning
(report-only by default, `--strict` gate); `scripts/release/test_container_signing.sh`
runs 28 offline stub tests. `.github/dependabot.yml` enables weekly grouped
Cargo/Actions update PRs, and `SUPPORT.md` +
`docs/release/support-policy.md` record the beta/no-LTS support lifecycle;
see [`container-signing.md`](container-signing.md). Remaining: real registry
publish + cosign signing execution requires registry/owner credentials
(W213 wired the owner-gated workflow path; hosted execution still pending);
action SHA pinning was completed by W209; hosted Dependabot/Actions runs are
owner-gated.

## W209: workflow action SHA pinning + strict supply-chain gate

All 155 `uses:` references in `.github/workflows/*.yml` are pinned to full
40-hex commit SHAs with readable tag comments (actions/checkout,
upload/download-artifact, cache, dtolnay/rust-toolchain, Swatinem/rust-cache);
`scripts/release/check_action_pins.sh --strict --check` now runs in
`scripts/ci/verify-all.sh --lane script-lint` and fails on any unpinned
reference. `.github/dependabot.yml` updates Cargo and GitHub Actions pins
weekly. Hosted workflow execution still depends on the owner restoring
Actions (currently HTTP 422 on the fork).

## W213: owner-gated release container path + hosted action-pin check

W213 wired the W168 prebuilt-tarball container packager/SBOM generator and
W207 cosign sign/verify hooks into `.github/workflows/release.yml` as three
owner-gated jobs:

- `container-release-plan` (needs `preflight`): evaluates
  `vars.ENABLE_CONTAINER_RELEASE == 'true'`. Disabled/unset skips the
  container path with a notice and no heavy build; enabled fails closed if
  required repo variables (`CONTAINER_REGISTRY`, `CONTAINER_REPOSITORY`,
  `CONTAINER_SIGN_MODE`), registry secrets
  (`CONTAINER_REGISTRY_USERNAME`, `CONTAINER_REGISTRY_TOKEN`), key-mode
  cosign secrets (`CONTAINER_COSIGN_PRIVATE_KEY_BASE64`,
  `CONTAINER_COSIGN_PUBLIC_KEY_BASE64`), or runner tools (`docker`/buildx,
  `python3`, `base64`, `curl`, `sha256sum`) are missing/invalid.
- `container-build` (`needs: preflight, supply-chain, build-linux,
  container-release-plan`; gated by `vars.ENABLE_CONTAINER_RELEASE == 'true'`
  and plan output; Linux x86_64 + aarch64 matrix): downloads validated
  release tarballs + `source-sbom`, builds reproducible OCI archives with
  `build_container_image.sh` using digest-pinned
  `postgres@sha256:5bf055c7...`, generates/validates container CycloneDX
  SBOMs with `generate_container_sbom.sh` (digest-pinned syft 1.58.0), and
  uploads `container-image-<platform>` artifacts (no secrets/push/signing).
- `container-release` (`needs: preflight, container-release-plan,
  container-build`; gated the same way; `contents: read`, `id-token: write`,
  `packages: write` only): installs checksum-verified pinned cosign 2.4.1,
  logs in with `--password-stdin`, refuses existing destination tags
  (immutable tags), pushes per-arch `v<version>-amd64` / `v<version>-arm64`
  images, resolves immutable `registry/repo@sha256:...` digests, signs +
  attests the container SBOM with `sign_container_image.sh` (keyless GitHub
  OIDC or base64 key secrets decoded to `0600` temp files removed on exit;
  never echoed/argv), verifies with `verify_container_image_signature.sh`,
  and uploads `container-release-evidence` (report JSON with digests/SBOM
  SHA-256/metadata, SBOMs, logs) plus step summary. Never pushes `latest`;
  no combined multi-arch index; does not auto-attach to the draft release.

`.github/workflows/supply-chain.yml` adds an offline `action-pins` job
running `scripts/release/check_action_pins.sh --strict --check` (no secrets;
SHA-pinned checkout; log artifact + summary). All 164 workflow `uses:`
references remain full-SHA/digest pinned.

Offline tests: `scripts/release/test_release_container_workflow.py` (54
static/YAML/actionlint/pin assertions) invoked by
`scripts/release/test_container_signing.sh` (29 cases), so existing
`verify-all.sh --lane script-dry-runs` wiring covers it; local validation
also ran YAML parse, actionlint, shellcheck/bash -n, `doc-paths`,
`script-lint`, and `security-ratchet`. **Hosted execution not run**: no
registry push, cosign signature/attestation, container SBOM upload from CI,
or hosted `supply-chain.yml` run exists; owner must configure the protected
`release` environment variables/secrets, approve the registry, and enable
GitHub Actions (currently HTTP 422 on the fork). Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w213-release-container-signing/`.
