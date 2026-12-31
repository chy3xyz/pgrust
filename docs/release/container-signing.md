# Container image signing, SBOM attestation, and action pin policy

Status: W207 code hooks, W213 owner-gated release-workflow integration, and
offline tests. Hosted registry publish, cosign signing/verification, and the
hosted supply-chain action-pin job remain owner/credential-gated (GitHub
Actions is disabled on the fork; no registry credentials or cosign keys have
been configured). **No real container image has been pushed, signed, or
verified, and no hosted container workflow run exists.** This document does
not claim a signed/published container image exists.

## Scripts

- `scripts/release/build_container_image.sh` — W168 local packager for an
  already-built Linux release tarball. Validates tarball sidecar/internal
  checksums (including W260 operator-payload files when present),
  `BUILD_INFO.json`, six-binary ELF architecture and share tree, then builds a
  non-root (`USER postgres`) image from digest-pinned
  `postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`
  and writes a reproducible OCI archive (`rewrite-timestamp=true`) + metadata
  JSON. It never pushes, signs, or attests. W260 operator payload dirs
  (`scripts/ops/`, `deploy/`, `docs/runbooks/`) stay in the release tarball
  and are not copied into the runtime image.
- `scripts/release/generate_container_sbom.sh` — scans an OCI/docker-save
  archive with digest-pinned `anchore/syft@sha256:1be4f32a53fdf0e20751603b88a26853044648089a017cc5cad7f5778a9fda03`
  (syft 1.58.0), validates the CycloneDX SBOM (root `pgrust <version>`, OS
  package coverage, syft version), and optionally compares against the source
  SBOM. No registry push/pull of the subject image, no signing.
- `scripts/release/sign_container_image.sh` — signs a **digest-pinned** image
  reference (`repo@sha256:<64 hex>`; tags are refused) with `cosign sign`
  and attests a validated CycloneDX JSON SBOM with `cosign attest --type
  cyclonedx`. Modes:
  - `--mode key --key FILE` (private key path; contents are never printed or
    passed via argv; only the path is given to cosign);
  - `--mode keyless` (ambient OIDC/Fulcio/Rekor through cosign; no key).
  Supports `--annotation KEY=VALUE` (newlines and secret-like values
  refused), `--no-tlog`, `--expected-version`, `--check`, and `--dry-run`.
  It never pushes, pulls, tags, or builds images.
- `scripts/release/verify_container_image_signature.sh` — verifies a
  digest-pinned image with `cosign verify`, and optionally
  `cosign verify-attestation --type cyclonedx` against an SBOM. Key mode
  requires a public key file; keyless mode requires
  `--certificate-identity` (or regexp) and `--certificate-oidc-issuer`.
  `--check`/`--dry-run` plan without invoking cosign.
- `scripts/release/check_action_pins.sh` — audits `uses:` references in
  `.github/workflows/`; pinned means `owner/repo@<40-hex SHA>` or
  `docker://...@sha256:<64 hex>`. Local `./` actions are allowed. Default is
  report-only; `--strict` exits 1 on any unpinned reference; `--json` emits a
  machine-readable report.
- `scripts/release/test_container_signing.sh` — offline stub-based tests
  (29 cases, including the W213 workflow-wiring test below) covering
  argument/SBOM/key validation, redaction, sign/attest and verify command
  order, failure propagation, keyless rules, and action pin fixtures.
- `scripts/release/test_release_container_workflow.py` — W213 offline YAML/
  static validation of `release.yml`, `supply-chain.yml`, and
  `release-dry-run.yml` (54 assertions): container job/needs/matrix/gates,
  variable and secret names, digest-pinned base/syft/cosign install,
  push/sign/verify/report calls, no `--password` argv or echo of secret
  values, action-pin strict pass, and dry-run isolation. It is invoked by
  `test_container_signing.sh` (already wired into
  `scripts/ci/verify-all.sh --lane script-dry-runs`) so no `verify-all.sh`
  edit is required; it can also be run directly with
  `python3 scripts/release/test_release_container_workflow.py`.

## Release workflow container path (W213)

`release.yml` keeps tarball build/attest/release flow unchanged and adds
three jobs (tag `v*` push or tag-ref `workflow_dispatch` only):

1. **`container-release-plan`** (`needs: preflight`) — always evaluates the
   owner gate and writes `enabled`, `registry`, `repository`, `sign_mode`
   outputs. When `vars.ENABLE_CONTAINER_RELEASE` is unset/`false`, it records
   a step-summary skip notice and the container jobs do not run (no heavy
   duplicate build on ordinary tags/prereleases). If
   `vars.ENABLE_CONTAINER_RELEASE=true`, it fails closed unless all required
   repository variables, registry secrets, mode-specific cosign key secrets
   (base64-decodable), and runner tools (`docker` + buildx daemon,
   `python3`, `base64`, `curl`, `sha256sum`) are present. Errors name the
   missing variable/secret/tool but never print values.
2. **`container-build`** (`needs: preflight, supply-chain, build-linux,
   container-release-plan`; job `if` requires both
   `vars.ENABLE_CONTAINER_RELEASE == 'true'` and plan
   `outputs.enabled == 'true'`; matrix `linux-x86_64` on `ubuntu-24.04`
   (amd64) and `linux-aarch64` on `ubuntu-24.04-arm` (arm64)) — downloads
   the already-built/validated `release-<platform>` tarball artifacts and
   `source-sbom`, rechecks the tarball sidecar, runs
   `scripts/release/build_container_image.sh` with the digest-pinned
   `postgres@sha256:5bf055c7...` base (reproducible OCI archive), runs
   `scripts/release/generate_container_sbom.sh` with the digest-pinned
   syft 1.58.0 image and source-SBOM comparison, and uploads
   `container-image-<platform>` (`pgrust-<version>-<platform>-image.oci.tar`,
   `...-container.cdx.json`, `...-image-metadata.json`). This job has no
   secrets, no registry login/push, and no signing calls.
3. **`container-release`** (`needs: preflight, container-release-plan,
   container-build`; same variable+output job gate; permissions `contents:
   read`, `id-token: write` for keyless cosign, `packages: write` for an
   owner-approved GHCR destination; no `contents: write`/`attestations:
   write`) — installs pinned cosign 2.4.1 from GitHub releases with a
   hardcoded SHA-256 check (`8b24b946...89249b` linux-amd64) and a version
   check; re-checks the explicit enable switch and required secrets; writes
   base64-decoded cosign keys only to `0600` files in a temporary directory
   removed by `trap cleanup EXIT` (password via `COSIGN_PASSWORD` env, never
   argv/echo); logs in with `--password-stdin`; uses `docker manifest inspect`
   to refuse any existing destination tag (immutable tags); loads each OCI
   archive, checks platform, tags and pushes per-arch tags
   `v<version>-amd64` / `v<version>-arm64` (never `latest`, no combined
   multi-arch index), parses the reported `sha256:` digest and cross-checks
   `RepoDigests`, signs + attests the SBOM on the immutable
   `registry/repo@sha256:...` reference via `sign_container_image.sh`, verifies
   with `verify_container_image_signature.sh` (keyless identity
   `https://github.com/OWNER/REPO/.github/workflows/release.yml@refs/tags/v<version>`
   + issuer `https://token.actions.githubusercontent.com`; key mode uses the
   temp public key), and uploads `container-release-evidence` with
   `container-release-report.json` (digest, digest-ref, source tarball/OCI/
   SBOM/metadata SHA-256s, base image, sign mode, signed/attested/verified
   flags), sign/verify logs, copied SBOMs/metadata, plus the step summary.

### Required repository variables and secrets

| Name | Kind | Required when | Notes |
| --- | --- | --- | --- |
| `ENABLE_CONTAINER_RELEASE` | var | always | Must be exactly `true` to enable; unset/`false` skips container jobs; other values fail closed |
| `CONTAINER_REGISTRY` | var | enabled | Owner-approved registry host[:port], e.g. `ghcr.io`; no scheme/path |
| `CONTAINER_REPOSITORY` | var | enabled | Lowercase repository path without tag/digest, e.g. `owner/pgrust` |
| `CONTAINER_SIGN_MODE` | var | enabled | `keyless` (GitHub OIDC/Fulcio/Rekor, requires `id-token: write`) or `key` |
| `CONTAINER_REGISTRY_USERNAME` | secret | enabled | Registry login username (both modes) |
| `CONTAINER_REGISTRY_TOKEN` | secret | enabled | Registry push/login token; passed to `docker login` via stdin only |
| `CONTAINER_COSIGN_PRIVATE_KEY_BASE64` | secret | `key` mode | Base64 cosign private key; decoded to `0600` temp file, never printed |
| `CONTAINER_COSIGN_PUBLIC_KEY_BASE64` | secret | `key` mode | Base64 cosign public key for verification |
| `CONTAINER_COSIGN_PASSWORD` | secret | `key` mode (optional) | Cosign key password exported as `COSIGN_PASSWORD` env, never argv/echo |

No secret value is printed or placed in a command-line argument; the plan
job only validates presence/base64 decodability and names missing entries.

### Fail-closed and skip behavior

- Gate disabled (`ENABLE_CONTAINER_RELEASE` unset/`false`): plan succeeds,
  records "container release skipped", build/publish jobs are skipped. No
  image build/SBOM/sign/verify occurs.
- Gate enabled but variables/secrets/tools missing/invalid: plan fails
  closed before builds; build/publish jobs are skipped because the plan
  failed.
- Gate enabled and all config present: build matrix runs; publish job
  re-validates the gate/secrets, cosign checksum/version, image metadata,
  platform, digest, tag immutability, sign/attest, and verification, failing
  closed on any error and logging out/removing temp key files in cleanup.
- The workflow records **actual** push/sign/verify results only in the
  generated `container-release-evidence` artifact/report; absent a hosted
  run with owner credentials, no such evidence exists.

## Standard flow (once registry credentials/owner approval exist)

```bash
# 1. Build reproducible OCI archive and container SBOM from a validated tarball
scripts/release/build_container_image.sh --tarball TARBALL --arch arm64 \
  --output-oci image.oci --metadata-out image.json
scripts/release/generate_container_sbom.sh --archive image.oci --archive-format oci \
  --version VERSION --output pgrust-container.cdx.json
# 2. Load/push to the owner-approved registry, then resolve the immutable digest
#    (digest-pinned reference only; never sign or deploy a mutable tag)
#    The W213 workflow does this via docker load/tag/push with immutable-tag refusal.
# 3. Sign + attest SBOM (keyless in CI with id-token, or key mode with secret file)
scripts/release/sign_container_image.sh \
  --image registry.example/pgrust@sha256:... \
  --sbom pgrust-container.cdx.json --mode keyless --expected-version 2.4.1
# 4. Verify before deploying / before promoting a release
scripts/release/verify_container_image_signature.sh \
  --image registry.example/pgrust@sha256:... \
  --mode keyless \
  --certificate-identity "https://github.com/OWNER/REPO/.github/workflows/release.yml@refs/tags/vX.Y.Z" \
  --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
  --sbom pgrust-container.cdx.json
```

Pin the cosign binary/version (`--expected-version`, e.g. 2.4.1) and registry
credentials in the protected `release` environment; never place key material
or registry tokens in repository files, logs, or argv. Source SBOMs/provenance
for release tarballs are handled separately by `generate_sbom.sh`,
`actions/attest-build-provenance`, and `gh attestation verify` in
`.github/workflows/release.yml`.

## Supply-chain action-pin check

`.github/workflows/supply-chain.yml` now has an offline `action-pins` job
(weekly/manual workflow, `contents: read`, no secrets) that checks out the
repo with the SHA-pinned `actions/checkout` and runs `bash
scripts/release/check_action_pins.sh --strict --check`; it uploads a log
artifact and writes a step summary. All 164 workflow `uses:` references across
`.github/workflows/*.yml` are pinned to full 40-hex commit SHAs (or digest/
local refs), enforced locally in `scripts/ci/verify-all.sh --lane
script-lint` and by the W213 workflow test. Hosted execution of the new job
is pending owner restoration of GitHub Actions.

## Dependency update automation

`.github/dependabot.yml` configures weekly Cargo and GitHub Actions update PRs
(grouped, limited). Enable Dependabot in the repository settings alongside
the owner-side Actions restoration; CI must still run the pinned
`cargo-deny`/`cargo-audit` supply-chain job and `action-pins` after dependency
updates.

## Honest remaining gaps

- No real registry push, published digest, cosign signature, or CycloneDX
  container SBOM attestation exists yet; the W213 workflow path is locally
  validated offline only (YAML parse, actionlint, workflow static test,
  stub-based signing/verification tests). Hosted `container-release-plan` /
  `container-build` / `container-release` execution requires owner-set
  variables/secrets, registry approval, and GitHub Actions being enabled on
  the repository (currently HTTP 422 on the fork).
- No combined multi-arch manifest index/tag is created; only per-arch
  `v<version>-amd64` / `v<version>-arm64` images are pushed and signed. The
  container digest/report is not automatically attached to the draft GitHub
  Release or written into its `MANIFEST.txt` yet; operators must record the
  `container-release-evidence` report (see `docs/release/process.md` §8).
- Cosign private/public key generation/custody (key mode) or owner approval
  for keyless Sigstore/Fulcio/Rekor plus registry namespace/AGPL source-offer
  review remain owner/external blockers. The root `Dockerfile` source-build
  path (`RUST_IMAGE` still tag-pinned) is not part of the W213 release path.
- External security audit, macOS Developer ID credentials, and a support SLA
  remain owner/external blockers.
