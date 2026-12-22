# Release Checklist

Operator checklist for tagging and publishing a pgrust release. See
[`docs/release/process.md`](docs/release/process.md) for the full runbook and
[`docs/release/supply-chain.md`](docs/release/supply-chain.md) for audit,
SBOM, provenance, signing, and AGPL requirements. Do not publish a release
with unchecked GA blockers; prerelease/beta waivers must be recorded in the
release notes and checklist record.

## 1. Prepare the release commit

- [ ] Release branch/commit chosen (`main`, or `release/vX.Y`); working tree
      clean; no unmerged release-critical fixes.
- [ ] Version bumped in
      `crates/backend/utils/misc/guc_tables/src/consts.rs` (`PGRUST_VERSION`)
      and any tests/README claims that pin it. Tag will be `v<version>`
      (artifact filenames use `<version>` without `v`).
- [ ] `CHANGELOG.md` updated: move `Unreleased` items into the new version
      section; leave dates TBD only if unknown; include upgrade/compatibility
      notes (e.g. v0.3 columnar dump/restore) and known gaps/waivers.
- [ ] README/install claims reviewed for this release (artifact names,
      platforms, glibc/macOS runtime claims, Docker tags/latest pointer).
- [ ] W4 files present on the release branch: `SECURITY.md`, `deny.toml`,
      `docs/security/` (merge prerequisite for the release workflow's
      `cargo-deny` job).
- [ ] `LICENSE`, `NOTICE`, `ACKNOWLEDGEMENTS.md`, `README.md`, `CHANGELOG.md`
      current and staged into the tarball by `scripts/release/build_release.sh`.
- [ ] Release notes draft prepared from `CHANGELOG.md`; security advisories
      coordinated per `SECURITY.md` (no premature disclosure).

## 2. Pre-release gates (exact commit)

- [ ] CI (`.github/workflows/ci.yml`) green on the commit: `xtask` checks,
      `check-fast`, `lint-fast`, `check-dev`, 8-crate core test subset.
- [ ] Nightly (`.github/workflows/nightly.yml`) green or documented waivers
      for known gaps; collect run URLs for the release record:
  - [ ] `proofs-manifest` lint green.
  - [ ] `workspace-hygiene` and `workspace-tests` green.
  - [ ] `crash-simulator` offline lane green (live modes: waiver/blocker).
  - [ ] `fuzzgen` offline tests + `sitediff smoke --dry-run` green (live
        modes: waiver/blocker).
  - [ ] `proofs-smoke` (Kani 0.67.0) green; record status of
        `proofs/check-ledger-completeness.py` (known failing at baseline:
        211 duplicate oids, 44 unexplained) and full `proofs/run-suite.sh`
        release-gate tier (not wired) — **GA blocking**, beta waiver only.
  - [ ] `isolation-overlay` known GAP (exit 78, no runner) recorded —
        **GA blocking**, beta waiver only.
- [ ] Supply-chain audit: release workflow `supply-chain` job green with
      both pinned **fail-closed** gates: `cargo deny check advisories bans
      licenses sources` (cargo-deny `0.22.3`) and `cargo audit` (cargo-audit
      `0.23.0`, RustSec DB); triage findings/exceptions with reasons and
      expiry. Record tool versions/output and the run URL. Also run the
      weekly/manual `.github/workflows/supply-chain.yml` workflow against the
      release commit/branch (or record its latest scheduled run); these
      workflows are wired in config but have not yet been executed on GitHub
      Actions — do not claim run evidence until a real run passes.
      **TODO/GA blocking:** validated SBOM attachment and signed
      provenance/attestations (record prerelease waiver if not implemented).
      The optional `vars.ENABLE_SBOM` experimental CycloneDX step is
      non-blocking and produces only a workflow artifact (not attached to the
      release); do not count it as the GA SBOM gate.
- [ ] GA-only gates confirmed before a non-prerelease tag: full release-gate
      proofs, live crash/fuzz drills, broader tests/sanitizers, macOS
      Developer ID signing + notarization, SBOM + provenance attached,
      Docker image publish/digest recording, glibc floor claim verified with
      `objdump -T` against the documented floor (workflow now checks
      `<= GLIBC_2.34` in the Debian 12 container; confirm on x86_64),
      AGPL/license review.

## 3. Tag and trigger the release workflow

- [ ] Create annotated tag on the release commit:
      `git tag -a v<version> -m "pgrust <version>"` (use `git tag -s` once
      release signing keys/custody exist).
- [ ] Push tag: `git push origin v<version>` (triggers
      `.github/workflows/release.yml`), or run `workflow_dispatch` from the
      tag ref (select the tag in "Use workflow from"; preflight rejects a
      branch ref or tag/HEAD mismatch).
- [ ] Preflight passed: clean checkout, valid tag/version, metadata outputs,
      `scripts/release/build_release.sh --help`, proofs manifest lint.
- [ ] Supply-chain job passed with cargo-deny 0.22.3 and cargo-audit 0.23.0
      both green (or recorded waiver for prerelease; GA requires both).
- [ ] All matrix builds passed and packaged:
  - [ ] `linux-x86_64` (`x86_64-unknown-linux-gnu`)
  - [ ] `linux-aarch64` (`aarch64-unknown-linux-gnu`)
  - [ ] `macos-arm64` (`aarch64-apple-darwin`)
- [ ] Build logs show `cargo build --profile dist --locked --target <triple>
      -p main_main -p initdb -p psql --features main_main/full` and
      `PGRUST_BUILD_ID=<short commit>`.
- [ ] Linux jobs built inside the digest-pinned Debian 12 container
      (`rust@sha256:a339861...`, exact `rustc 1.96.0`) and the workflow's
      `GLIBC_<=2.34` symbol check passed; macOS job ran on `macos-15`.
- [ ] Each build job's unpacked tarball smoke passed (sidecar/internal
      checksums, `--version`, disposable `initdb`/server/`psql`
      `SELECT version()` + SQL/columnar, clean shutdown).
- [ ] Draft GitHub Release created with tarballs, `.sha256` sidecars,
      `BUILD_INFO.json`, aggregate `SHA256SUMS`, and `MANIFEST.txt`; verify
      `prerelease` flag is set for `-beta`/`-rc` versions.

## 4. Verify artifacts before publishing

Note: the release workflow (W60) now runs the live unpacked smoke in each
build job; still independently verify the downloaded draft assets below.

- [ ] Download all assets from the draft into a scratch directory; verify
      aggregate checksums:
      `sha256sum -c SHA256SUMS` (Linux) / `shasum -a 256 -c SHA256SUMS`
      (macOS).
- [ ] For each tarball: verify `.sha256` sidecar, extract, and verify
      in-tarball `sha256sum -c SHA256SUMS`.
- [ ] Inspect `BUILD_INFO.json` in each tarball: expected version/tag,
      commit, target triple, platform, `profile: "dist"`,
      `features: "main_main/full"`, `dirty: false`, rustc/cargo versions,
      `source_date_epoch`.
- [ ] Inspect tarball layout: top-level
      `pgrust-<version>-<platform>/` with `README.md`, `LICENSE`, `NOTICE`,
      `ACKNOWLEDGEMENTS.md`, `CHANGELOG.md`, `BUILD_INFO.json`,
      `SHA256SUMS`, `bin/{postgres,initdb,psql}`, and `bin/share/`
      (`postgres.bki`, `timezone/`, `extension/`).
- [ ] Smoke test each unpacked target:
  - [ ] `bin/postgres --version`, `bin/initdb --version`,
        `bin/psql --version`.
  - [ ] `bin/initdb -D <tmp>/data --no-locale --encoding UTF8 -U postgres`.
  - [ ] Start server with runtime baseline:
        `ulimit -s 65520`, `RUST_MIN_STACK=33554432`,
        `bin/postgres -D <tmp>/data -k <tmp> -p <port> -c listen_addresses=
        -c io_method=sync -c max_stack_depth=60000`; verify startup finds
        `bin/share` (or set `PGRUST_PGSHAREDIR=<root>/bin/share`).
  - [ ] Connect with `bin/psql -h <tmp> -p <port> -U postgres -c
        "select version()"`; confirm `PostgreSQL 18.6 (pgrust <version>,
        build <short commit>)` and `select 1`; stop with `kill -INT`.
- [ ] Linux runtime floor: test on oldest supported distro or inspect
      `objdump -T bin/postgres | grep GLIBC_`; confirm it matches README's
      glibc claim (`<= GLIBC_2.34`, matching the workflow's fail-closed
      check). The discrepancy with the old Ubuntu-24.04 runner builds
      (`GLIBC_2.38`) is addressed by the pinned Debian 12 container; x86_64
      still needs validation evidence before GA.
- [ ] macOS: check `codesign -dv --verbose=4`/`spctl` status; for beta,
      confirm release notes document ad-hoc signing + Gatekeeper quarantine
      workaround; for GA, confirm Developer ID signing + notarization passed
      and `stapler validate`/`spctl -a -vv` where applicable.
- [ ] SBOM/provenance: for GA, verify attached SBOM is valid and provenance
      verifies (`gh attestation verify` / documented Sigstore command); for
      beta, record TODO waiver if absent. Never accept placeholder/fake
      artifacts.
- [ ] Docker (if publishing an image): build from the tagged checkout with
      `scripts/build-image.sh` / pinned buildx, verify multi-arch tags,
      record immutable digest(s) from `docker buildx imagetools inspect`,
      smoke-test `postgres --version` and a `POSTGRES_PASSWORD` container
      start, verify the PG18 data layout (`PGDATA=/var/lib/postgresql/18/docker`,
      `VOLUME /var/lib/postgresql`; mount `/var/lib/postgresql`), and confirm
      `latest` was not moved for a prerelease.

## 5. Publish and follow up

- [ ] Replace/augment auto-generated draft notes with curated notes from
      `CHANGELOG.md`: summary, upgrade notes, known gaps/waivers, artifact
      checksums, Docker digest(s), security advisories (if any), verification
      commands, and CI/nightly run links.
- [ ] Publish the GitHub Release (keep prerelease flag for `-beta`/`-rc`).
- [ ] Update website downloads (`pgrust.com/downloads/v<version>/`) and
      `MANIFEST.txt` if applicable; confirm `.sha256` sidecars match release
      assets.
- [ ] Record Docker digest(s)/SBOM/provenance references in release notes.
- [ ] Post-release: verify public download/checksum and Docker pull; watch
      issues/security reports; ensure follow-up fixes use a new version (never
      mutate a published tag/asset).
- [ ] If a release must be withdrawn: follow rollback/yank policy in
      `docs/release/process.md` §11 (preserve tags/evidence, advisory,
      rotate credentials if compromised, publish a fixed version).

## Release record

- Version/tag:
- Commit:
- Date/time (UTC):
- CI run URL:
- Nightly run URL:
- Supply-chain audit run URL/versions (cargo-deny / cargo-audit):
- Gate waivers/known gaps:
- Artifact checksums (SHA-256):
- Docker digest(s):
- Signing/notarization status:
- SBOM/provenance status:
- Operator/approver:
