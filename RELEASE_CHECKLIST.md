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
- [ ] Operator payload current and staged by `scripts/release/build_release.sh`:
      `scripts/ops/`, `deploy/`, and `docs/runbooks/` (no symlinks; required
      preflight/unit/runbook files fail the build if missing).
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
- [ ] (Recommended before tagging) Hosted **release dry-run** passed on the release
      commit/branch: dispatch `.github/workflows/release-dry-run.yml`
      (`gh workflow run release-dry-run.yml --ref <branch> [-f include_macos=true]`),
      record the run URL and `release-dry-run-report` / `release-dry-run-bundle`
      artifacts (six-binary dist packaging, glibc floor, source SBOM,
      assemble + `--verify-only`, aggregate checksums). Dry-run requires no tag,
      creates no GitHub Release, and does no signing/notarization or provenance
      attestation; it is **dry-run evidence only** and does not replace the
      tag-triggered `release.yml` draft run or `gh attestation verify` gate.
      Local fallback while Actions is disabled (W157, 2026-12-23): a Linux
      aarch64 local dry-run equivalent on clean `43a5936828eb` passed dist
      build/package/source-SBOM/assemble/`--verify-only`/`postgres:18` smoke
      (`pgrust-0.4-beta-linux-aarch64.tar.gz` SHA-256
      `05eceb3ac14a7f6dfb5819bb0ec45cdc688e2b9976edeee59e6aef9341604b7d`,
      SBOM SHA-256
      `b5845a3f5891006f2129aca3dcc3e009ca88cb30f8401482730d54bfe896d526`;
      evidence under
      `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w157-release/`).
      W160 (2026-12-23) added the local Linux **x86_64** equivalent on clean
      current-main `f781be701d` under Docker `--platform linux/amd64`
      (dist six-binary build 950.52 s under emulation, all six max
      `GLIBC_2.34`, `pgrust-0.4-beta-linux-x86_64.tar.gz` SHA-256
      `4212f691b3060c9a7206fe77a42721f8a38074b955b9fab3b8de51e98efd855c`,
      SBOM SHA-256
      `bae53c94efb64576fa5887cb88c38eb6f3d0d336952ec6b2f16685ef6afe07e7`,
      deterministic assembly/`--verify-only`, and `postgres:18 --network none`
      live smoke PASS; evidence under
      `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w160-x86/`). W166
      (2026-12-23) added the local native **macOS arm64** equivalent on clean
      `46e2a10abc` (dist six-binary build 526 s, all Mach-O arm64 linking only
      system dylibs, `pgrust-0.4-beta-macos-arm64.tar.gz` SHA-256
      `c3f475c1cbcbae0ea824d0c2b3929217d9b1f494de35928f99b83ee3395179ca`,
      byte-identical rerun, packaged `smoke_release_tarball.sh` PASS with live
      SQL/columnar; **linker ad-hoc signed only, NOT Developer ID signed or
      notarized**; evidence under
      `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w166-macos/`). This is
      local-only evidence; hosted dry-run + tag release, real macOS
      Developer ID signing/notarization, and provenance attestations remain
      pending. **W260 note:** the W157/W160/W166 tarballs are pre-W260
      six-binary artifacts without `scripts/ops/`, `deploy/`, or
      `docs/runbooks/`; they do not validate the W260 layout/payload. W260
      itself added offline fixture packaging/assembly tests; W261 then
      rebuilt and live-smoked the W260 layout locally on macOS arm64 from
      clean `32d7a0a702` (tarball SHA-256
      `b21b44effc6c5dcead761f4ea8672defc6ae4dc374ffd8086edd36f33f8c8e94`,
      `SMOKE_OK`, byte-identical rerun; evidence outside the repo under
      `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w261-macos-w260-tarball/`
      and `docs/release/release-artifact-validation.md` §13). W262 also
      rebuilt and live-smoked the W260 layout locally in Docker for
      `linux-aarch64` (tarball SHA-256
      `24cb35ca7f46d4b63ef4684fa054bba3547f255689d256000da1ce0e0b19c131`) and
      `linux-x86_64` (SHA-256
      `4ceead49ded71b13d98e1a1081b95a981ab0e4fb36b4f0aa5cc74bb2f480048b`)
      from clean `cacf4547c7` with fresh SBOM/`assemble_release_assets.sh`
      PASS and `SMOKE_OK` (`docs/release/release-artifact-validation.md`
      §14). W263 then audited the unpacked W262 `linux-aarch64` tarball and
      fixed minimal standalone payload blockers (packaged share fallback,
      `mawk` portability, HA unit `Documentation=`, explicit repo-only SKIP for
      source-dependent Python tests, explicit live-drill artifact dir; 29/29
      packaged shell suites PASS, `test_build_release.sh` 93/0; no tarball
      rebuild, so W261/W262 artifacts retain pre-W263 payloads;
      `docs/release/release-artifact-validation.md` §15). W264 then added
      repo-only `scripts/release/check_packaged_payload.sh` (with negative
      tests and `test_build_release.sh` 94/0), fixed repo-only markdown links
      in packaged runbooks, and rebuilt all three tarballs from clean
      `755441d3c7` locally (`dirty: false`, byte-identical reruns): macOS
      arm64 SHA-256
      `9630049794d1bfc094eab7e15ee452b9bf9f04f8ccfecbdd762d79611b48668d`,
      Linux aarch64 SHA-256
      `46c968b9873dfc7a6fb9e48febe4d5498c7d91b52bb01482d142bac5e8dc2ac0`,
      Linux x86_64 SHA-256
      `272aae36809d89626528de43dcdb24b95c01f229ac1086dd0532084cee344788`;
      fresh SBOM, Linux assembly/`--verify-only`, packaged smoke `SMOKE_OK`,
      extracted preflight 22 PASS/2 WARN/0 FAIL all three, and full Linux
      audit helper 41/0 (aarch64) / 41 passed / 0 failed (x86_64 emulated) +
      macOS static 12/0 (`docs/release/release-artifact-validation.md` §16).
      Local macOS/Linux evidence still leaves upload, hosted dry-run/release,
      native-x86_64 host smoke, and Developer ID signing/notarization
      pending.
- [ ] Supply-chain audit: release workflow `supply-chain` job green with
      pinned **fail-closed** gates: `cargo deny check advisories bans
      licenses sources` (cargo-deny `0.22.3`), `cargo audit` (cargo-audit
      `0.23.0`, RustSec DB), and the required CycloneDX source SBOM step
      (`cargo-cyclonedx 0.5.10`, `scripts/release/generate_sbom.sh`,
      artifact `source-sbom`; `vars.ENABLE_SBOM` is retired and no longer
      consulted). W168 container-image SBOMs are currently a separate local
      validation on locally built OCI archives; publishing/attaching the
      registry-image SBOM + attestations remains a blocker. Triage
      findings/exceptions with reasons and expiry. Record
      tool versions/output, SBOM SHA-256, and the run URL. Also run the
      weekly/manual `.github/workflows/supply-chain.yml` workflow against the
      release commit/branch (or record its latest scheduled run); these
      workflows are wired in config but have not yet been executed on GitHub
      Actions — do not claim run evidence until a real run passes.
      W93 added SBOM attachment + provenance attestation to the release
      workflow config (locally validated only): `attest` job (pinned
      `actions/attest-build-provenance`, `id-token: write`/`attestations:
      write`) and `release` job (`assemble_release_assets.sh --verify-only` +
      `gh attestation verify`). **GA blockers still open:** first hosted
      draft tag run evidence, container SBOM/provenance, pinning remaining
      Actions by commit SHA, macOS signing/notarization, Docker publish.
      Local fallback while Actions is disabled (W162, 2026-12-23):
      `scripts/release/supply_chain_audit.sh --full` in digest-pinned
      `rust@sha256:a339861...` passed with pinned `cargo-deny 0.22.3` +
      `cargo-audit 0.23.0` against current 1,161-package `Cargo.lock` (0
      advisories/vulnerabilities/unmaintained/yanked/license/source findings;
      only 4 non-failing duplicate-version warnings; `deny.toml` unchanged;
      1,688 advisories loaded), and pinned `syft 1.58.0`
      (`anchore/syft@sha256:1be4f32a...`) repo inventory validated
      (17,234 components, 1,161/1,161 root lock packages covered; W157/W160
      extracted tarballs/archive scanned 0 components — binary-only artifacts
      have no OS package DB/embedded metadata syft recognizes). Evidence under
      `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w162-supplychain/`. This
      is local-only audit evidence; hosted Actions remains disabled (`HTTP
      422`), no tag/signing/attestation/container SBOM/Docker publish exists.
- [ ] GA-only gates confirmed before a non-prerelease tag: full release-gate
      proofs, live crash/fuzz drills, broader tests/sanitizers, real macOS
      Developer ID signing + notarization with Apple secrets (automation added
      W166, locally shim/ad-hoc tested only; see `docs/release/process.md`
      §7), hosted draft validation of SBOM +
      provenance attachment/verification, Docker image publish/digest
      recording + container SBOM/provenance, glibc floor claim verified with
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
- [ ] Supply-chain job passed with cargo-deny 0.22.3, cargo-audit 0.23.0,
      and required source SBOM (`source-sbom` artifact) green; record SBOM
      SHA-256 and run URL. (Hosted workflow unexecuted so far; do not claim
      pass without a real run.)
- [ ] All matrix builds passed and packaged:
  - [ ] `linux-x86_64` (`x86_64-unknown-linux-gnu`)
  - [ ] `linux-aarch64` (`aarch64-unknown-linux-gnu`)
  - [ ] `macos-arm64` (`aarch64-apple-darwin`)
- [ ] Build logs show `cargo build --profile dist --locked --target <triple>
      -p main_main -p initdb -p psql -p pg_controldata_cli
      -p pg_checksums_cli -p pg_waldump_cli --features main_main/full` and
      `PGRUST_BUILD_ID=<short commit>`.
- [ ] Linux jobs built inside the digest-pinned Debian 12 container
      (`rust@sha256:a339861...`, exact `rustc 1.96.0`) and the workflow's
      `GLIBC_<=2.34` symbol check passed; macOS job ran on `macos-15`.
- [ ] Each build job's unpacked tarball smoke passed (sidecar/internal
      checksums, W260 operator payload dirs/key files and `BUILD_INFO.json`
      `payload_dirs`/layout, absence of official PG18 tools, packaged
      `scripts/ops/single_node_preflight.sh --help` and missing-tree `--json`
      default tarball `deploy_dir`, `--version`/`--help` including
      `pg_controldata`, `pg_checksums`, and `pg_waldump`, disposable
      `initdb`/server/`psql`
      `SELECT version()` + SQL/columnar, fresh-cluster `pg_controldata -D
      <data>` with no stderr warnings, fresh-cluster `pg_checksums --check -D
      <data>` reporting zero bad checksums and data checksum version 1 with no
      stderr warnings, post-run bounded `pg_waldump` first-record listing and
      `--stats --limit 25` with no stderr warnings, clean shutdown).
- [ ] `attest` job passed: `scripts/release/assemble_release_assets.sh`
      validated tarballs/sidecars/BUILD_INFO/source SBOM against `Cargo.lock`
      and wrote aggregate `SHA256SUMS`/`MANIFEST.txt`; pinned
      `actions/attest-build-provenance` attested all 12 exact subjects
      (tarballs, `.sha256`, `BUILD_INFO.json`, source SBOM, `SHA256SUMS`,
      `MANIFEST.txt`) and uploaded `release-bundle`/attestation bundle.
- [ ] `release` job passed `assemble_release_assets.sh --verify-only` and
      `gh attestation verify` for every subject before creating the draft.
- [ ] Draft GitHub Release created with tarballs, `.sha256` sidecars,
      `BUILD_INFO.json`, `pgrust-<version>-source.cdx.json`, aggregate
      `SHA256SUMS`, and `MANIFEST.txt`; verify `prerelease` flag is set for
      `-beta`/`-rc` versions and `MANIFEST.txt` lists the SBOM SHA-256.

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
      `SHA256SUMS`,
      `bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump}`,
      `bin/share/` (`postgres.bki`, `timezone/`, `extension/`), and the W260
      operator payload `scripts/ops/`, `deploy/`, `docs/runbooks/` (required
      files and modes 0755 dirs/executables, 0644 other files). Confirm
      `BUILD_INFO.json` lists all six binaries, `payload_dirs`
      `["deploy", "docs/runbooks", "scripts/ops"]`, and layout
      `bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}, deploy/, docs/runbooks/, scripts/ops/`.
      Confirm official PostgreSQL 18 tools (`bin/pg_dump`, `bin/pg_restore`,
      `bin/pg_basebackup`, `bin/pg_verifybackup`, etc.) are **not** bundled.
- [ ] Smoke test each unpacked target:
  - [ ] `bin/postgres --version`, `bin/initdb --version`,
        `bin/psql --version`, `bin/pg_controldata --version`,
        `bin/pg_controldata --help`, `bin/pg_checksums --version`,
        `bin/pg_checksums --help`, `bin/pg_waldump --version`,
        `bin/pg_waldump --help`.
  - [ ] `scripts/ops/single_node_preflight.sh --help` succeeds, and
        `scripts/ops/single_node_preflight.sh --json --pgrust-dir <missing>`
        exits 1 with `"tool": "single_node_preflight.sh"` and
        `metadata.deploy_dir` pointing at the unpacked `<root>/deploy` (default
        payload resolution). Run packaged `scripts/ops/test_single_node_preflight.sh`
        where the host allows temp fixtures.
  - [ ] `bin/initdb -D <tmp>/data --no-locale --encoding UTF8 -U postgres`;
        then `bin/pg_controldata -D <tmp>/data` succeeds with no stderr
        warnings (valid control-file CRC/WAL segment, marker if present), and
        `bin/pg_checksums --check -D <tmp>/data` reports zero bad checksums
        and data checksum version 1 with no stderr warnings.
  - [ ] Start server with runtime baseline:
        `ulimit -s 65520`, `RUST_MIN_STACK=33554432`,
        `bin/postgres -D <tmp>/data -k <tmp> -p <port> -c listen_addresses=
        -c io_method=sync -c max_stack_depth=60000`; verify startup finds
        `bin/share` (or set `PGRUST_PGSHAREDIR=<root>/bin/share`).
  - [ ] Connect with `bin/psql -h <tmp> -p <port> -U postgres -c
        "select version()"`; confirm `PostgreSQL 18.6 (pgrust <version>,
        build <short commit>)` and `select 1`; stop with `kill -INT`.
  - [ ] After clean shutdown, run `bin/pg_waldump -p <tmp>/data/pg_wal
        <first-segment> --limit 1` (expects an `rmgr:` record line) and
        `bin/pg_waldump -p <tmp>/data/pg_wal <first-segment> --stats --limit
        25` (expects `WAL statistics between` and `Total`), with no stderr
        warnings. Use `--limit` on current pgrust WAL: a full to-end read
        reports an invalid record length at the zeroed tail.
- [ ] Linux runtime floor: test on oldest supported distro or inspect
      `objdump -T bin/postgres | grep GLIBC_`; confirm it matches README's
      glibc claim (`<= GLIBC_2.34`, matching the workflow's fail-closed
      check). The discrepancy with the old Ubuntu-24.04 runner builds
      (`GLIBC_2.38`) is addressed by the pinned Debian 12 container; W160
      locally verified all six x86_64 `dist` binaries max `GLIBC_2.34`
      (hosted/oldest-distro runtime test still pending).
- [ ] macOS: check `codesign -dv --verbose=4`/`spctl` status; for beta,
      confirm release notes document ad-hoc signing + Gatekeeper quarantine
      workaround; for GA, confirm Developer ID signing + notarization passed
      and `stapler validate`/`spctl -a -vv` where applicable. W166 local
      evidence: `pgrust-0.4-beta-macos-arm64.tar.gz` binaries are linker
      ad-hoc signed (`flags=0x20002(adhoc,linker-signed)`), NOT Developer ID
      signed/notarized; `scripts/release/sign_macos.sh --adhoc-test` passed
      on copies only (NON-PRODUCTION, `production: false`,
      `notarized: false`); `scripts/release/test_sign_macos.sh` PASS. When
      Apple secrets are configured, `release.yml` runs
      `sign_macos.sh --mode developer-id --import-cert` before packaging and
      `notarize_macos.sh --submit` on a staged zip of the signed
      binaries/share; record the
      signing/notarization reports and any `.pkg`/`.dmg` `--staple`
      verification.
- [ ] SBOM/provenance: verify `pgrust-<version>-source.cdx.json` is attached
      and its SHA-256 matches `SHA256SUMS` and `MANIFEST.txt` (never accept
      placeholder/fake artifacts). Verify provenance for tarballs, SBOM,
      checksums, and manifest with:
      `gh attestation verify <file> --repo <owner>/<repo> --signer-workflow
      <owner>/<repo>/.github/workflows/release.yml` (and/or
      `--source-digest <commit> --source-ref refs/tags/v<version>`). For beta,
      record any remaining waiver (container SBOM, signing/notarization,
      hosted-run evidence) in release notes; for GA, all gates must be green.
- [ ] Docker (if publishing an image): build from the tagged checkout with
      `scripts/build-image.sh` / pinned buildx, verify multi-arch tags,
      record immutable digest(s) from `docker buildx imagetools inspect`,
      smoke-test `postgres --version` and a `POSTGRES_PASSWORD` container
      start, verify the PG18 data layout (`PGDATA=/var/lib/postgresql/18/docker`,
      `VOLUME /var/lib/postgresql`; mount `/var/lib/postgresql`), and confirm
      `latest` was not moved for a prerelease.
- [ ] Prebuilt-tarball container validation (W168 local path; no registry
      push): run `scripts/release/build_container_image.sh --tarball
      pgrust-<version>-linux-<platform>.tar.gz --arch {arm64|x86_64} --tag
      pgrust-local:<version>-{arm64|amd64} --load --output-oci <oci.tar>
      --metadata-out <metadata.json>`, then
      `scripts/release/smoke_container_image.sh --image <tag> --version
      <version> --build-id <short-commit>` and
      `scripts/release/generate_container_sbom.sh --archive <oci.tar>
      --archive-format oci --version <version> --output
      pgrust-<version>-container-linux-<platform>.cdx.json --source-sbom
      pgrust-<version>-source.cdx.json`. Require non-root smoke PASS (uid 999
      `postgres`), byte-identical OCI rebuild or documented variance, pinned
      base `postgres@sha256:5bf055c7...`/policy review, container SBOM
      validation (OS packages + root component; record SHA-256/counts and
      note syft does not identify stripped pgrust binaries), and no fake
      signing/attestation. W168 local clean-base `f1f6ea6c2e` arm64/x86_64
      (x86_64 emulated) validated: OCI SHA-256
      `083f74d12a7764913daa4cf8e8e8838bfb6ef753462ad2439996212587fba9c1`
      (arm64) and
      `151fbc711ae9ba48eb5f3a4b19fbdcab7f7242cd400a15c3ac971f97a348c53c`
      (x86_64); see
      `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/README.md`
      and `docs/release/release-artifact-validation.md` §12; container SBOMs
      153 components / 148 Debian OS packages each (`sbom-validation.md`
      §13). **Still blocking GA:** registry publish + immutable digest
      recording, hosted workflow job/evidence, cosign/provenance signing and
      attestation approval, base-image policy, and existing macOS/release
      blockers.

## 5. Publish and follow up

- [ ] Replace/augment auto-generated draft notes with curated notes from
      `CHANGELOG.md`: summary, upgrade notes, known gaps/waivers, artifact
      checksums, Docker digest(s), security advisories (if any), verification
      commands, and CI/nightly run links.
- [ ] Publish the GitHub Release (keep prerelease flag for `-beta`/`-rc`).
- [ ] Update website downloads (`pgrust.com/downloads/v<version>/`) and
      `MANIFEST.txt` if applicable; confirm `.sha256` sidecars and SBOM
      SHA-256 match release assets.
- [ ] Record Docker digest(s)/SBOM/provenance references and attestation
      verification results in release notes.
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
- Release dry-run run URL/report (`release-dry-run.yml`; evidence only, not a tag/release):
- Local release dry-run fallback (W157 Linux aarch64, evidence only; no hosted run):
- Local release dry-run fallback (W160 Linux x86_64, evidence only; no hosted run):
- Local macOS release build/smoke fallback (W166 macOS arm64, evidence only; linker ad-hoc, not Developer ID signed/notarized; no hosted run):
- Supply-chain audit run URL/versions (cargo-deny / cargo-audit):
- Local supply-chain audit fallback (W162, evidence only; no hosted run):
- Gate waivers/known gaps:
- Artifact checksums (SHA-256):
- Docker digest(s):
- Container image local validation (W168; local-only, no registry push):
- Container SBOM status (source + container SHA-256/components):
- Signing/notarization status: (W166 automation in `scripts/release/sign_macos.sh` + `notarize_macos.sh`; real Developer ID/notarytool result/stapling required explicitly here)
- SBOM/provenance status:
- Operator/approver:
