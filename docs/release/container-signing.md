# Container image signing, SBOM attestation, and action pin policy

Status: W207 code hooks and offline tests; hosted registry publish and
keyless Fulcio/Rekor runs remain owner/credential-gated (GitHub Actions is
disabled on the fork). This document does not claim a signed/published
container image exists.

## Scripts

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
  machine-readable report. This is intended to become a strict CI gate once
  workflow action tags are pinned to commit SHAs.
- `scripts/release/test_container_signing.sh` — offline stub-based tests
  (28 cases) covering argument/SBOM/key validation, redaction, sign/attest
  and verify command order, failure propagation, keyless rules, and action
  pin fixtures.

## Standard flow (once registry credentials/owner approval exist)

```bash
# 1. Build reproducible OCI/docker archive and SBOM locally or in release job
scripts/release/build_container_image.sh --tarball TARBALL --arch arm64 \
  --output-oci image.oci --metadata-out image.json
scripts/release/generate_container_sbom.sh --archive image.oci --archive-format oci \
  --version VERSION --output pgrust-container.cdx.json
# 2. Load/push to an approved registry, then resolve the immutable digest
#    (digest-pinned reference only; never sign a mutable tag)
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
credentials in the release environment; never place key material or registry
tokens in repository files, logs, or argv. Source SBOMs/provenance for
release tarballs are handled separately by `generate_sbom.sh`,
`actions/attest-build-provenance`, and `gh attestation verify` in
`.github/workflows/release.yml`.

## Dependency update automation

`.github/dependabot.yml` configures weekly Cargo and GitHub Actions update PRs
(grouped, limited). Enable Dependabot in the repository settings alongside
the owner-side Actions restoration; CI must still run the pinned
`cargo-deny`/`cargo-audit` supply-chain job after dependency updates.

## Honest remaining gaps

- No real registry push/signature exists yet; `release.yml` container
  publish + cosign jobs still require registry/owner decisions and secrets.
- W209 pins all `.github/workflows/` `uses:` references to full 40-hex commit
  SHAs (155 pinned / 0 unpinned; actions + `dtolnay/rust-toolchain` +
  `Swatinem/rust-cache`) and enforces `scripts/release/check_action_pins.sh
  --strict --check` in `scripts/ci/verify-all.sh --lane script-lint`; Dependabot
  keeps pins updated.
- External security audit, macOS Developer ID credentials, and a support SLA
  remain owner/external blockers.
