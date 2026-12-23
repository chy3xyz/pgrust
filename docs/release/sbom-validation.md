# SBOM generation validation (W76)

Status: **local Docker validation completed 2026-12-22** on branch
`swarm/w76-sbom-validation` (base commit
`4c83e792888341210d0d02ff8367c3b58f4bb307`; `Cargo.lock` SHA-256
`cc76620c89f8002ca088bbabde6b7f4b6a9155c262a858411c6bf2b2c3e786bd`,
1,158 packages = 946 path/workspace packages + 212 crates.io packages, 0 git
dependencies).

This validation generated real CycloneDX SBOMs for the repository with
pinned `cargo-cyclonedx 0.5.10` and `syft 1.58.0`, validated their JSON/basic
fields and Cargo.lock coverage, added the reproducible helper
[`scripts/release/generate_sbom.sh`](../../scripts/release/generate_sbom.sh),
and fixed the optional `vars.ENABLE_SBOM` release-workflow step. It **did not**
run on GitHub Actions, did **not** attach an SBOM to a release or
`MANIFEST.txt`, and did **not** sign/attest an SBOM.

**W93 update (2026-12-22):** `.github/workflows/release.yml` now makes source
SBOM generation/validation a required fail-closed step (artifact
`source-sbom`; `vars.ENABLE_SBOM` is retired), adds
[`scripts/release/assemble_release_assets.sh`](../../scripts/release/assemble_release_assets.sh)
to validate tarballs/checksums/BUILD_INFO/SBOM and write aggregate
`SHA256SUMS`/`MANIFEST.txt` including the SBOM hash, adds a least-privilege
`attest` job using pinned `actions/attest-build-provenance` for tarballs,
sidecars, BUILD_INFO.json, SBOM, `SHA256SUMS` and `MANIFEST.txt`, and makes
the `release` job verify the bundle and every attestation before attaching
the SBOM to the draft release. These changes are **locally validated only**
(see §9): the hosted workflow has still **never run on GitHub Actions**, no
release/tag was created, and container SBOM generation remains a GA blocker.

Read together with:

- [`docs/release/supply-chain.md`](supply-chain.md) — supply-chain policy,
  SBOM/provenance/signing plan, open items.
- [`docs/release/supply-chain-baseline.md`](supply-chain-baseline.md) — W47/
  W52 advisory baseline, W54 CI wiring, and implementation plan.
- [`docs/release/release-artifact-validation.md`](release-artifact-validation.md)
  — W57/W60 tarball/Docker validation (release tarball scanned in §2).
- [`docs/release/process.md`](process.md) — release runbook and blocker list.
- [`docs/security/audit-readiness.md`](../security/audit-readiness.md) §10 —
  audit package SBOM tooling status.
- [`scripts/release/generate_sbom.sh`](../../scripts/release/generate_sbom.sh)
  — validated generation/validation helper.

## 1. Environment, pinned tools, and inputs

| Item | Value |
| --- | --- |
| Host | macOS arm64, Docker 29.8.2 (OrbStack) |
| Checkout | `/Users/nx3/ws_outrepo/pgrust-wt/w76-sbom-validation`, base commit `4c83e792888341210d0d02ff8367c3b58f4bb307` |
| `Cargo.lock` | SHA-256 `cc76620c89f8002ca088bbabde6b7f4b6a9155c262a858411c6bf2b2c3e786bd`; 1,158 packages (946 path/workspace, 212 crates.io, 0 git) |
| cargo-cyclonedx container | `rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663` (Debian 12 bookworm, linux/arm64) |
| Rust toolchain used | `rustc 1.96.0 (ac68faa20 2026-05-25)`, `cargo 1.96.0 (30a34c682 2026-05-25)`, selected by the checkout's `rust-toolchain.toml` (the image's default is 1.96.1; rustup synced 1.96.0 into the container/cache) |
| cargo-cyclonedx | `cargo-cyclonedx 0.5.10`, installed with `cargo install --locked cargo-cyclonedx --version 0.5.10`; `cargo cyclonedx --version` prints `cargo-cyclonedx-cyclonedx 0.5.10` |
| syft container | `anchore/syft@sha256:1be4f32a53fdf0e20751603b88a26853044648089a017cc5cad7f5778a9fda03` (image tag `anchore/syft:v1.58.0` pulled and digest recorded) |
| syft | `syft 1.58.0`, BuildDate `2026-12-16T19:32:41Z`, GitCommit `0849d9ac0695f61ecbfa508ae7371db90d35ddea`, Platform `linux/arm64`, Go `1.27.5`, SchemaVersion `16.1.13` |
| `SOURCE_DATE_EPOCH` | `1797925754` for the first raw cargo-cyclonedx reproducibility runs; `1797937850` (`git show -s --format=%ct HEAD`) for the script runs |
| Release tarball scanned | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/release-validation/release-tarball/pgrust-0.4-beta-linux-aarch64.tar.gz` (W57 release-profile tarball, SHA-256 `ec79763ac7bfbfe52d804e989776ec4f35af099c2244b17e073a96147d8733ef`) |
| Saved samples/logs | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/sbom-validation/` (outside the repository; not committed) |

The host had no `cargo-cyclonedx` or `syft` installation and no host packages
were installed. Docker mounts the repository read-only; the cargo-cyclonedx
helper copies the checkout into a throwaway container directory and caches
tools (`cargo-home`, `rustup`, installed binaries) outside the repository.

## 2. Exact commands and results

### 2.1 Existing workflow command: filename/output-location bug found

Validating the pre-W76 workflow command from `.github/workflows/release.yml`:

```sh
cargo install --locked cargo-cyclonedx --version 0.5.10
cargo cyclonedx \
  --manifest-path crates/backend/main/main_main/Cargo.toml \
  --format json --spec-version 1.5 --features full \
  --override-filename pgrust-0.4-beta-source.cdx.json
find . -name "pgrust-0.4-beta-source.cdx.json" -type f -print -quit
```

Result: **command exits 0, but the step's `find` finds nothing.** With
cargo-cyclonedx 0.5.10:

- `--override-filename` is treated as a filename stem and `.json` is always
  appended (passing `pgrust-...source.cdx.json` produced
  `pgrust-...source.cdx.json.json`).
- `--manifest-path crates/backend/main/main_main/Cargo.toml` still generates
  one SBOM per workspace member: **944 files** were written next to each
  crate's `Cargo.toml` (e.g. under `crates/backend/main/main_main/` as
  `pgrust-0.4-beta-source.cdx.json.json`), not under `target/sbom/`.
- The pre-W76 step would therefore fail finding/copying the SBOM if
  `vars.ENABLE_SBOM=true` were enabled in Actions. The W76 script fixes this
  by passing `--override-filename pgrust-<version>-source.cdx` (no `.json`),
  copying only `crates/backend/main/main_main/pgrust-<version>-source.cdx.json`,
  and deleting nothing from the source checkout (it runs in a throwaway copy).

### 2.2 cargo-cyclonedx 0.5.10 validated runs

Exact command shape used in the pinned container (in a writable workspace copy
at `/work` for raw runs, or `/tmp/sbom-work` via the script):

```sh
# install once into the container cache (not the host)
cargo install --locked cargo-cyclonedx --version 0.5.10 --root /cache/install

SOURCE_DATE_EPOCH=1797925754 cargo cyclonedx \
  --manifest-path crates/backend/main/main_main/Cargo.toml \
  --format json --spec-version 1.5 --features full \
  --target all \
  --override-filename pgrust-0.4-beta-source.cdx
# output: crates/backend/main/main_main/pgrust-0.4-beta-source.cdx.json
```

Observed results (all components were also checked to exist in `Cargo.lock`):

| Run | Target | Components | Path/workspace | crates.io | Licensed | Notes |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| Raw host target | default (`aarch64-unknown-linux-gnu`) | 994 | 913 | 81 | 97 (81/81 crates.io + 16 path) | `scope: excluded` on 12 build deps |
| Raw/script | `all` | 1,046 | 916 | 130 | 148 (130/130 crates.io + 18 path) | script default; 1,046 unique name/version |
| Script rerun | `all` | 1,046 | 916 | 130 | 148 | byte-identical to first script run |
| Local-mode script (simulated in container) | `all` | 1,046 | 916 | 130 | 148 | different hash/size due to random workspace path |

`Cargo.lock` cross-check with `cargo tree --locked -p main_main --features full`:

- Host target (`-e normal,build` or `normal,build,dev`): 975 unique
  packages including `main_main`. The SBOM's 994 components cover all 974
  non-root tree packages and include **20 extra dev/cfg-gated packages**
  (`loom`, `tracing`, `tracing-subscriber`, `tracing-log`,
  `tracing-core`, `sharded-slab`, `matchers`, `nu-ansi-term`, `regex-automata`,
  `regex-syntax`, `aho-corasick`, `log`, `generator`, `once_cell`,
  `lazy_static`, `thread_local`, `scoped-tls`, `pin-project-lite`,
  `smallvec`, `rustversion`). `loom` comes from `[dev-dependencies]` and
  `[target.'cfg(loom)'.dependencies]` in workspace path crates; cargo-cyclonedx
  0.5.10 includes them in the component graph even though they are not in the
  shipped `main_main/full` binary. This is a known scope caveat (§7).
- `--target all`: `cargo tree --target all -e normal,build,dev` had 1,041
  unique packages including `main_main`; the 1,046-component SBOM covered all
  1,040 non-root tree packages plus 6 dev/cfg extras (`aho-corasick`,
  `equivalent`, `indexmap`, `semver`, `valuable`, `wasmparser`). All 1,046
  SBOM name/version pairs are present in `Cargo.lock`.

Reproducibility:

- Two raw runs in the same fixed workspace path (`/work`) with the same
  `SOURCE_DATE_EPOCH` produced byte-identical main_main SBOMs
  (`083d3ac1d06eca186b27ff4a2e02710ec7da0a7badb410f5a7dbb9cf80b201c0`,
  1,505,774 bytes). `metadata.timestamp` is derived from
  `SOURCE_DATE_EPOCH` (`2026-12-22T07:49:14.000000000Z` in that run); no
  `serialNumber` was emitted.
- Two script Docker runs (fixed container path `/tmp/sbom-work`, same
  `SOURCE_DATE_EPOCH=1797937850`) were **byte-identical**:
  `bbd758753f5ad0f7952f68500d5cc58d12cbdba9dd53bf42d09e1c986393d6bc`,
  1,712,430 bytes. Warm rerun took ~29 s (cold install+run ~70 s).
- Output embeds the absolute workspace path in component `bom-ref` values
  (e.g. `path+file:///tmp/sbom-work/crates/...`) and in `dependencies`
  references. Local mode uses a random `mktemp` directory, so its SHA-256
  differed (`3d8386bf...`/1,942,100 bytes vs `bbd75875...`/1,712,430 bytes)
  even with the same `SOURCE_DATE_EPOCH`; the component set was identical.
  Fixing/remapping the workspace path is a reproducibility TODO (§7).

### 2.3 syft 1.58.0 validated runs

Exact commands (container, repo mounted read-only):

```sh
# Whole-repo CycloneDX + SPDX (default directory catalogers)
docker run --rm -v /path/to/checkout:/repo:ro -v "$PWD/out:/out" \
  anchore/syft@sha256:1be4f32a53fdf0e20751603b88a26853044648089a017cc5cad7f5778a9fda03 \
  scan dir:/repo \
    -o cyclonedx-json=/out/syft-repo-cdx.json \
    -o spdx-json=/out/syft-repo-spdx.json

# Script/validated mode: suppress file-only components (no version) and set metadata
docker run --rm -v /path/to/checkout:/repo:ro -v "$PWD/out:/out" \
  anchore/syft@sha256:1be4f32a53fdf0e20751603b88a26853044648089a017cc5cad7f5778a9fda03 \
  scan dir:/repo --source-name pgrust --source-version 0.4-beta \
    --select-catalogers=-file \
    --exclude '**/target/**' --exclude '**/.git/**' \
    -o cyclonedx-json=/out/syft.cdx.json -q
```

Observed results:

| Scan | Output | Components | Root `Cargo.lock` | Licenses | Duration |
| --- | --- | ---: | --- | ---: | ---: |
| Repo, default catalogers | CycloneDX 1.7 JSON | 17,313 (including 98 `file` components without version) | 1,158/1,158 exact; 212 purls | 2 | 8.3 s |
| Repo, `--select-catalogers=-file` / script | CycloneDX 1.7 JSON | 17,215 (17,174 `rust-crate`, 39 `github-action`, 2 `vcpkg`; 1,706 unique name/version) | 1,158/1,158 exact; 212 purls | 2 | 7.7–12.9 s |
| Repo, SPDX | SPDX 2.3 JSON | 17,216 packages / 153,737 relationships | — | — | ~8 s |
| Release tarball archive (`syft scan ...tar.gz`) | CycloneDX 1.7 JSON | **0** | — | — | 3.6 s |
| Extracted release tarball directory | CycloneDX 1.7 JSON | **0** | — | — | 3.2 s |

Notes:

- The repo tree contains **81 `Cargo.lock` files** (many under `proofs/`),
  so syft reports 17k components with duplicates across nested proof projects;
  the root `Cargo.lock` entries are all present and exact (1,158 unique
  package name/version pairs; 946 path packages have no purl, 212 crates.io
  packages have `pkg:cargo/...` purls).
- Syft reported licenses for only 2 components; it is not a license inventory
  for Cargo crates here.
- Syft cannot inventory the stripped, statically linked release binaries or
  the staged `share/` data from the tarball: archive and extracted-directory
  scans both produced 0 components. A container SBOM must scan the published
  Docker image (with its Debian/PostgreSQL package database) once an immutable
  image digest exists; syft is a whole-checkout/container inventory tool, not
  a substitute for the shipped `main_main/full` source SBOM.
- Two syft script runs had identical component content/order but different
  `metadata.timestamp` and `serialNumber` UUID, so full-file SHA-256 differs
  (`ba033282...` vs `510ca175...`). Syft output is not byte-reproducible as-is.

### 2.4 Script validation runs

```sh
# Docker mode (default): cargo-cyclonedx 0.5.10 source SBOM (target=all)
scripts/release/generate_sbom.sh \
  --mode cargo-cyclonedx \
  --version 0.4-beta \
  --output target/sbom/pgrust-0.4-beta-source.cdx.json

# Docker mode: syft 1.58.0 whole-checkout inventory
scripts/release/generate_sbom.sh \
  --mode syft --version 0.4-beta \
  --output target/sbom/pgrust-0.4-beta-inventory.cdx.json
```

Validation output from the script (Docker cargo-cyclonedx run, rerun succeeded
byte-identically):

```text
SBOM validation OK (cargo-cyclonedx)
  bomFormat: CycloneDX 1.5
  root component: main_main 0.1.0
  generator: cargo-cyclonedx 0.5.10
  components: 1046 (1046 unique name/version)
  licensed components: 148
  Cargo.lock packages: 1158
  path/workspace components: 916; registry components: 130
  lock check: all 1046 SBOM components are present in Cargo.lock
SHA256: bbd758753f5ad0f7952f68500d5cc58d12cbdba9dd53bf42d9e1c986393d6bc
SIZE: 1712430 bytes
```

```text
SBOM validation OK (syft)
  bomFormat: CycloneDX 1.7
  root component: pgrust 0.4-beta
  generator: syft 1.58.0
  components: 17215 (1706 unique name/version)
  licensed components: 2
  Cargo.lock packages: 1158
  lock check: all 1158/1158 Cargo.lock packages are covered
```

Local-mode script validation was simulated in the pinned container
(`--local --repo /repo` with cached `cargo-cyclonedx` on PATH) and produced
1,046 validated components; the exact workflow-step simulation (`--local
--repo "$GITHUB_WORKSPACE" --output target/sbom/pgrust-0.4-beta-source.cdx.json`)
also passed (1,942,100 bytes, SHA-256 `c42c5b80...` for that transient local
workspace path). `bash -n`, `shellcheck -s bash`, YAML parse, and `actionlint`
pass for the script/workflow changes.

## 3. Sample excerpts (stored outside the repo)

Samples are at `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/sbom-validation/out/`
(not committed; the syft CDX/SPDX samples are ~20 MB/~51 MB each).

cargo-cyclonedx metadata/components excerpt (CycloneDX 1.5):

```json
{
  "bomFormat": "CycloneDX",
  "specVersion": "1.5",
  "metadata": {
    "timestamp": "2026-12-22T11:10:50.000000000Z",
    "tools": [{"vendor": "CycloneDX", "name": "cargo-cyclonedx", "version": "0.5.10"}],
    "component": {
      "type": "application",
      "bom-ref": "path+file:///tmp/sbom-work/crates/backend/main/main_main#0.1.0",
      "name": "main_main",
      "version": "0.1.0",
      "purl": "pkg:cargo/main_main@0.1.0?download_url=file://."
    }
  },
  "components": [
    {
      "type": "library",
      "bom-ref": "path+file:///tmp/sbom-work/crates/_support/allocarena#0.1.0",
      "name": "allocarena",
      "version": "0.1.0",
      "purl": "pkg:cargo/allocarena@0.1.0?download_url=file://../../../_support/allocarena"
    }
  ]
}
```

Syft metadata/components excerpt (CycloneDX 1.7):

```json
{
  "bomFormat": "CycloneDX",
  "specVersion": "1.7",
  "metadata": {
    "timestamp": "2026-12-22T11:39:56Z",
    "tools": {"components": [{"type": "application", "author": "anchore", "name": "syft", "version": "1.58.0"}]},
    "component": {"type": "file", "name": "pgrust", "version": "0.4-beta"}
  },
  "components": [
    {
      "bom-ref": "pkg:github/swatinem/rust-cache@v2?package-id=c08d3932dd3152c5",
      "type": "library",
      "name": "Swatinem/rust-cache",
      "version": "v2",
      "purl": "pkg:github/Swatinem/rust-cache@v2"
    }
  ]
}
```

## 4. Tool comparison

| Dimension | cargo-cyclonedx 0.5.10 | syft 1.58.0 |
| --- | --- | --- |
| SBOM format | CycloneDX 1.5 JSON | CycloneDX 1.7 JSON; SPDX 2.3 JSON |
| Source of truth | Cargo metadata / workspace dependency graph for `main_main` with `--features full` | Filesystem scan of Cargo.lock manifests, workflows, vcpkg, etc. |
| Shipped graph coverage | `main_main` root + 994 components (host target) / 1,046 (`--target all`); all in `Cargo.lock`; includes dev/cfg extras | Whole repo 17,215 components; root `Cargo.lock` 1,158/1,158 exact but mixed with 80 nested proof locks (duplicates); no binary/source-level dependency graph |
| Licenses | SPDX expressions for all 130 crates.io components (all-targets) + 18 path crates; 148/1,046 licensed | 2 licensed components; not a Cargo license source |
| Release tarball | Not applicable (source SBOM; works from checkout) | 0 components on archive or extracted tarball; cannot see statically linked stripped binaries |
| Reproducibility | Byte-identical with fixed workspace path + `SOURCE_DATE_EPOCH`; path embedded in `bom-ref`/dependencies | Not byte-identical (timestamp + UUID serialNumber); component content/order stable |
| Operational caveats | Writes 944 files in workspace; `.json` always appended to override stem; no output-dir/package filter in 0.5.10 | Large (20 MB CDX / 51 MB SPDX) and duplicate-heavy on repo; useful as cross-check/container inventory later |

**Recommendation:** use cargo-cyclonedx 0.5.10 as the release source SBOM
generator (the W76 script validates it against `Cargo.lock`), keep syft 1.58.0
for whole-repo/container inventory when needed (especially the future
container SBOM), and do not treat syft repo output as the shipped dependency
graph.

## 5. `scripts/release/generate_sbom.sh`

The helper implements both validated paths with pinned defaults:

- `--mode cargo-cyclonedx|syft` (default `cargo-cyclonedx`), `--output FILE`
  (required), `--repo DIR` (default repository root), `--version VERSION`,
  `--target TARGET` (default `all`), `--source-date-epoch SECS`.
- `--docker` (default) or `--local`; `PGRUST_SBOM_TOOL`,
  `PGRUST_SBOM_RUN_MODE`, `PGRUST_SBOM_CACHE_DIR`, `PGRUST_SBOM_VERSION`,
  `PGRUST_SBOM_TARGET`, `PGRUST_SBOM_DOCKER_IMAGE`,
  `PGRUST_SBOM_SYFT_IMAGE`, `CARGO_BIN_DIR`, `CARGO_CYCLONEDX_VERSION`,
  `SYFT_VERSION` environment overrides.
- Pinned defaults: cargo-cyclonedx `0.5.10` in
  `rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`
  and syft `1.58.0` in
  `anchore/syft@sha256:1be4f32a53fdf0e20751603b88a26853044648089a017cc5cad7f5778a9fda03`.
- Docker mode mounts the checkout read-only, copies it to a throwaway
  container workspace excluding `target/`, `.git/`, and `.cache/`, installs
  cargo-cyclonedx into `--cache-dir` (outside the repo; no host installs),
  verifies the tool version, and writes only the selected output file.
- Local mode requires the pinned tool already on `PATH`/`CARGO_BIN_DIR`;
  it never installs anything. It uses a throwaway workspace copy under
  `mktemp` (excluded from the repo) for cargo-cyclonedx.
- Validation fails closed on: JSON parse errors; non-CycloneDX format;
  unexpected specVersion; missing root component name; missing pinned
  generator in `metadata.tools`; empty components; any component missing
  `name`/`version`; cargo-cyclonedx components not present in `Cargo.lock` or
  root != `main_main`; syft missing any root `Cargo.lock` package.
- Output reports component/unique/license/Cargo.lock counts and SHA-256/size.
  It does not perform full CycloneDX JSON Schema validation (see §7).

## 6. Release workflow changes (W76 state; superseded by W93 §9)

`.github/workflows/release.yml` changes are limited to the optional SBOM step,
its artifact upload, and the related comments (W93 later promoted this to a
required step and added attachment/attestation; see §9):

- Old step command bug fixed by calling:
  ```sh
  cargo install --locked cargo-cyclonedx --version 0.5.10
  scripts/release/generate_sbom.sh \
    --mode cargo-cyclonedx --local \
    --repo "$GITHUB_WORKSPACE" --version "$VERSION" \
    --source-date-epoch "$SOURCE_DATE_EPOCH" \
    --output "target/sbom/pgrust-${VERSION}-source.cdx.json"
  ```
  `SOURCE_DATE_EPOCH` comes from the preflight output. The script runs
  cargo-cyclonedx in a throwaway copy, fixes the `.cdx.json` filename, and
  validates JSON/metadata/components against `Cargo.lock`.
- The step remains gated on `vars.ENABLE_SBOM == 'true'`,
  `continue-on-error: true`, and optional/non-blocking per policy.
- The upload step (`actions/upload-artifact@v4`, retention 14 days) now
  uploads the explicitly named
  `target/sbom/pgrust-<version>-source.cdx.json` as artifact
  `experimental-sbom`. It is still **only a workflow artifact**: not attached
  to the draft GitHub Release, not listed in `MANIFEST.txt`/`SHA256SUMS`, not
  signed/attested, and not counted as satisfying the GA SBOM gate. The
  existing TODO blocks for release attachment, container SBOM, and
  provenance/Sigstore attestations remain fail-closed for non-prerelease tags.
- The workflow has still **never run on GitHub Actions**; local validation is
  YAML parse, `actionlint`, `bash -n`/`shellcheck` on the script, and a Docker
  simulation of the local-mode command.

## 7. Gaps and remaining GA blockers

1. **SBOM attachment to GitHub Release (implemented in workflow config by
   W93; hosted validation pending):** W93 removed the optional
   `vars.ENABLE_SBOM` artifact-only behavior. The `supply-chain` job now
   requires source SBOM generation/validation and uploads artifact
   `source-sbom`; the `attest` job downloads it, validates presence/JSON/
   `Cargo.lock` coverage, copies it to `pgrust-<version>-source.cdx.json`,
   includes its SHA-256 in aggregate `SHA256SUMS` and `MANIFEST.txt`, and
   the `release` job re-verifies and attaches it to the draft release. This
   is locally tested but has **not** run on GitHub Actions; do not claim the
   GA gate is verified until a hosted draft run passes (see §9).
2. **Signing / provenance / Sigstore attestations (implemented in workflow
   config by W93; hosted validation pending):** W93 added a separate `attest`
   job with least-privilege `contents: read`, `id-token: write`,
   `attestations: write`, pinned `actions/attest-build-provenance` v4.2.2
   (commit `4d101475...`), and explicit subject paths covering tarballs,
   `.sha256` sidecars, `BUILD_INFO.json`, the source SBOM, `SHA256SUMS` and
   `MANIFEST.txt`. The `release` job verifies every subject with
   `gh attestation verify` before creating the draft. Hosted execution is
   unvalidated; existing Actions in the workflow remain pinned by major tags
   (not commit SHAs); no container provenance; no SLSA L3 claim. See §9.
3. **Container SBOM / Docker publish:** absent. There is no published
   immutable image digest to scan in this validation, and syft found 0
   components in the release tarball/extracted tree. Container SBOM must be
   produced from the published image (`syft <image>@sha256:<digest>` or buildx
   SBOM attestation) once the Docker multi-arch publish workflow/digest
   recording exists, and include PostgreSQL 18 base/client packages.
4. **Reproducibility hash / path differences:** cargo-cyclonedx embeds the
   absolute workspace path in `bom-ref`/`dependencies`; identical Docker runs
   with fixed `/tmp/sbom-work` + `SOURCE_DATE_EPOCH` are byte-identical, but
   local/workflow runs use random temp paths (hash differs). Syft output
   includes scan timestamp and random UUID `serialNumber`. A canonical
   attached/signed hash needs a fixed path/remap or deterministic post-process
   policy; record `Cargo.lock` SHA-256, rustc/cargo/generator versions, target
   and `SOURCE_DATE_EPOCH` in release provenance metadata. W93 records
   `Cargo.lock` SHA-256 and SBOM generator/component metadata in `MANIFEST.txt`
   but does not fix the embedded path; the attached SBOM hash is the hash of
   that run's validated SBOM.
5. **Scope caveats:** cargo-cyclonedx 0.5.10 includes dev/cfg-gated path
   dependencies (e.g. `loom`/`tracing`) and marks 12 build deps
   `scope: excluded`; `main_main/full` SBOM counts (994 host / 1,046
   all-targets) are supersets of the shipped binary graph, not exact binary
   contents. There is no separate all-features inventory SBOM (to align with
   `deny.toml`) and no per-platform target SBOM; `--target all` is the script
   default for cross-host consistency.
6. **License review:** cargo-cyclonedx covers all 130 crates.io components
   with SPDX expressions in the all-targets SBOM, but only 18/916 path
   components have license metadata (workspace crates are private/unpublished
   by design), and syft licensed only 2 components. Legal/AGPL/notice review
   and a reviewed third-party license inventory remain open (§10 of
   `docs/release/supply-chain.md`).
7. **Schema/verification depth:** validation checks JSON parse + basic
   required fields/metadata/tools/lock coverage; it is not a full CycloneDX
   JSON Schema validator and does not validate SPDX output. A schema validator
   or `cyclonedx-cli` cross-check is recommended before external claims.
8. **Hosted workflow evidence:** the source-SBOM generation, `attest`, and
   `release` jobs are unexecuted on GitHub Actions; the first draft run must
   confirm runner `cargo-cyclonedx` install, local-mode timeout/output,
   artifact handoff (`source-sbom` -> `release-bundle`), SBOM attachment,
   `actions/attest-build-provenance` publication, `gh attestation verify`
   success, and record the run URL/artifact digests.
9. **Existing Action SHA pinning:** only the new
   `actions/attest-build-provenance` step is pinned by full commit SHA;
   `actions/checkout`, `actions/upload-artifact`, `actions/download-artifact`,
   `Swatinem/rust-cache`, and `dtolnay/rust-toolchain` still use tags, and
   Dependabot/Renovate is not configured. Pin all actions by SHA before GA.

**W162 syft rerun (2026-12-23):** whole-checkout `syft 1.58.0` inventory was
rerun against current 1,161-package `Cargo.lock` and validated
(`17,234` components, `1,161/1,161` root lock packages covered, CycloneDX
1.7); scans of the W157/W160 extracted tarballs and tarball archive yielded
`0` components. Source SBOM (W157/W160 `cargo-cyclonedx 0.5.10`, 1,046
components) remains unchanged and valid against the lock. Container image
SBOM/provenance and Docker publish remain open, and hosted Actions is still
disabled (`HTTP 422`). See §12.

## 8. Next steps

1. **Run a draft hosted workflow** from a test tag/ref and verify the new
   required source-SBOM step, `source-sbom` artifact handoff, assembly script,
   provenance attestation, `gh attestation verify` gate, and draft release
   attachment of `pgrust-<version>-source.cdx.json`; record the run URL and
   asset SHA-256 in `RELEASE_CHECKLIST.md`/`docs/release/supply-chain-baseline.md`.
   Do not publish a GA release or claim the hosted gate passed until this
   succeeds.
2. **Pin all remaining Actions by commit SHA** (`actions/checkout`,
   `actions/upload-artifact`, `actions/download-artifact`,
   `Swatinem/rust-cache`, `dtolnay/rust-toolchain`) and enable Dependabot/
   Renovate for Actions + Cargo.
3. **Generate the container SBOM/provenance** once Docker publish/digest
   automation exists: scan the immutable image digest with pinned syft 1.58.0,
   attach it alongside the source SBOM, record the image digest in the release
   manifest, and add buildx `--provenance=true --sbom=true` if adopted.
4. **Decide SBOM scope/output semantics:** keep `--target all` or generate
   per-platform target SBOMs; add an all-features inventory SBOM aligned with
   `deny.toml`; document the dev/cfg-dependency superset behavior and consider
   post-processing/tool upgrade if exact shipped-graph filtering is required.
5. **Close reproducibility/license gaps:** fix workspace path remapping or
   deterministic post-processing for local/workflow runs, include
   `Cargo.lock`/tool versions/`SOURCE_DATE_EPOCH` in metadata/provenance, and
   run the reviewed license inventory using cargo-cyclonedx license
   expressions (not syft's sparse license output).
6. **Keep the GA policy honest:** SBOM attachment and provenance are now
   required by the workflow for all tags, but the hosted tag run, macOS
   Developer ID signing/notarization, container SBOM/provenance, glibc x86_64
   validation, and the remaining W1 release gates are still open GA blockers.

## 9. W93 release SBOM attachment and provenance workflow support (2026-12-22)

W93 implemented the SBOM attachment and provenance attestation gaps in
workflow/script configuration and validated them locally. **No tag was
created, no release was published, and no hosted GitHub Actions run was
executed**; treat this as reviewed workflow code with local validation, not
as hosted release evidence.

### 9.1 Workflow changes (`.github/workflows/release.yml`)

- **Policy:** source SBOM generation/validation/attachment and provenance
  attestation are now **required for every release tag** (prerelease and GA).
  The optional `vars.ENABLE_SBOM` gate, `continue-on-error`, and
  `experimental-sbom` artifact name were removed; the workflow no longer
  consults `vars.ENABLE_SBOM`. Failure to generate/validate the SBOM, upload/
  download it, attest the exact subjects, or verify attestations fails the
  workflow before a draft release is created.
- **`supply-chain` job:** installs pinned `cargo-cyclonedx 0.5.10`, verifies
  `cargo cyclonedx --version`, runs
  `scripts/release/generate_sbom.sh --mode cargo-cyclonedx --local --repo
  "$GITHUB_WORKSPACE" --version "$VERSION" --source-date-epoch
  "$SOURCE_DATE_EPOCH" --output target/sbom/pgrust-${VERSION}-source.cdx.json`,
  checks the file is non-empty, records its SHA-256 in the step summary, and
  uploads artifact `source-sbom` with `if-no-files-found: error` (14-day
  retention). The old TODO SBOM/provenance waiver step was removed.
- **`attest` job (new, least privilege):** `needs: [preflight, supply-chain,
  build-linux, build-macos]`; permissions `contents: read`,
  `id-token: write`, `attestations: write` only. It downloads `release-*`
  platform artifacts plus `source-sbom`, runs
  `scripts/release/assemble_release_assets.sh --version ... --tag ...
  --commit ... --dist-dir dist/release --sbom <source-sbom> --lockfile
  Cargo.lock --platform linux-x86_64 --platform linux-aarch64 --platform
  macos-arm64`, verifies the exact 12 subject paths exist, runs pinned
  `actions/attest-build-provenance@4d101475d8b20a2381f78447822ac1eab6504dd8`
  (v4.2.2) with explicit `subject-path` entries for all three platform
  tarballs, their `.sha256` sidecars and `BUILD_INFO.json`, the source SBOM,
  `SHA256SUMS`, and `MANIFEST.txt`, uploads the attestation bundle as
  workflow artifact `release-attestation-bundle`, and uploads the assembled
  `dist/release` directory as `release-bundle` (`if-no-files-found: error`).
- **`release` job:** permissions `contents: write` plus `attestations: read`
  only; downloads `release-bundle`, re-runs
  `scripts/release/assemble_release_assets.sh --verify-only ...` to prove
  checksums/manifest/SBOM are byte-identical, verifies every one of the 12
  subject paths with `gh attestation verify <subject> --repo
  "$GITHUB_REPOSITORY" --signer-workflow
  "$GITHUB_REPOSITORY/.github/workflows/release.yml" --source-digest "$COMMIT"
  --source-ref "refs/tags/$TAG"` (fail closed), then creates the draft release
  with tarballs, sidecars, `BUILD_INFO.json`, `pgrust-<version>-source.cdx.json`,
  `SHA256SUMS`, and `MANIFEST.txt`. It checks the SBOM file is present before
  calling `gh release create`.
- **Unchanged gaps:** Docker image/container SBOM/provenance remains a
  documented TODO in the workflow comments; macOS signing/notarization,
  Linux x86_64 validation, and hosted execution remain blockers.

### 9.2 Scripts added

- [`scripts/release/assemble_release_assets.sh`](../../scripts/release/assemble_release_assets.sh)
  — bash 3.2-compatible wrapper with embedded stdlib Python3 validation:
  validates version/tag/commit, expected platform tarballs, `.sha256`
  sidecars, `BUILD_INFO.json` identity/clean state, SBOM JSON (CycloneDX 1.5,
  `main_main` root, `cargo-cyclonedx 0.5.10`, non-empty components), optional
  `Cargo.lock` component coverage, then deterministically writes aggregate
  `SHA256SUMS` (tarballs + SBOM) and `MANIFEST.txt` (commit, `Cargo.lock`
  SHA-256, SBOM SHA-256/size/format/generator/component counts, platform
  rows, attachment note). `--verify-only` recomputes both files and requires
  byte-for-byte equality without writing. Fails closed on missing/malformed/
  tampered inputs. `--help` documents all options.
- [`scripts/release/test_assemble_release_assets.sh`](../../scripts/release/test_assemble_release_assets.sh)
  — offline fixture test covering deterministic assembly, `--verify-only`,
  and fail-closed rejection of tampered tarball/sidecar/BUILD_INFO/SBOM/
  MANIFEST, missing platform tarball, missing source SBOM, and usage errors.
  W108 updated the fixtures for the `BUILD_INFO.json` binaries/layout
  contract (`postgres`, `initdb`, `psql`, `pg_controldata`); W117 extended
  them to `pg_checksums` and added negative tests for a missing
  `pg_checksums` binary/layout entry; W120 extended them to `pg_waldump` and
  added negative tests for a missing `pg_waldump` binary/layout entry (offline
  test and synthetic fixture packaging locally validated; hosted workflow
  still unexecuted). The aggregate release subject list is
  unchanged (12 subjects: tarballs, `.sha256` sidecars, `BUILD_INFO.json` per
  platform, source SBOM, `SHA256SUMS`, `MANIFEST.txt`); `pg_controldata`,
  `pg_checksums`, and `pg_waldump` ship inside each tarball rather than as
  separate release assets.

### 9.3 Local validation performed

- `ruby -ryaml -e 'YAML.load_file(".github/workflows/release.yml")'` — PASS.
- `actionlint .github/workflows/release.yml` (actionlint 1.7.12) — PASS.
- `bash -n scripts/release/assemble_release_assets.sh
  scripts/release/test_assemble_release_assets.sh` — PASS (macOS bash 3.2.57).
- `shellcheck scripts/release/assemble_release_assets.sh
  scripts/release/test_assemble_release_assets.sh` (shellcheck 0.12.0) — PASS.
- `scripts/release/assemble_release_assets.sh --help` and
  `scripts/release/test_assemble_release_assets.sh` — PASS
  (`test_assemble_release_assets: OK`).
- Extracted all 31 `run:` scripts from `.github/workflows/release.yml`:
  `bash -n` and `shellcheck -s bash` — PASS.
- `scripts/ci/verify-all.sh --lane script-lint` — PASS (`bash -n` 100
  scripts, `shellcheck` 25 scripts in `scripts/{ci,ops,replication,soak,bench,release}`
  + `deploy`, workflow YAML parse 9 files via ruby, actionlint local binary,
  `py_compile` 116 Python files).
- `python3 scripts/ci/check_doc_paths.py` — PASS (74 files, 3,354 citations:
  3,200 exist, 154 allowlisted, 0 missing).
- `python3 scripts/ci/security_ratchet.py --check` — PASS (4,440 files in
  942 crates, no crate/metric exceeds baseline).
- `git diff --check` — PASS.
- **Not performed:** hosted GitHub Actions tag/dispatch run, actual
  `actions/attest-build-provenance` OIDC/Sigstore attestation, `gh attestation
  verify` against a real run, SBOM attachment to a real draft release, or
  container SBOM generation.

### 9.4 Remaining GA blockers after W93

1. Hosted draft tag run evidence for the full workflow (including SBOM,
   attestation, verification, and draft release asset list); no hosted run
   exists yet.
2. Existing Actions pinned by major tags (only the new attestation action is
   SHA-pinned); Dependabot/Renovate and repository tag protection/protected
   release environment remain TODO.
3. Container SBOM/provenance and Docker multi-arch publish/digest recording.
4. macOS Developer ID signing + notarization; Linux x86_64 build/glibc/smoke
   validation; remaining W1 proof/verification/sanitizer gaps.
5. SBOM reproducibility path remap, all-features inventory SBOM, license
   review, and full CycloneDX schema validation.

## 10. W157 current-tree local dry-run source SBOM (2026-12-23)

Local Docker validation on branch `swarm/w157-local-release-dryrun` at clean
commit `43a5936828ebf478f5c0d503d2e293335644fa85` (outside hosted Actions,
which is disabled with `HTTP 422`). `scripts/release/generate_sbom.sh
--mode cargo-cyclonedx --local --repo <checkout> --version 0.4-beta
--source-date-epoch 1797991189 --output ...` ran with pinned
`cargo-cyclonedx 0.5.10` (installed with `cargo install --locked
cargo-cyclonedx --version 0.5.10` into an isolated Cargo cache; container
source mounted read-only; throwaway workspace copy in `/tmp`). Validation
passed: CycloneDX 1.5, root `main_main 0.1.0`, 1,046 components (916
path/workspace + 130 registry), 148 licensed, all 1,046 in `Cargo.lock`
(1,161 packages, SHA-256
`eca614ee89e6023e83eb31ac839071bec1a7ecb9c5e53acf0c2de243c0bbf823`).
Generated `pgrust-0.4-beta-source.cdx.json`: 1,942,100 bytes, SHA-256
`b5845a3f5891006f2129aca3dcc3e009ca88cb30f8401482730d54bfe896d526`.
`scripts/release/assemble_release_assets.sh` copied it into the dry-run bundle,
listed it in `SHA256SUMS`/`MANIFEST.txt`, and `--verify-only` plus rerun
determinism passed; no attestation was generated. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w157-release/`
(`sbom/`, `assembly/release/`, `logs/sbom-generate.log`,
`logs/assemble-verify.log`). Not performed: hosted workflow dispatch, syft
inventory scan, container SBOM, signing/attestation — see
[`release-artifact-validation.md`](release-artifact-validation.md) §9.


## 11. W160 current-tree local dry-run source SBOM for Linux x86_64 artifact (2026-12-23)

Local Docker validation on branch `swarm/w160-x86-release` at clean commit
`f781be701d7086bc59bc558d45647dec6be47368` (current main including
W155–W157), outside hosted Actions (disabled with `HTTP 422`). Because the
source SBOM is target-independent, `scripts/release/generate_sbom.sh --mode
cargo-cyclonedx --local --repo <checkout> --version 0.4-beta
--source-date-epoch 1798007388 --output ...` reused the pinned
`cargo-cyclonedx 0.5.10` tool and isolated Cargo cache from W157 while the x86_64
dist build ran under `--platform linux/amd64`. Validation passed: CycloneDX
1.5, root `main_main 0.1.0`, 1,046 components (916 path/workspace + 130
registry), 148 licensed, all 1,046 present in `Cargo.lock` (1,161 packages,
SHA-256
`eca614ee89e6023e83eb31ac839071bec1a7ecb9c5e53acf0c2de243c0bbf823`).
Generated `pgrust-0.4-beta-source.cdx.json`: 1,942,100 bytes, SHA-256
`bae53c94efb64576fa5887cb88c38eb6f3d0d336952ec6b2f16685ef6afe07e7`.
`scripts/release/assemble_release_assets.sh` copied it into the x86_64
dry-run bundle (`SHA256SUMS` and `MANIFEST.txt` include it; deterministic
rerun and `--verify-only` passed); no signature/attestation was generated.
Evidence under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w160-x86/`
(`sbom/`, `logs/sbom-generate.log`, `logs/assemble-verify.log`). Not
performed: hosted workflow dispatch, syft inventory scan, container SBOM,
signing/attestation, and macOS build/smoke — see
[`release-artifact-validation.md`](release-artifact-validation.md) §10.

## 12. W162 syft inventory and release-artifact scans (2026-12-23)

Reran pinned `syft 1.58.0` locally on current tree (`swarm/w162-supplychain-audit`
based on main `04a139e287`; `Cargo.lock` SHA-256
`eca614ee89e6023e83eb31ac839071bec1a7ecb9c5e53acf0c2de243c0bbf823`, 1,161
packages = 949 path/workspace + 212 crates.io + 0 git), repo/artifacts mounted
read-only, host `~/.cargo` untouched, evidence under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w162-supplychain/`. Hosted
GitHub Actions remains disabled (`HTTP 422`); no tag/release/signing/
attestation or container image build/publish was performed.

### 12.1 Inventory scan via validated script

Image: `anchore/syft@sha256:1be4f32a53fdf0e20751603b88a26853044648089a017cc5cad7f5778a9fda03`
(syft 1.58.0, BuildDate `2026-12-16T19:32:41Z`, GitCommit
`0849d9ac0695f61ecbfa508ae7371db90d35ddea`, linux/arm64, Go 1.27.5,
SchemaVersion 16.1.13).

```bash
scripts/release/generate_sbom.sh --mode syft --version 0.4-beta \
  --output /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w162-supplychain/out/pgrust-0.4-beta-inventory.cdx.json
```

Exited **0** in **7.921 s**, printed `SBOM validation OK (syft)`:

- Output `out/pgrust-0.4-beta-inventory.cdx.json`: CycloneDX 1.7 JSON,
  20,781,834 bytes, SHA-256
  `20ccb7233d5b2f1024cc2e0b270231a3cc4e467ea5916f520f11bbcb4b4ca727`.
- Root component `pgrust 0.4-beta`; generator `syft 1.58.0`; **17,234
  components** (1,710 unique name/version), **2 licensed**, all
  **1,161/1,161** root `Cargo.lock` packages covered.
- Scope is a whole-checkout superset, not the shipped graph: 14,024 entries
  have no purl and 3,210 have purl (`3,153 pkg:cargo`, `55 pkg:github`
  GitHub Actions, `2 pkg:vcpkg`); 549 unique name/version pairs are outside
  the root lock (nested proof/fixture workspace crates at other versions or
  `0.0.0`, plus Actions/other ecosystems). Syft licensed output remains
  sparse (2); use cargo-cyclonedx license expressions for review.

### 12.2 Cross-check of existing source SBOMs

Without modifying prior W157/W160 evidence, both source SBOMs revalidated
against the current 1,161-package `Cargo.lock`: CycloneDX 1.5, root
`main_main 0.1.0`, 1,046 components (916 path/workspace + 130 registry), 148
licensed, all 1,046 present in the lock. SHA-256:
`b5845a3f5891006f2129aca3dcc3e009ca88cb30f8401482730d54bfe896d526`
(W157 aarch64) and
`bae53c94efb64576fa5887cb88c38eb6f3d0d336952ec6b2f16685ef6afe07e7`
(W160 x86_64). No re-generation script change was needed.

### 12.3 Real release-artifact scans

Scanned W157 aarch64 and W160 x86_64 release tarballs with the same pinned
syft image (`--select-catalogers=-file`, `--source-name
pgrust-release-artifact --source-version 0.4-beta`, artifacts read-only;
archive extraction required container root for writable `/tmp`, not a script
issue since the script's syft mode scans directories without that flag):

| Target | Output | Components | Result |
| --- | --- | --- | --- |
| W157 aarch64 tarball extracted tree | `out/syft-archive-results/w157-arm64-extracted.cdx.json` | 0 | exit 0, 3 s, CycloneDX 1.7, 440 B, SHA-256 `bf789cd022a12d160a63de1ccc94813f502b02747a982eb90da31881ffa5bf1d` |
| W160 x86_64 tarball extracted tree | `out/syft-archive-results/w160-x86-extracted.cdx.json` | 0 | exit 0, 3 s, CycloneDX 1.7, 440 B, SHA-256 `79bd116a7bbfb59809a9ec1083296267ed457dea992cdf0477e6aaea6c24cf46` |
| W160 x86_64 tarball archive | `out/syft-archive-results/w160-x86-tarball.cdx.json` | 0 | exit 0, 4 s, CycloneDX 1.7, 439 B, SHA-256 `2ed65d8b5292af7a0c01fdf9592cf11320cdaf0a3fac3b277d94bb095deddd02` |

Tarball SHA-256s verified unchanged before scanning (`05eceb3ac14a...` W157,
`4212f691b306...d855c` W160); evidence README at
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w162-supplychain/README.md`.

**Finding:** stripped binary-only release tarballs contain no OS package
database or embedded package metadata recognized by syft 1.58.0, so syft
reports 0 components. The source SBOM remains the shipped-dependency source
of record; W168 locally generated a container-image SBOM from locally built
OCI archives (see §13), while scanning the eventual registry-published
immutable digest and attaching/attesting the container SBOM still requires
Docker publish; `generate_sbom.sh` needs no fix. Hosted Actions execution,
container SBOM/provenance publish, Docker publish/digests, and macOS
signing/notarization remain GA blockers.

## 13. W168 container image SBOM validation (2026-12-23)

Local Docker validation on branch `swarm/w168-container-release` based on
current main commit `f1f6ea6c2e23d1c32b43e26bc33e9bb0c806820b` (clean base;
binary artifacts built from that commit; `Cargo.lock` SHA-256
`eca614ee89e6023e83eb31ac839071bec1a7ecb9c5e53acf0c2de243c0bbf823`, 1,161
packages). No registry push, tag, release, signature, or provenance
attestation was created; hosted Actions remains disabled (`HTTP 422`).
Evidence under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/`.

### 13.1 Container images scanned

`scripts/release/build_container_image.sh` packaged the freshly built
six-binary dist tarballs for Linux aarch64 and x86_64 into local images on
digest-pinned `postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`
(PostgreSQL 18.7-1.pgdg13+5, Debian 13.8) with non-root `USER postgres` and
OCI `rewrite-timestamp=true`. The canonical OCI archives were scanned
read-only with pinned:

```
anchore/syft@sha256:1be4f32a53fdf0e20751603b88a26853044648089a017cc5cad7f5778a9fda03
# syft 1.58.0, linux/arm64; syft outputs CycloneDX 1.7 JSON
```

Command (same shape for each arch):

```bash
scripts/release/generate_container_sbom.sh \
  --archive /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/image/arm64/pgrust-0.4-beta-linux-aarch64.oci.tar \
  --archive-format oci --version 0.4-beta \
  --output /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/sbom/pgrust-0.4-beta-container-linux-aarch64.cdx.json \
  --source-sbom /Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/sbom/pgrust-0.4-beta-source.cdx.json
```

The script runs syft in Docker as the host uid with `--tmpfs /tmp` (mode
1777) and `--select-catalogers=-file`, validates CycloneDX JSON/tool
version/root component/non-empty OS package set, and compares optional
source SBOM coverage.

### 13.2 Results

| Arch | Image OCI archive SHA-256 | Container SBOM file | Bytes | SBOM SHA-256 | Components |
| --- | --- | --- | ---: | --- | ---: |
| aarch64 | `083f74d12a7764913daa4cf8e8e8838bfb6ef753462ad2439996212587fba9c1` | `sbom/pgrust-0.4-beta-container-linux-aarch64.cdx.json` | 400,105 | `3fc83d0dec82d644e9c796561908024905d5bd25443ae20285e4c6d0b7fda86f` | 153 |
| x86_64 | `151fbc711ae9ba48eb5f3a4b19fbdcab7f7242cd400a15c3ac971f97a348c53c` | `sbom/pgrust-0.4-beta-container-linux-x86_64.cdx.json` | 399,774 | `14ed985fe613b521821ab39b96b095ac38fe4f4eb80e2c7ff3a3737d84bd6670` | 153 |

Both SBOMs validate as:

- CycloneDX 1.7 JSON, generator `syft 1.58.0`, root component
  `pgrust 0.4-beta` (`type: container`).
- **153 components**: **148 `pkg:deb` Debian OS packages** (postgresql-18/
  client/runtime packages from the base), 1 operating-system component
  (`debian 13.8`), and 4 Go library components (`gosu`/`github.com/tianon/gosu
  v1.20.0`, `github.com/moby/sys/user v0.4.1`, `golang.org/x/sys v0.1.0`,
  `stdlib go1.24.6`).
- `pgrust` binary package components: **not identified by syft** (stripped
  Rust ELF binaries without cargo-auditable metadata; known gap, reported
  honestly by the script). Identity/version is in the SBOM root component,
  OCI labels (`org.opencontainers.image.version/revision/created` and
  `dev.pgrust.build.*`), and `/usr/share/doc/pgrust/BUILD_INFO.json`.
- No `pgrc` Rust dependency components are expected in the container SBOM;
  the source SBOM is the dependency graph of record.

Source SBOM comparison (freshly generated on current commit
`f1f6ea6c2e` with `cargo-cyclonedx 0.5.10` inside the pinned arm64 builder,
`logs/source-sbom-generate.log`, 27 s):

- `sbom/pgrust-0.4-beta-source.cdx.json`: CycloneDX 1.5, root
  `main_main 0.1.0`, **1,046 components** (916 path/workspace + 130
  registry), 148 licensed, all 1,046 present in 1,161-package `Cargo.lock`;
  1,942,100 bytes, SHA-256
  `909f50e74935b1a411dab65d6743da048824daf51d1c1a399e8c363173527a7a`.
- Overlap with container SBOM `(name, version)` pairs: **0** (expected:
  Rust workspace/registry crates vs Debian OS packages/client tools).
  Component counts differ by design; neither SBOM replaces the other.

### 13.3 Caveats and remaining blockers

- Syft 1.58.0 output includes a per-run `serialNumber` UUID and metadata
  timestamp, so container SBOM bytes/SHA-256 change between runs (verified
  rerun in `logs/arm64-container-sbom-rerun.log`: component set identical
  (153 components, 148 OS packages), serial/timestamp changed, rerun hash
  `be689b52c7ecf1b703031a25fcce8c4d6250e03b9946a29907aa6fbf24e2c11e`, stored
  file `3fc83d0d...b7fda86f`). The stored file hash is recorded above;
  component inventory is stable.
- Only local OCI archives were scanned; the eventual registry-published
  immutable digest is not yet built/pushed, and container SBOM upload,
  signing, attestation (`actions/attest-build-provenance` or cosign), and
  `gh attestation verify` were not performed.
- Hosted Actions remains disabled (`HTTP 422`); no workflow run evidence.
  x86_64 image/SBOM was built/scanned on an arm64 Docker host (x86_64 image
  smoke under emulation; syft scanning archive layers is arch-independent).
- Version 18.7 base image client/superstructure vs pgrust's reported
  PostgreSQL 18.6 compatibility is documented in
  [`release-artifact-validation.md`](release-artifact-validation.md) §12;
  decide/pin base policy before GA.
