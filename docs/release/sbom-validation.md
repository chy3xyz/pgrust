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
`MANIFEST.txt`, and did **not** sign/attest an SBOM. The optional workflow step
remains non-blocking, artifact-only, and explicitly **not** a GA gate. SBOM
attachment, signing/provenance attestations, and container SBOM generation
remain GA blockers; see §7.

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

## 6. Release workflow changes

`.github/workflows/release.yml` changes are limited to the optional SBOM step,
its artifact upload, and the related comments:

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

1. **SBOM attachment to GitHub Release:** not implemented. Release job TODO
   still does not download the SBOM artifact, include its SHA-256 in
   `MANIFEST.txt`/`SHA256SUMS`, or attach
   `pgrust-<version>-source.cdx.json` to the draft release. Non-prerelease
   tags still fail closed on this gap.
2. **Signing / provenance / Sigstore attestations:** absent. No `id-token:
   write`/`attestations: write` job, no pinned `actions/attest-build-provenance`
   or cosign, no signed in-toto/SLSA provenance for tarballs or SBOM.
   Verification commands and protected `release` environment/secrets are
   still TODO; Actions remain pinned by major tags, not commit SHAs.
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
   and `SOURCE_DATE_EPOCH` in release provenance metadata.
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
8. **Hosted workflow evidence:** optional SBOM step is unexecuted on Actions;
   first run with `vars.ENABLE_SBOM=true` must confirm runner cargo-cyclonedx
   install, script local mode timeout/output, artifact path, and record the
   run URL/artifact digest.

## 8. Next steps

1. **Attach the validated source SBOM** after a draft release is built:
   download the `experimental-sbom` artifact in the release job (if
   `vars.ENABLE_SBOM=true`), add
   `pgrust-<version>-source.cdx.json` + its SHA-256 to `SHA256SUMS`/
   `MANIFEST.txt`, upload it to the draft release, and make it required for
   non-prerelease tags only after a hosted draft test passes.
2. **Add provenance and signing** with minimal permissions
   (`id-token: write`, `attestations: write`, `contents: read` for the
   attestation job), pin all Actions by commit SHA, attest tarballs + SBOM
   (`actions/attest-build-provenance`/cosign keyless), and document
   `gh attestation verify`/`cosign verify-blob` commands.
3. **Generate the container SBOM** once Docker publish/digest automation
   exists: scan the immutable image digest with pinned syft 1.58.0, attach
   it alongside the source SBOM, record the image digest in the release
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
6. **Run a draft hosted workflow** with `vars.ENABLE_SBOM=true` (after action
   SHA pinning) and record evidence/artifact hash in `RELEASE_CHECKLIST.md`
   and `docs/release/supply-chain-baseline.md`; keep `vars.ENABLE_SBOM` unset
   for production tags until attachment/signing gates are real.
