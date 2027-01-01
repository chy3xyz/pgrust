# Release artifact validation (Linux aarch64/x86_64 + macOS arm64 local evidence)

Status: local validation evidence for the release scaffold, 2026-12-22
(W57). This records what was actually run on Linux **aarch64** against commit
`40a2cf0bfdd15d945582c04df3beb1d235bc6f1d`: `scripts/release/build_release.sh`
packaging, unpacked tarball live smoke, a `release`-profile build with
`--features main_main/full`, and Dockerfile/runtime-image validation. It is
local Docker/manual evidence, not a GitHub Actions run: the tag-triggered
`.github/workflows/release.yml` is still unexecuted (it needs a pushed `v*`
tag or a dispatch from a tag ref). Linux **x86_64**, macOS signing/notarization,
container SBOM/provenance, and Docker publish automation remain
unvalidated/blocking as listed at the end. W93 (2026-12-22) added locally
validated source-SBOM attachment + provenance attestation steps to the
workflow config (see [`sbom-validation.md`](sbom-validation.md) §9), still
with no hosted run evidence.

**W108/W117/W120 update (2026-12-23):** release packaging now stages
`bin/pg_controldata` (W108), `bin/pg_checksums` (W117), and `bin/pg_waldump`
(W120) alongside `postgres`, `initdb`, and `psql`; `build_release.sh`,
`.github/workflows/release.yml`, `assemble_release_assets.sh`, and
`test_assemble_release_assets.sh` were updated and locally validated with
synthetic fixture binaries/share only (no full `dist` build, no real release
tarball rebuild, no hosted workflow run). All tarball measurements below are
historical W57/W60 evidence from before `pg_controldata`, `pg_checksums`, and
`pg_waldump` were added (three binaries, 885 checksummed files) and are not
measurements of the new six-binary tarball. The W57 tarballs also lack
`bin/pg_controldata`, `bin/pg_checksums`, and `bin/pg_waldump` and therefore
cannot be validated by the updated `assemble_release_assets.sh`
`BUILD_INFO.json` binaries/layout check.

**W260 update (2026-12-31):** release packaging now also stages the operator
payload `scripts/ops/`, `deploy/`, and `docs/runbooks/`, normalizes payload
modes (0755 dirs/executables, 0644 other files), rejects payload symlinks and
missing required preflight/systemd/backup/runbook files, and records
`payload_dirs` plus the new `layout` in `BUILD_INFO.json`. `assemble_release_assets.sh`,
`build_container_image.sh` fixtures, `smoke_release_tarball.sh` (including both
inline `.github/workflows/release.yml` smoke copies), `release-dry-run.yml`,
and the release fixture tests were updated. New
`scripts/release/test_build_release.sh` exercises an offline temporary fixture
git repo copied from the real payload dirs with synthetic binaries/share
(tar layout, payload file counts/bytes/modes, in-tarball SHA256SUMS
verification, BUILD_INFO payload_dirs/layout, packaged preflight `--help` and
default tarball `deploy/` resolution, absence of official PG18 tools,
byte-identical rerun, missing/symlink payload negatives). **No real full dist
tarball was rebuilt under the W260 layout, no new tarball was uploaded or
smoke-tested, and no hosted workflow ran.** All W57/W157/W160/W166 tarball
measurements below are pre-W260 six-binary artifacts without the operator
payload and are not measurements of the new tarball; W260's own evidence is
offline fixture packaging/assembly/lint tests only. **W261 update
(2026-12-31):** W261 then performed a real full local macOS arm64 `dist`
rebuild + W260-layout packaging + packaged live smoke on clean `32d7a0a702`
(§13), and W262 then performed local Linux aarch64/x86_64 real `dist`
rebuilds + packaging + SBOM/assembly + packaged live smoke of the W260 layout
(§14). Hosted runs remain pending. Official PostgreSQL 18 client/server/backup
tools remain outside the tarball.

W117 local validation (2026-12-23): `bash -n` + `shellcheck` on
`scripts/release/{build_release,assemble_release_assets,test_assemble_release_assets}.sh`,
`actionlint` on `.github/workflows/release.yml`,
`scripts/release/test_assemble_release_assets.sh` (including new negative
cases for a `BUILD_INFO.json` missing `pg_checksums` in binaries/layout),
synthetic `build_release.sh` packaging from temporary fixture binaries/share
with a `--bin pg_checksums=PATH` override (verified tar listing, internal
`SHA256SUMS`, `BUILD_INFO.json` binaries/layout, and `MANIFEST.txt`), and a
missing-`pg_checksums` fixture rejected with
`pg_checksums binary not found`. Also ran `scripts/ci/verify-all.sh --lane
script-lint`, `check_doc_paths.py`, `security_ratchet.py --check`,
`cargo test --locked --offline -p pg_checksums_cli` (24 tests), and
`git diff --check`. No full `dist` build, no real tarball rebuild, and no
hosted workflow run.

W120 local validation (2026-12-23): `bash -n`, `shellcheck`, and `actionlint`
on the updated release scripts/workflow; `test_assemble_release_assets.sh`
(including new negative cases for a `BUILD_INFO.json` missing `pg_waldump` in
binaries/layout); synthetic `build_release.sh` packaging from temporary
fixture binaries/share verifying the six-binary tar listing, internal
`SHA256SUMS`, `BUILD_INFO.json` binaries/layout, and `MANIFEST.txt`; a
missing-`pg_waldump` fixture rejected with `pg_waldump binary not found`;
`test_preflight_upgrade.sh` (new optional tool availability/version cases,
explicit missing-tool FAILs, updated checksum-disabled warning); and
`scripts/ops/preflight_upgrade.sh` run on a live Linux pgrust data directory
with packaged `pg_checksums`/`pg_waldump` detected as PASS (warnings only,
exit 0; `pg_controldata` was absent from the W109 artifact so the built-in
CRC32C probe ran). Live pgrust data-directory results using the W109 Linux
aarch64 artifact (`7b966c5883`) plus `pg_checksums`/`pg_waldump` built from
the W120 checkout in the Debian 12 container: fresh `initdb` `pg_checksums
--check -D <data>` PASS (950 files, 2875 blocks, 0 bad, data checksum version
1); after starting the server, inserting heap rows and a `pgrcolumnar` table,
and cleanly shutting down, `pg_checksums --check` FAILED with `could not read
block 0 in file ".../base/5/pgrc_<oid>/rowid": read 16 of 8192`;
`pg_waldump -p <data>/pg_wal <first-segment> --limit 1` exited 0 with an
`rmgr: XLOG` record, `--stats --limit 25` exited 0 with `WAL statistics
between`/`Total` (including `pgrc` in full stats), while unbounded to-end
`--stats` printed the complete table then exited 1 with `invalid record
length ... got 0` at the zeroed WAL tail (release smoke therefore uses
bounded `--limit` reads). Local evidence was saved outside the repository
under `pgrust-linux-artifacts/w120-live-validation`. No full `dist` build,
no real release tarball rebuild, and no hosted workflow run.

Related documents:

- [`docs/release/process.md`](process.md) — release runbook, artifact matrix,
  packaging/verification commands, blockers.
- [`docs/release/supply-chain.md`](supply-chain.md) — supply-chain plan,
  reproducibility, signing, SBOM/provenance.
- [`scripts/release/build_release.sh`](../../scripts/release/build_release.sh)
  — tarball/checksum/build-metadata packager.
- [`Dockerfile`](../../Dockerfile), [`docker/entrypoint.sh`](../../docker/entrypoint.sh)
  — fork image and pgrust entrypoint.
- [`docs/production/full-feature-build-results.md`](../production/full-feature-build-results.md)
  — W48 `fast-profile` `main_main/full` build and live drill results.
- [`RELEASE_CHECKLIST.md`](../../RELEASE_CHECKLIST.md) — operator checklist.

## 0. Environment

| Item | Value |
|---|---|
| Host | macOS arm64, Docker 29.8.2 (OrbStack) |
| Container image | `rust:1.96-bookworm` (`rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`) |
| Container OS / libc | Debian GNU/Linux 12 (bookworm), glibc 2.36 (`Debian GLIBC 2.36-9+deb12u14`), kernel `7.2.12-orbstack-00394-gbecdd6130068` aarch64 |
| Container resources | 18 CPUs, 31 GiB RAM |
| Rust | `rustc 1.96.0 (ac68faa20 2026-05-25)`, `cargo 1.96.0 (30a34c682 2026-05-25)` (installed via `rustup toolchain install 1.96.0 --profile minimal --component rustfmt,clippy` to match `rust-toolchain.toml`) |
| C toolchain / tools | `gcc 12.2.0` (`12.2.0-14+deb12u1`), GNU `ld 2.40`, GNU `tar 1.34`, `gzip`, `perl 5.36.0`, `python3` |
| apt build deps | `build-essential pkg-config libre2-dev libssl-dev python3 procps ca-certificates perl` |
| Cargo cache | Host `~/.cargo/registry` and `~/.cargo/git` mounted **read-only** into `/usr/local/cargo/{registry,git}` (image's own `/usr/local/cargo/bin` kept; no host `~/.cargo/bin`); build used `--locked --offline` |
| Artifact source (fast-profile) | Read-only W48 artifact `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/full-fast-profile/` (compiled 2026-12-22, `fast-profile`, `main_main/full`) |
| Saved validation artifacts | `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/release-validation/` (outside the repo, not committed) |

## 1. Packaging script validation (`build_release.sh`)

### 1.1 Fast-profile full-feature artifact

The W48 `fast-profile` `main_main/full` binaries and staged share tree were
packaged from the clean worktree (dirty check enabled, no `--allow-dirty`):

```sh
docker run --rm \
  -v /Users/nx3/ws_outrepo/pgrust-wt/w57-release-artifact:/repo \
  -v /Users/nx3/ws_outrepo/pgrust/.git:/Users/nx3/ws_outrepo/pgrust/.git:ro \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/full-fast-profile:/artifact:ro \
  -v /Users/nx3/ws_outrepo/pgrust-linux-artifacts/release-validation/tarball-fast-profile:/out \
  -w /repo rust:1.96-bookworm bash -c "
    scripts/release/build_release.sh --version 0.4-beta \
      --commit 40a2cf0bfdd15d945582c04df3beb1d235bc6f1d \
      --target aarch64-unknown-linux-gnu --platform linux-aarch64 \
      --bin-dir /artifact --share-dir /artifact/share --out-dir /out \
      --profile fast-profile --features main_main/full \
      --rustc 'rustc 1.96.0 (ac68faa20 2026-05-25)' \
      --cargo 'cargo 1.96.0 (30a34c682 2026-05-25)'
  "
```

Result: **PASS**.

| Output | Size / value |
|---|---|
| `pgrust-0.4-beta-linux-aarch64.tar.gz` | 44,562,486 bytes (~42.5 MiB) |
| Tarball SHA-256 | `4bb124543f16e9ec52fd5684b3c84866c904cf076304c027bbf8999d1ff04d66` |
| `.tar.gz.sha256` sidecar | `<sha256>  pgrust-0.4-beta-linux-aarch64.tar.gz`; verified with `sha256sum -c` |
| `pgrust-0.4-beta-linux-aarch64.BUILD_INFO.json` | 575 bytes, copied out of the tarball; `dirty: false`, commit/target/platform/profile/features/rustc/cargo/source epoch complete |
| Aggregate `SHA256SUMS` | 1 line for the tarball; verified |

Tarball layout/checks:

- Single top-level directory `pgrust-0.4-beta-linux-aarch64/`; 913 tar members
  = 885 checksummed payload files + `SHA256SUMS` + 27 directories.
- Top level: `README.md`, `LICENSE`, `NOTICE`, `ACKNOWLEDGEMENTS.md`,
  `CHANGELOG.md`, `BUILD_INFO.json`, `SHA256SUMS`, `bin/{postgres,initdb,psql}`,
  `bin/share/` (876 files, 48 staged extension `.control` files,
  `postgres.bki`, `timezone/`, `extension/`, `tsearch_data/`).
- Internal `SHA256SUMS` verified with `sha256sum -c`: 885 files OK.
- Modes: 3 binaries `0755`; 883 files `0644` (882 non-binary payload files +
  `SHA256SUMS`); directories `0755`. Owner/group normalized to `0/0` (`root/0`
  in GNU tar headers).
- No symlinks or special files; no junk/build/secret matches (`.log`,
  `.DS_Store`, `target`, `.git*`, `*.o`, `*.rlib`, `*.so`, `*secret*`,
  `*.pem`, `*.key` all zero hits).
- Mtimes normalized to `SOURCE_DATE_EPOCH` `1797925754`
  (`2026-12-22T07:49:14Z`); tarball built with GNU tar
  `--format=ustar --sort=name --numeric-owner` and `gzip -n -9`.
- Binary SHA-256 inside the tarball matched the W48 artifact:
  `postgres` `d01825e0...c5851` (114,945,360 bytes), `initdb`
  `fc48998e...17906` (4,632,512 bytes), `psql` `cba36f45...d6a26`
  (5,229,016 bytes).
- Extracted tree ~125 MB (`du -sh`).

Determinism/portability checks:

- Re-running the same packaging command into a second directory (also passing
  `--version v0.4-beta` to exercise leading-`v` stripping) reproduced the same
  `BUILD_INFO.json` and a **byte-identical** tarball (`cmp` OK, same SHA-256
  `4bb124...`). This confirms the deterministic-packaging claim for same
  inputs/epoch/tar.
- Running the same script on the macOS host (bsdtar 3.5.3, BSD-tar branch)
  also produced a valid tarball (44,490,172 bytes, SHA-256
  `82c797e64b155a90fb6c136285b87352c5330572a2b9626e29dc2268b7a68c87`) with the
  same member list, modes, `root/root` ownership, and a passing internal
  `SHA256SUMS`. The archive bytes differ from the GNU-tar output, consistent
  with the documented "cross-platform byte-identical is a goal, not a
  guarantee".

### 1.2 Unpacked tarball live smoke (fresh container)

A fresh `rust:1.96-bookworm` container verified the sidecar, extracted the
tarball as an unprivileged user (`pgrust`), and ran:

- `sha256sum -c pgrust-...tar.gz.sha256` → `OK`; unpacked
  `sha256sum -c SHA256SUMS` → 885 files OK.
- `bin/share` checks: 876 share files, 48 extension controls; default share
  resolution beside the binary (`PGRUST_PGSHAREDIR` unset) worked.
- `bin/postgres --version` → `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`;
  `bin/initdb --version` → `initdb (pgrust) 18.6`;
  `bin/psql --version` → `psql (PostgreSQL) 18.6 (pgrust)`.
- `initdb -D ~/data --no-locale --encoding UTF8 -U postgres -A trust`, then
  started the server with `ulimit -s 65520`, `RUST_MIN_STACK=33554432`,
  `-c listen_addresses= -c io_method=sync -c max_stack_depth=60000
  -c shared_buffers=16MB`.
- Core SQL: `select version()` →
  `PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu, 64-bit`;
  table create/insert/select returned `2|3`.
- Columnar: `CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER
  heap_tableam_handler`, `CREATE TABLE ... USING pgrcolumnar`, insert/select/
  update/delete → final `2|8.5`.
- Full-feature checks: `CREATE EXTENSION pgcrypto` +
  `digest('abc','sha256')` = `ba7816bf...f20015ad`; EUC_KR conversion returned
  `수학`; `CREATE EXTENSION hstore` → `'a=>1'::hstore -> 'a'` = `1`.
- Clean shutdown with `SIGINT` (`SMOKE_OK`).

Note: this W48 binary was built without `PGRUST_BUILD_ID`, so `select
version()` here has no `, build <commit>` suffix. The release-profile tarball
below (built with `PGRUST_BUILD_ID=40a2cf0`) includes it.

Evidence logs: `release-validation/tarball-fast-profile/{verify.log,live-smoke.log,glibc-symbols.log}`.

## 2. `release`-profile build (`main_main/full`)

Build performed inside a persistent `rust:1.96-bookworm` container with the
worktree mounted read-only at `/repo`, target dir at `/build/target`, and
read-only host cargo registry/git mounts (`CARGO_TARGET_DIR=/build/target`,
`CARGO_INCREMENTAL=0`, `TZ=UTC`, `LC_ALL=C`, `PGRUST_BUILD_ID=40a2cf0`):

```sh
cargo build --profile release --locked --offline \
  -p main_main -p initdb -p psql --features main_main/full -j 12
```

Result: **PASS**.

- Duration: **161 s** wall (`BUILD_RC=0`; Cargo reported `Finished release
  profile [optimized] target(s) in 2m 40s`).
- 11 compiler warnings, all pre-existing unused-import/unused-variable
  warnings (`fd`, `varsup`, `bufmgr`, `snapmgr`, `parallel`); no errors, no
  Linux/portability fixes needed, `Cargo.lock` unchanged.
- Profile: `release` (`lto = "thin"`, `codegen-units = 1`, `strip =
  "symbols"`, `debug = 0`), `--features main_main/full` (includes
  `vendored-openssl`, `pgcrypto`, `cjk-encodings`, `contrib`,
  `snowball-languages`, `parquet-codecs`).

| Binary | Size | SHA-256 | ELF / deps |
|---|---:|---|---|
| `postgres` | 76,044,424 bytes | `02ede59f90372c04e481e61e4c5899a0488871ba3bf9ab38ef98d05d388e1ae2` | ELF 64-bit LSB PIE, ARM aarch64, stripped, Build ID `3a1d5a14dba4f425ecdcb14d871e8c457a830c9d`; `ldd`: `libstdc++.so.6`, `libgcc_s.so.1`, `libm.so.6`, `libc.so.6` (no `libssl`/`libcrypto`; vendored OpenSSL static) |
| `initdb` | 529,144 bytes | `9ee9c79208311ea2b1598d962d9884b05c135a5fc78c1f84fae9c00587e642b2` | stripped, Build ID `80f31c5d9f8c5a6ca99485731bc3338b6fddbed9`; `libgcc_s.so.1`, `libc.so.6` |
| `psql` | 858,024 bytes | `109b6dddbeb58de5e5d606087a6f8028583ddb882226172f3e2f3e7a3964527b` | stripped, Build ID `9577cff6c2fc0a67c30652832708a33ff0d0c054`; `libgcc_s.so.1`, `libc.so.6` |
| `share/` | 5.0 MB, 876 files | — | `postgres.bki`, `timezone/`, `extension/` (48 controls), `tsearch_data/` |

Versions: `bin/postgres --version` → `pgrust 0.4-beta (PostgreSQL 18.6
compatible)`; `initdb` → `initdb (pgrust) 18.6`; `psql` → `psql (PostgreSQL)
18.6 (pgrust)`. Live `select version()` includes the stamped build:
`PostgreSQL 18.6 (pgrust 0.4-beta, build 40a2cf0) on
aarch64-unknown-linux-gnu, 64-bit`.

### 2.1 glibc floor

`readelf --version-info` and `objdump -T` on all three release binaries report
the highest required symbol version as **`GLIBC_2.34`** (versions seen:
`GLIBC_2.0`, `2.17`, `2.18`, `2.25`, `2.27`–`2.30`, `2.32`–`2.34`). The
`fast-profile` binaries also max out at `GLIBC_2.34`. This matches README's
"glibc 2.34 or newer" claim for binaries built in Debian 12 (`rust:1.96-bookworm`,
glibc 2.36). The `build.rs` note about Ubuntu 24.04 needing `GLIBC_2.38`
applied to the workflow's old `ubuntu-24.04` runners; W60 moved the Linux
release jobs into the pinned Debian 12 container and added a fail-closed
`GLIBC_<=2.34` check (see §7). See [`process.md`](process.md) §1 blocker #6.

### 2.2 Live smoke from the release binary

`scripts/ci/live-pgrust-drills.sh --bin-dir /build/target/release --modes
core,columnar,health,supervisor --timeout 180` (run as unprivileged user
`pgrust`): **11 PASS, 0 FAIL, 0 SKIP** — `prerequisites`, `initdb`,
`server_start`, `core_version` (with `build 40a2cf0`), `core_dml`,
`core_transaction`, `core_types`, `core_encoding_gate`, `columnar`, `health`,
`supervisor`. Same scope caveats as W42/W48 (supervisor is `--check` only; no
replication/soak/crash-injection).

### 2.3 Release-profile tarball validation

`build_release.sh` was also run against the release binaries (clean worktree,
`--profile release`), producing:

- `pgrust-0.4-beta-linux-aarch64.tar.gz`: 34,417,428 bytes (~32.8 MiB),
  SHA-256 `ec79763ac7bfbfe52d804e989776ec4f35af099c2244b17e073a96147d8733ef`.
- Sidecar and internal `SHA256SUMS` verified (`885 files OK`); 913 members;
  modes `883×0644` + `3×0755`; zero unexpected/junk matches; extracted tree
  ~80 MB.
- Fresh-container extraction + live smoke passed with the same SQL/full-feature
  checks, `version()` showing `build 40a2cf0`, and clean shutdown.

Evidence: `release-validation/release-build.log`,
`release-binary-info.txt`, `release-live.log`, `release-live-report.{md,json}`,
`release-tarball/{verify.log,live-smoke.log}`.

## 3. `dist`-profile build (`main_main/full`)

Also built in the same Debian 12 container with `--profile dist --locked
--offline -p main_main -p initdb -p psql --features main_main/full -j 12`
(fat LTO, `codegen-units = 1`, stripped, matching the published artifact /
workflow / Dockerfile default):

Result: **PASS**.

- Duration: **358 s** wall (`Finished dist profile [optimized] target(s) in
  5m 58s`; `BUILD_RC=0`); fat-LTO `postgres` link peaked around ~8 GB RSS
  (observed via `ps`, 18 CPUs / 31 GiB container).
- 11 compiler warnings, same pre-existing set as `release`; no errors, no
  source changes.

| Binary | Size | SHA-256 | Notes |
|---|---:|---|---|
| `postgres` | 67,459,016 bytes | `3f5dcbfa40549bdfb0a148ef334bf7f11c8a76464fe51ad531d90c16e789a133` | 8.6 MB smaller than `release`; stripped ELF PIE aarch64; Build ID `f648c4c8a6415bf1e3322b285147d0b6278da896`; same `ldd` deps (libstdc++/libgcc_s/libm/libc; no libssl) |
| `initdb` | 529,048 bytes | `20768b7f8ff7a521a16999f33974dff608987635b6c8dbdd3181f4f801db218d` | stripped; Build ID `6433c26984250b9f04b2000df220d4d5792d2341` |
| `psql` | 856,976 bytes | `c3ad242793ae920cb42717fc87eafebfffa9e6f844c1bd8cbfe9e6b0813de1cf` | stripped; Build ID `1c8f5ff3d2f47d3b78908b2e4a03115a8a8449b9` |
| `share/` | 5.0 MB, 876 files | — | 48 extension controls |

- `readelf --version-info` / `objdump -T` max symbol version: **`GLIBC_2.34`**
  for all three binaries (same as `release`/fast-profile).
- Live drill (`scripts/ci/live-pgrust-drills.sh --bin-dir
  /build/target/dist --modes core,columnar,health,supervisor`): **11 PASS, 0
  FAIL, 0 SKIP**, `version()` = `PostgreSQL 18.6 (pgrust 0.4-beta, build
  40a2cf0) on aarch64-unknown-linux-gnu, 64-bit`.

Evidence: `release-validation/dist-build.log`, `dist-binary-info.txt`,
`dist-live.log`, `dist-live-report.{md,json}`. The dist binary was built from
the same clean commit and tested live; it was not separately packaged into a
tarball because the release tarball packaging path was already exercised with
the release binaries.

## 4. Docker image validation

### 4.1 Static review and parse/check

- `docker build --check -f Dockerfile --build-arg PGRUST_CARGO_PROFILE=release .`
  → **PASS**, no warnings.
- `Dockerfile` accepts `PGRUST_CARGO_PROFILE=release|dist` (default `dist`),
  `CARGO_BUILD_JOBS`, `PGRUST_BUILD_ID`, `PGRUST_SOURCE_URL`, `RUST_IMAGE`
  (tag-pinned `rust:1.96.0-bookworm`; digest pin still TODO), and
  `POSTGRES_BASE` (pinned `postgres@sha256:f1ea...c294c5`; resolves and builds).
- Build stage installs `build-essential ca-certificates git libre2-dev
  pkg-config`, copies `.cargo`, `crates`, `third_party`, `scripts` (needed for
  `openssl-src-perl.sh`), builds `-p main_main -p initdb --features
  main_main/full` (`psql` comes from the PostgreSQL 18 base image by design),
  stages `/out/bin/{postgres,initdb}` and `/out/share`.
- Runtime stage removes stock PostgreSQL server-side binaries (`postgres`,
  `initdb`, `pg_ctl`, `pg_rewind`, `pg_upgrade`, `pg_waldump`, ...), keeps
  PostgreSQL 18 client tools (`psql`, `pg_dump`, `pg_restore`, `pg_isready`,
  `pg_basebackup`, ...), installs pgrust `postgres`/`initdb`/`share` under
  `/usr/local/bin` (with `pgrust-postgres` symlink), installs
  `docker/entrypoint.sh`, sets `PGRUST_PGSHAREDIR=/usr/local/bin/share` and
  `RUST_MIN_STACK=33554432`.

### 4.2 Runtime/entrypoint overlay validation

A temporary image (outside the repo) built from the pinned `POSTGRES_BASE`
digest plus the fast-profile binaries/share and `docker/entrypoint.sh`,
replicating the Dockerfile's final-stage removal/copy/chmod lines, was
exercised end to end:

- `docker run -e POSTGRES_PASSWORD=secret` initialized `PGDATA` through
  pgrust's `initdb` and the custom entrypoint's temporary server start/stop
  path; `psql -U postgres -c 'select 1'` succeeded.
- `postgres --version` `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`;
  `initdb --version` `initdb (pgrust) 18.6`; C client `psql --version`
  `psql (PostgreSQL) 18.6 (Debian 18.6-1.pgdg12+2)`.
- Stock server binaries are gone from `/usr/lib/postgresql/18/bin/`; client
  tools (`psql`, `pg_dump`, `pg_restore`, `pg_isready`, ...) remain.
- SQL over the default socket worked (`version()`, `pgcrypto`,
  `pgrcolumnar` table create/insert/select); `docker restart` detected the
  existing `PGDATA` ("Skipping initialization") and preserved the table data.
- Entry point assumptions (`PGRUST_BIN=/usr/local/bin/pgrust-postgres`,
  `PGRUST_SERVER_OPTS`, `/var/run/postgresql`, `gosu` step-down) all worked.
  Evidence: `release-validation/runtime-overlay-smoke.log`.

### 4.3 Actual `docker build` (release profile) and image smoke

`Dockerfile` supports `PGRUST_CARGO_PROFILE=release` (documented as the
quicker local evaluation profile) and passed `docker build --check`. A real
build was run from the worktree with BuildKit:

```sh
docker build --progress=plain --file Dockerfile --tag pgrust-fork:w57-release \
  --build-arg PGRUST_CARGO_PROFILE=release \
  --build-arg CARGO_BUILD_JOBS=12 \
  --build-arg PGRUST_BUILD_ID=40a2cf0 \
  --build-arg PGRUST_SOURCE_URL=https://github.com/malisper/pgrust .
```

Result: **PASS**, wall duration **176 s** (`DOCKER_BUILD_RC=0`), including
pulling the pinned `postgres@sha256:f1ea...c294c5` base image.

| Item | Value |
|---|---|
| Image | `pgrust-fork:w57-release` (local, not pushed) |
| Image ID | `sha256:b63e2e4355999212b7ff0ecfb9b2edd5aac082ba43e3c1478dcdafca156d8c3d` |
| Image size | 759,023,150 bytes (~724 MiB) |
| Labels | `dev.pgrust.cargo-profile=release`, `org.opencontainers.image.revision=40a2cf0`, `org.opencontainers.image.source=https://github.com/malisper/pgrust`, title/description set |
| Entrypoint/CMD | `["docker-entrypoint.sh"]` / `["postgres"]` (inherited contract preserved) |
| Env | `PGRUST_PGSHAREDIR=/usr/local/bin/share`, `RUST_MIN_STACK=33554432`, plus PostgreSQL 18 base `PGDATA=/var/lib/postgresql/18/docker`, `PG_MAJOR=18`, `PG_VERSION=18.6-1.pgdg12+2` |
| Binaries | `/usr/local/bin/postgres` 76,044,424 bytes (SHA-256 `fe231f4b...c6f9d76e`), `/usr/local/bin/initdb` 529,144 bytes (SHA-256 `9ee9c792...e642b2`, identical to the worktree release binary), `pgrust-postgres` symlink, `/usr/local/bin/share/postgres.bki` present |
| Client tools | Stock server binaries removed from `/usr/lib/postgresql/18/bin/`; C `psql` `PostgreSQL 18.6 (Debian 18.6-1.pgdg12+2)` plus `pg_dump`, `pg_restore`, `pg_isready`, `pg_basebackup`, ... remain |

Live smoke on the built image (as the container's `postgres` user via its
entrypoint):

- `docker run -e POSTGRES_PASSWORD=secret -v /tmp/w57-init.sql:/docker-entrypoint-initdb.d/init.sql:ro`
  initialized `PGDATA` with pgrust `initdb`, ran the entrypoint temporary
  server, executed the mounted `/docker-entrypoint-initdb.d/init.sql`
  (`CREATE TABLE`/`INSERT`), and reached ready state.
- `select 1` → `1`; `select id, note from init_script_check` →
  `1|from-docker-entrypoint-initdb.d`; `select version()` →
  `PostgreSQL 18.6 (pgrust 0.4-beta, build 40a2cf0) on
  aarch64-unknown-linux-gnu, 64-bit`; `postgres --version` →
  `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`; `initdb --version` →
  `initdb (pgrust) 18.6`.
- `pgcrypto` digest and `pgrcolumnar` create/insert/select worked
  (`2|11`); `docker restart` skipped initialization and preserved the row
  data; logs show `starting pgrust 0.4-beta, build 40a2cf0 (PostgreSQL 18.6
  compatible)`.

Evidence: `release-validation/docker-build-release.log`,
`docker-image-smoke.log` (the image was not pushed or published).
The Dockerfile's default `dist` profile was not built a second time through
Docker: the same `dist` profile binaries were built and live-smoked outside
Docker (§3), and this Docker run validates the Dockerfile build stage,
runtime base digest, entrypoint, and image contract. Expected cold-build time
for a Docker `dist` build is ~6–8 min (measured `dist` cargo build 358 s +
pull/layer time; fat-LTO link ~8 GB RSS).

Notable finding: the built image's `postgres` binary differs from the
worktree release binary (`fe231f4b...` vs `02ede5...`) at the same byte size
while `initdb` is identical; the build directory path (`/src` vs `/repo`) is
the likely cause. That is concrete evidence for the reproducibility gap
(path remapping remains TODO, see `supply-chain.md` §7).

Notable docs mismatch (resolved by W60; see §7): the pinned
`postgres:18`/`postgres@sha256:f1ea...` base sets
`PGDATA=/var/lib/postgresql/18/docker` and `VOLUME /var/lib/postgresql`,
but `README.md` ("same data volume at `/var/lib/postgresql/data`") and the
comment at the end of `Dockerfile` still said `PGDATA=/var/lib/postgresql/data`.
Operators mounting `/var/lib/postgresql/data` would not hit the actual
`PGDATA`; W60 corrected README, `Dockerfile`, and the stale `docker/entrypoint.sh`
comment to document the PostgreSQL 18 layout.

## 5. Bugs found and fixes

- **`scripts/release/build_release.sh`:** no functional bug found. `bash -n`
  and `shellcheck` pass clean; dirty-tree refusal (rc=1, no tarball written,
  re-checked after doc edits), validation, deterministic GNU-tar output,
  `.sha256` sidecar, internal/aggregate `SHA256SUMS`, and `BUILD_INFO.json`
  all behaved as documented for both `fast-profile` and `release` inputs and
  leading-`v` version normalization. `dirty-refusal.log` saved.
- **`.github/workflows/release.yml`:** not edited by W57 (validated as-is;
  YAML and `actionlint` pass). W60 subsequently hardened it for the glibc
  floor and live smoke scope; see §7.
- **`Dockerfile` / `docker/entrypoint.sh`:** W57 validated runtime
  assumptions without editing them. W60 corrected the PGDATA/volume docs
  (README, `Dockerfile` comment, stale `docker/entrypoint.sh` comment) to
  match the pinned PostgreSQL 18 base image; see §7. Pre-existing shellcheck
  warnings in `entrypoint.sh` are upstream-port style warnings, not
  functional failures.
- **Docs:** added this evidence record and updated
  [`process.md`](process.md) / [`supply-chain.md`](supply-chain.md) status
  notes so the glibc-floor and reproducibility claims reflect measured
  Debian 12 results while keeping the Ubuntu 24.04 runner caveat visible.
  W60 later hardened the workflow and corrected the PGDATA docs; see §7.

## 6. Remaining release blockers

1. **Hosted workflow not run:** `.github/workflows/release.yml` still has no
   GitHub Actions execution evidence (requires pushed tag / dispatch from a
   tag ref); the release draft job, artifact upload/download, and aggregate
   `MANIFEST.txt` generation are untested on Actions.
2. **Linux x86_64 local validation in W160 (§10) and W262 (§14); hosted still
   pending:** local Docker `--platform linux/amd64` dist build/packaging/SBOM/
   assembly/live smoke PASS (all six max `GLIBC_2.34`), including W262's real
   W260-operator-payload tarball; native x86_64 host and hosted x86_64 run
   remain pending (W262 x86_64 ran under emulation on an arm64 host).
3. **glibc-floor/build-runner mismatch (workflow fixed in W60):** W60 moved
   release Linux builds from `ubuntu-24.04` (glibc 2.39; build.rs notes
   `GLIBC_2.38` symbols) into the digest-pinned Debian 12 container used in
   §1–§3 and added a fail-closed `GLIBC_<=2.34` symbol check. W262 validated
   `dist` all six `GLIBC_<=2.34` inside Debian 12 builders and inside
   `postgres` runtime smoke (glibc 2.41); hosted workflow run, cold
   no-seed build, and multi-arch buildx are still not recorded.
4. **macOS build/smoke done locally (W166 §11, W261 §13); Developer ID
   signing/notarization still pending:** W166 built and live-smoked the
   macOS arm64 tarball natively, and W261 repeated the real rebuild +
   packaged live smoke for the W260 operator-payload layout (both all six
   Mach-O arm64, system dylibs only, linker ad-hoc signed, not notarized).
   `sign_macos.sh`/`notarize_macos.sh` automation is locally tested and wired
   into `release.yml`. Real Developer ID credentials/secrets, notarytool
   acceptance, stapling decision, and hosted `macos-15` execution remain open
   GA blockers.
5. **SBOM and signed provenance (workflow wired W93; hosted unvalidated):**
   W93 made source-SBOM generation/attachment required and added pinned
   `actions/attest-build-provenance` attestation + `gh attestation verify`
   gating to `.github/workflows/release.yml` config (local script tests only;
   no hosted run). `cargo-deny`/`cargo-audit` are wired fail-closed but also
   have no hosted run evidence yet; container SBOM/provenance remains TODO.
6. **Docker publishing automation / digest recording** absent; `RUST_IMAGE`
   (`rust:1.96.0-bookworm`) in `Dockerfile` is still tag-pinned, not
   digest-pinned (the release workflow's Linux build jobs do use the
   digest-pinned Debian 12 image, W60); image lacks container SBOM/provenance
   and AGPL license/notice metadata; no multi-arch build/push workflow. A
   local release-profile `docker build` and image/entrypoint smoke passed
   (§4.3); the default `dist` profile build inside Docker and multi-arch/hosted
   publishing remain unvalidated. README/Dockerfile PGDATA/volume docs were
   corrected to the PG18 layout (`PGDATA=/var/lib/postgresql/18/docker`,
   `VOLUME /var/lib/postgresql`) in W60 (§7).
7. **Artifact matrix drift:** README lists PGO/tuned artifacts
   (`linux-x86_64-znver3`, `linux-aarch64-neoverse-v2`) and macOS
   x86_64/universal; the workflow only builds Linux x86_64/aarch64 and macOS
   arm64, and the referenced PGO builder scripts are absent.
8. **Workflow smoke scope (addressed in W60, unexecuted):** W60 added the
   full unpacked `initdb` → server → `psql SELECT version()` plus SQL/columnar
   smoke (with cleanup) to the release workflow's Linux and macOS build jobs;
   the command was simulated locally against the W57 release tarball, but the
   hosted workflow run is still pending.
9. **Preserved known gaps from `process.md` §1:** W1 proof ledger/release-gate
   proofs, isolation-overlay runner, live crash-sim/fuzz drills, broader
   test/sanitizer lanes, repository tag protection/protected release
   environment/Action SHA pinning.

## 7. W60 release workflow hardening and Docker PGDATA docs (2026-12-22)

W60 updated `.github/workflows/release.yml`, Docker docs, and the release
runbooks based on the W57 findings above. The hosted workflow is still
**unexecuted**: no tag was created, no dispatch was sent, and these are local
static/command-level validations only.

### 7.1 Workflow changes

- Split the single mixed matrix job into `build-linux` (matrix
  `linux-x86_64` on `ubuntu-24.04`, `linux-aarch64` on `ubuntu-24.04-arm`)
  and `build-macos` (`macos-arm64` on `macos-15`, unchanged Rust action).
- `build-linux` runs inside the digest-pinned Debian 12 image
  `rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`
  (same digest validated in §1–§3; multi-arch manifest list includes
  amd64/arm64), installs build deps
  (`build-essential ca-certificates git libre2-dev perl pkg-config`), and
  installs the exact `rustc 1.96.0` toolchain via `rustup` (the image's
  default toolchain reports 1.96.1, so a fail-closed `rustc --version` check
  enforces 1.96.0 per `rust-toolchain.toml`). Builds remain
  `--profile dist --locked -p main_main -p initdb -p psql --features
  main_main/full` with `CARGO_INCREMENTAL=0 TZ=UTC LC_ALL=C`.
- Added a Linux-only `objdump -T` glibc floor check rejecting any required
  symbol newer than `GLIBC_2.34`; packaging, artifact names, aggregate
  `SHA256SUMS`/`MANIFEST.txt`, draft release logic, and upload names
  (`release-<platform>`) are unchanged.
- Replaced the `--version`-only tarball smoke with a live check after
  extraction: sidecar/internal `SHA256SUMS`, layout assertions,
  `postgres`/`initdb`/`psql --version`, `initdb --no-locale --encoding UTF8
  -U postgres -A trust`, server start with README runtime stack/baseline
  (`ulimit -s 65520`, `RUST_MIN_STACK=33554432`, `io_method=sync`,
  `max_stack_depth=60000`, `shared_buffers=16MB`, private socket dir), wait
  for readiness, `SELECT version()` assertions (pgrust version + build id),
  a table create/insert/select check, and in-place `pgrcolumnar` access method
  create/insert/update/delete/select, followed by SIGINT shutdown and
  `trap` cleanup. Linux runs the smoke as an unprivileged `pgrust` user via
  `runuser` because pgrust refuses to start as root (GitHub container jobs
  default to root); macOS runs it as the normal runner user.

### 7.2 PGDATA/volume documentation fix

Verified the pinned base image directly (local cached image, no rebuild):

```sh
docker image inspect postgres@sha256:f1ea2a1a4fb7b68d4836be1fdcb8a6466a89b072158bf9d97663600538c294c5 \
  --format '{{json .Config.Env}} {{json .Config.Volumes}}'
# ... "PGDATA=/var/lib/postgresql/18/docker", PG_MAJOR=18,
# PG_VERSION=18.6-1.pgdg12+2; {"/var/lib/postgresql":{}}
docker run --rm postgres@sha256:f1ea...c294c5 env | grep '^PG'
# PGDATA=/var/lib/postgresql/18/docker, PG_MAJOR=18, PG_VERSION=18.6-1.pgdg12+2
```

Chose to match official PostgreSQL 18 behavior rather than override `ENV
PGDATA` (no Dockerfile runtime ENV change). Updated `Dockerfile` comment,
`README.md` Docker section, `docs/release/process.md`, and the stale
`docker/entrypoint.sh` comment to state `VOLUME /var/lib/postgresql` and
`PGDATA=/var/lib/postgresql/18/docker`, and to tell operators to mount
`/var/lib/postgresql` (not the pre-PG18 `/var/lib/postgresql/data`).

### 7.3 Local validation performed

- YAML/actionlint: `ruby -ryaml` parse and `actionlint
  .github/workflows/*.yml` pass. Extracted step scripts pass `bash -n`,
  shellcheck (`-s bash`), and `/bin/bash -n` under macOS bash 3.2.
- Doc paths: `python3 scripts/ci/check_doc_paths.py` passes.
- PGDATA base-image inspection as above.
- Exact workflow smoke step simulation: extracted the `build-linux` smoke
  `run:` script from the YAML and executed it inside a fresh
  `rust@sha256:a339861...` container mounted read-only with the W57 release
  tarball (`pgrust-0.4-beta-linux-aarch64.tar.gz`, commit `40a2cf0`,
  `PGRUST_BUILD_ID=40a2cf0`) as unprivileged `pgrust` (via `runuser`). Result:
  **PASS** — `server version: PostgreSQL 18.6 (pgrust 0.4-beta, build
  40a2cf0) on aarch64-unknown-linux-gnu, 64-bit`, two `t` assertions (SQL +
  columnar), clean SIGINT wait status 0, `SMOKE_OK`.
- This simulation caught two issues fixed in the workflow: the Rust `psql`
  port rejects the PostgreSQL client's `-w` flag (removed), and running
  `initdb`/the server as root fails (hence the `runuser -u pgrust` Linux
  path).
- Glibc check simulation: ran the extracted `objdump -T` check against the
  extracted W57 release tarball in the pinned container; `postgres`, `initdb`,
  and `psql` each reported max `GLIBC_2.34` (PASS).
- Not performed locally: full GitHub Actions run, full cargo rebuild in the
  workflow container (W57 already built release/dist there), Linux x86_64
  build/smoke, or an actual macOS-arm64 smoke run (only macOS bash 3.2
  syntax checks; W57/W60 tarballs are Linux aarch64).

### 7.4 Remaining GA TODOs after W60

- First hosted `.github/workflows/release.yml` execution from a tag ref
  (draft release path, artifact upload/download, aggregate manifest).
- Linux x86_64 build, glibc floor (`<= 2.34`), and unpacked live smoke
  evidence on the oldest supported distro; macOS arm64 workflow smoke.
- macOS Developer ID signing + notarization automation/secrets.
- Hosted draft validation of W93 source-SBOM attachment and provenance
  attestations (`attest` + `release` jobs, `gh attestation verify`); container
  SBOM/provenance and remaining Action SHA pinning are still open.
- Docker multi-arch publish workflow, digest recording, container
  SBOM/provenance, AGPL license/notice metadata, and `Dockerfile` `RUST_IMAGE`
  digest pinning; default `dist` Docker build remains unrecorded.
- Path-reproducibility gap: Docker-built `postgres` hash (`/src`) still
  differs from worktree release binary (`/repo`); add `--remap-path-prefix`
  (or equivalent) verification.
- Pinned/versioned build package set inside the Linux container and broader
  PGO/tuned/macOS-x86_64/universal artifact gaps (unchanged from §6).

## 8. Hosted release dry-run workflow (W137, 2026-12-23)

`release.yml` still cannot be exercised end-to-end without a `v*` tag ref
(fail-closed preflight), and macOS signing/notarization plus provenance
attestation remain open. W137 adds an opt-in, least-privilege branch
`workflow_dispatch` validation path so release packaging/SBOM/assembly changes
can be exercised hosted before a tag exists:

- New `.github/workflows/release-dry-run.yml` (existing `release.yml` left
  unchanged/fail-closed). Trigger: `workflow_dispatch` only; top-level
  `permissions: contents: read`; optional boolean input `include_macos`
  (default `false`). No secrets are referenced.
- New shared smoke runner `scripts/release/smoke_release_tarball.sh` mirroring
  the release workflow's unpacked-tarball smoke (sidecar/in-tarball checksums,
  layout/docs/`BUILD_INFO.json`, six-binary `--version`/`--help`, fresh-cluster
  `pg_controldata`/`pg_checksums`, live `initdb` → server → `psql`
  version/SQL/columnar smoke with cleanup, bounded `pg_waldump` first-record
  and `--stats --limit 25`, root→`runuser -u pgrust` handling on Linux).
- Jobs/steps:
  1. `preflight`: requires `workflow_dispatch` + clean checkout; derives
     `version` from compiled `PGRUST_VERSION` (no tag lookup/creation; metadata
     tag `v<version>` is a placeholder); `bash -n` + `--help` on release
     scripts; offline `test_assemble_release_assets.sh`; `proofs-manifest`.
  2. `supply-chain`: same cargo-deny 0.22.3 + cargo-audit 0.23.0 + required
     `cargo-cyclonedx 0.5.10` source SBOM path as `release.yml`; uploads
     `source-sbom`.
  3. `build-linux` (x86_64): digest-pinned Debian 12
     `rust@sha256:a339861...` container, pinned Rust 1.96.0, dist-profile
     `main_main/full` build of all six binaries, fail-closed `<= GLIBC_2.34`
     `objdump -T` check, `build_release.sh` packaging, smoke script; uploads
     `release-linux-x86_64`.
  4. `build-macos` (optional): same dist build/package/smoke on `macos-15`;
     explicitly skips and does not fake Developer ID signing/notarization
     (ad-hoc only, no Apple secrets); uploads `release-macos-arm64`.
  5. `dry-run-bundle`: downloads platform artifacts + `source-sbom`, runs
     `assemble_release_assets.sh` then `--verify-only`, checks aggregate
     `SHA256SUMS`, rejects any signature/attestation files, writes
     `release-dry-run-report` (explicit dry-run disclaimer + metadata JSON),
     uploads `release-dry-run-bundle`/`release-dry-run-report` (14-day
     retention).
- Safety boundary: no `contents: write`, no `id-token: write`/`attestations:
  write`, no `gh release create`, no `attest-build-provenance`, no
  `gh attestation verify`, no signing/notarization, no Docker publish. Output
  is dry-run evidence only and does **not** replace the tag-triggered
  `release.yml` draft-release/attestation gate.

Local validation performed (macOS host, no hosted dispatch, no tags created):

- `ruby -ryaml` parse of all `.github/workflows/*.yml` and `actionlint
  .github/workflows/*.yml`: PASS (actionlint caught one SC2337 `find | grep -q`
  pipe race, fixed to capture output).
- Extracted `run:` blocks: `release-dry-run.yml` 28 blocks and `release.yml`
  31 blocks all `bash -n` clean.
- `shellcheck 0.12.0 scripts/release/smoke_release_tarball.sh` and the other
  release scripts: clean; `scripts/release/test_assemble_release_assets.sh`:
  `test_assemble_release_assets: OK`; `scripts/release/smoke_release_tarball.sh
  --help` OK; `scripts/ops/test_preflight_upgrade.sh`: all preflight
  `PGRUST_FORMAT`/CRC tests passed.
- Local fixture packaging/assembly (clean throwaway git repo with copied
  `README.md`/`LICENSE`/`NOTICE`/release scripts and fixture executable
  six-binary `bin/` + `share/{postgres.bki,timezone,extension}`): two
  `build_release.sh` runs produced a byte-identical
  `pgrust-0.4-beta-linux-x86_64.tar.gz` (fixture SHA-256
  `ed2c00651948b68d5c66fa323f70ab866fe55bedca2a0abbfd4fc7ec97be8887`,
  `dirty: false`, all six binaries including `bin/pg_waldump` present);
  `assemble_release_assets.sh` + `--verify-only` + `shasum -a 256 -c
  SHA256SUMS` passed against a fixture `Cargo.lock` + CycloneDX SBOM
  (`LOCAL_FIXTURE_PACKAGING_ASSEMBLY_OK`). This is fixture evidence only: it
  does not build real binaries or run the live server smoke.
- Local verifier lanes: `scripts/ci/verify-all.sh --lane script-lint`
  PASS (`bash -n` 107 scripts, shellcheck 31 scoped scripts, workflow YAML
  parse 10 files + actionlint, py_compile 116 Python files);
  `--lane doc-paths` PASS (74 files, 3841 citations, 0 missing);
  `--lane security-ratchet` PASS (4451 files / 945 crates,
  `unsafe=14076`, `unwrap_expect=13968`, `panic=1130`, no increase).
- Not performed locally: full dist build or hosted dry-run dispatch, real
  unpacked live smoke against freshly built x86_64 binaries, macOS build/smoke,
  or tag-triggered `release.yml`/attestation verification.

Remaining TODO after W137: dispatch `release-dry-run.yml` on a branch and
record the run URL + `release-dry-run-report`/bundle artifacts; then perform
the first hosted draft tag run of `release.yml` including macOS
signing/notarization (still unimplemented), provenance attestation/verification,
container SBOM/provenance, Docker publishing/digest recording, and remaining
Action SHA pinning.

## 9. W157 local Linux release dry-run equivalent (2026-12-23)

Status: **local Docker dry-run completed** on branch
`swarm/w157-local-release-dryrun` at commit
`43a5936828ebf478f5c0d503d2e293335644fa85` (clean worktree) on a macOS arm64
host (Docker 29.8.2/OrbStack, linux/arm64 container). GitHub Actions is
disabled for the repository (`HTTP 422 Actions has been disabled for this
repository`), so this run locally exercises the current-tree
`.github/workflows/release-dry-run.yml` flow for the Linux **aarch64** path:
dist build, packaging, source SBOM, deterministic assembly/verification, and
unpacked-tarball live smoke. It is **dry-run evidence only** (no tag, no
GitHub Release, no signing/notarization, no provenance attestations); Linux
x86_64, macOS, and hosted workflows remain pending. No release script or
smoke change was needed — the scripts passed as-is.

- Builder: local image built from digest-pinned
  `rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`
  (Debian 12 bookworm, glibc 2.36) with `build-essential ca-certificates git
  libre2-dev perl pkg-config python3 procps` and pinned
  `rustc 1.96.0 (ac68faa20 2026-05-25)` / `cargo 1.96.0 (30a34c682
  2026-05-25)`. Source and git metadata mounted read-only with an isolated
  target/Cargo cache under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w157-release/` (outside the
  repository; host `~/.cargo` not mounted writable).
- Dist build command:
  `CARGO_INCREMENTAL=0 TZ=UTC LC_ALL=C PGRUST_BUILD_ID=43a5936 cargo build
  --profile dist --locked --target aarch64-unknown-linux-gnu -p main_main -p
  initdb -p psql -p pg_controldata_cli -p pg_checksums_cli -p pg_waldump_cli
  --features main_main/full` — **359 s**, producing all six binaries plus
  staged `share/` (876 files).
- Six-binary checks: `postgres`, `initdb`, `psql`, `pg_controldata`,
  `pg_checksums`, `pg_waldump` all `--version` clean; `pg_controldata`,
  `pg_checksums`, `pg_waldump` `--help` clean. `readelf -h`/`objdump -T`
  report stripped ELF64 AArch64 PIE executables with max
  **`GLIBC_2.34`** for all six (`postgres` links only
  libstdc++/libgcc_s/libm/libc).
- Packaging: `scripts/release/build_release.sh --version 0.4-beta --commit
  43a5936828ebf478f5c0d503d2e293335644fa85 --target aarch64-unknown-linux-gnu
  --platform linux-aarch64 --bin-dir <dist> --share-dir <dist>/share
  --out-dir ... --profile dist --features main_main/full --source-date-epoch
  1797991189 --rustc ... --cargo ...` from the clean tree (no
  `--allow-dirty`; `dirty: false`). Tarball
  `pgrust-0.4-beta-linux-aarch64.tar.gz` is 33,784,480 bytes, SHA-256
  `05eceb3ac14a7f6dfb5819bb0ec45cdc688e2b9976edeee59e6aef9341604b7d`;
  sidecar SHA-256
  `743efddda5ad08bf592ef03c1c264697dad05e7dbd066b943f425ebe53714521`;
  `BUILD_INFO.json` SHA-256
  `5bfbc0fece1b9b6f5211d9043593ccf50a9d736df5b098858a20cb577fe9e7c0`.
  A second packaging run produced a byte-identical tarball (same SHA-256).
- Source SBOM: `scripts/release/generate_sbom.sh --mode cargo-cyclonedx
  --local --repo <checkout> --version 0.4-beta --source-date-epoch 1797991189
  --output ...` with pinned `cargo-cyclonedx 0.5.10` — `pgrust-0.4-beta-source.cdx.json`
  is 1,942,100 bytes, SHA-256
  `b5845a3f5891006f2129aca3dcc3e009ca88cb30f8401482730d54bfe896d526`
  (CycloneDX 1.5, 1,046 components = 916 path/workspace + 130 registry, 148
  licensed; all 1,046 present in `Cargo.lock`, 1,161 packages, SHA-256
  `eca614ee89e6023e83eb31ac839071bec1a7ecb9c5e53acf0c2de243c0bbf823`).
- Assembly: `scripts/release/assemble_release_assets.sh` + `--verify-only` +
  `sha256sum -c SHA256SUMS` passed against the real tarball/sidecar/
  `BUILD_INFO.json`/SBOM/Cargo.lock; rerun assembly produced byte-identical
  `SHA256SUMS` (SHA-256
  `b74d1d40802cb6ba013a840cb1cefd1f92943c086f22a1963514d6f4289320f2`)
  and `MANIFEST.txt` (SHA-256
  `002ad6e40ca0d5b42b8a8490e59b2cb760c49d4978f6432d8216262df6c81b62`),
  with no `.sig`/attestation assets created.
- Smoke: packaged `scripts/release/smoke_release_tarball.sh --tarball
  pgrust-0.4-beta-linux-aarch64.tar.gz --version 0.4-beta --platform
  linux-aarch64 --build-id 43a5936` in a disposable `postgres:18`
  (`sha256:5bf055c7e002...`) container with `--network none --user postgres`
  passed (`SMOKE_OK`): sidecar + 916 in-tarball checksums, layout/docs,
  six-binary `--version`/`--help`, fresh `initdb`, `pg_controldata`
  (`pg_control version number: 1800`, no stderr), `pg_checksums --check`
  (0 bad, data checksum version 1), live server
  `PostgreSQL 18.6 (pgrust 0.4-beta, build 43a5936) on
  aarch64-unknown-linux-gnu, 64-bit` with SQL/columnar assertions, clean
  SIGINT shutdown, and bounded `pg_waldump` first-record/`--stats --limit 25`
  with no stderr. The root→`runuser` re-exec path also passed in the builder
  container.
- Evidence saved outside the repo under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w157-release/`
  (`logs/dist-build.log`, `logs/verify-package.log`, `logs/sbom-generate.log`,
  `logs/assemble-verify.log`, `logs/smoke.log`, `logs/smoke-root-reexec.log`,
  `out/`, `sbom/`, `assembly/release/`).
- Remaining blockers: hosted Actions disabled (`HTTP 422`), so no hosted
  dry-run run URL/report; Linux x86_64 not locally built/glibc-checked/
  live-smoked (host is arm64); macOS build/smoke not run; tag-triggered
  `release.yml`, macOS Developer ID signing/notarization, provenance
  attestations (`gh attestation verify`), and container SBOM/Docker publish
  remain unexecuted.


## 10. W160 local Linux x86_64 release dry-run equivalent (2026-12-23)

Status: **local Docker dry-run completed** on branch `swarm/w160-x86-release`
at clean commit `f781be701d7086bc59bc558d45647dec6be47368` (current main,
including W155–W157) on the macOS arm64 host using
`--platform linux/amd64` (Debian 12 bookworm container, glibc
2.36-9+deb12u14, kernel reports `x86_64`/VirtualApple under Docker 29.8.2
OrbStack emulation). Builder image
`w160-x86-builder:rust1.96` (image
`sha256:b9238145198e7778b7ca9d5e78d5219645b483b66e693bb9036713b5e12743fe`)
was built from digest-pinned
`rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`
(amd64 manifest `sha256:d99f7b31f49909348dc59b51f3c95d1efded1701ffb222f095aaab7de3c4abd8`)
with `build-essential ca-certificates git libre2-dev perl pkg-config python3
procps` and exact `rustc 1.96.0 (ac68faa20 2026-05-25)` / `cargo 1.96.0
(30a34c682 2026-05-25)`; `RUSTUP_TOOLCHAIN=1.96.0` was set so the read-only
toolchain never tried to fetch `rustfmt`/`clippy` as an unprivileged user.
Source worktree + main `.git` were mounted read-only; target/Cargo caches and
all outputs are isolated under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w160-x86/` (outside the repo;
host `~/.cargo` not mounted writable; W157's registry cache was copied into
the isolated Cargo cache). GitHub Actions remains disabled (`HTTP 422`), so
this is **local dry-run evidence only** (no tag, release, signing, or faked
attestations).

- Dist build: `CARGO_INCREMENTAL=0 TZ=UTC LC_ALL=C PGRUST_BUILD_ID=f781be7
  cargo build --profile dist --locked --offline --target
  x86_64-unknown-linux-gnu -p main_main -p initdb -p psql -p
  pg_controldata_cli -p pg_checksums_cli -p pg_waldump_cli --features
  main_main/full` — **950.52 s** wall (`06:43:40Z`–`06:59:30Z`; native arm64
  W157 was 359 s; fat-LTO `postgres` codegen/link under emulation took most of
  the extra time), `BUILD_RC=0`, producing all six binaries plus 876-file
  staged `share/`.
- Binary/ELF/glibc checks (all six): `postgres` 78,012,256 B SHA-256
  `428377b9f82d920b398a4f638775809bb87951007ae98768bd46f6993b77d8f6`;
  `initdb` 538,088 B `c383ba03b9935a399c42129d9332be533878b32a138288f4f8d6841289c720a9`;
  `psql` 1,492,824 B `186afa0fa5365bb1eb6650c877dae66534a8a91d056bce8a00ee5b6f80527985`;
  `pg_controldata` 622,152 B `c4e7e8035da1f61c3c39ebb42120207d71f71bf6b9b38f075ba172d8ba8d3a1f`;
  `pg_checksums` 1,182,344 B `b71d8d5654d5f178b01339a4cc158ac02428a0682a1c16a070c489b2c5d163`;
  `pg_waldump` 1,702,728 B `ffefe9bde8ca4c047b87dd12b532df87a161f8bd3220267207ca509089a69127`.
  All are stripped ELF64 little-endian x86-64 `DYN` PIE executables with
  interpreter `/lib64/ld-linux-x86-64.so.2`, no `.symtab`/`.debug_*`;
  `ldd` shows `postgres` links only libstdc++/libgcc_s/libm/libc and the
  other five libgcc_s/libc (no OpenSSL shared libs). `objdump -T` and
  `readelf --version-info` agree: max symbol version is **`GLIBC_2.34`** for
  all six (fail-closed `> 2.34` check passed). All six `--version` outputs
  are clean (`pgrust 0.4-beta (PostgreSQL 18.6 compatible)`, `initdb (pgrust)
  18.6`, `psql (PostgreSQL) 18.6 (pgrust)`, `pg_controldata (PostgreSQL) 18.6
  (pgrust)`, `pg_checksums (PostgreSQL) 18.6 (pgrust)`, `pg_waldump
  (PostgreSQL) 18.6 (pgrust)`); `pg_controldata`/`pg_checksums`/`pg_waldump`
  `--help` pass.
- Packaging (`scripts/release/build_release.sh` from the clean tree with no
  `--allow-dirty`): `pgrust-0.4-beta-linux-x86_64.tar.gz` is 36,493,132 B,
  SHA-256
  `4212f691b3060c9a7206fe77a42721f8a38074b955b9fab3b8de51e98efd855c`;
  sidecar SHA-256
  `cf40e17c998780559519d1da3983076704b1e84d3d181ca45770c2dacdb66427`;
  `BUILD_INFO.json` 652 B SHA-256
  `69db8e57ed59d2193793f752bce9ed44c44996a77cdab319b2c9ddb52aa29cf7`
  (`commit f781be701d7086bc59bc558d45647dec6be47368`, target
  `x86_64-unknown-linux-gnu`, platform `linux-x86_64`, profile `dist`,
  features `main_main/full`, `dirty: false`, `source_date_epoch: 1798007388`
  / `2026-12-23T06:29:48Z`, binaries/layout six-binary contract). A second
  packaging run produced a **byte-identical** tarball (same SHA-256; `cmp`
  OK). Layout: single top-level directory, 916 tar members = 888 checksummed
  payload files + `SHA256SUMS` + 27 directories (876 `bin/share` files + docs
  + 6 binaries), modes 883×`0644` + 6×`0755` + 27 dirs `0755`, owner/group
  `0/0`, no symlinks/special files, zero junk/secret matches; sidecar and
  aggregate `SHA256SUMS` verify.
- Source SBOM: `scripts/release/generate_sbom.sh --mode cargo-cyclonedx
  --local --repo <checkout> --version 0.4-beta --source-date-epoch 1798007388
  --output ...` with pinned `cargo-cyclonedx 0.5.10` (arm64 tool/W157 cache;
  source SBOM is target-independent) produced
  `pgrust-0.4-beta-source.cdx.json` 1,942,100 B SHA-256
  `bae53c94efb64576fa5887cb88c38eb6f3d0d336952ec6b2f16685ef6afe07e7`:
  CycloneDX 1.5, root `main_main 0.1.0`, 1,046 components (916
  path/workspace + 130 registry; 148 licensed), all present in `Cargo.lock`
  (1,161 packages, SHA-256
  `eca614ee89e6023e83eb31ac839071bec1a7ecb9c5e53acf0c2de243c0bbf823`).
- Assembly: `scripts/release/assemble_release_assets.sh` + deterministic
  rerun + `--verify-only` + `sha256sum -c SHA256SUMS` passed against the real
  x86_64 tarball/sidecar/BUILD_INFO/SBOM/Cargo.lock: `SHA256SUMS` SHA-256
  `e144e024db7717c37d4676d9a88cc30bfca5cf9cd81e1cc3092d10a988631528`
  (200 B) and `MANIFEST.txt` SHA-256
  `76d8e99843bf10d6f10d01ba18246af61b2d60d56e4b916be89a0841d0d2f9aa`
  (892 B), byte-identical on rerun; no `.sig`/attestation assets created.
- Smoke: packaged `scripts/release/smoke_release_tarball.sh --tarball
  pgrust-0.4-beta-linux-x86_64.tar.gz --version 0.4-beta --platform
  linux-x86_64 --build-id f781be7` in a disposable amd64
  `postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`
  container with `--network none --user postgres` passed (`SMOKE_OK`, 6.88 s):
  sidecar + 888 in-tarball checksums (889 OK lines), layout/docs, six-binary
  `--version`/`--help`, fresh `initdb`, `pg_controldata`
  (`pg_control version number: 1800`, no stderr), `pg_checksums --check`
  (0 bad, data checksum version 1, no stderr), live server
  `PostgreSQL 18.6 (pgrust 0.4-beta, build f781be7) on
  x86_64-unknown-linux-gnu, 64-bit` with SQL + `pgrcolumnar` assertions, clean
  SIGINT shutdown, and bounded `pg_waldump` first-record/`--stats --limit 25`
  with no stderr. The root→`runuser` re-exec path also passed in the amd64
  builder container (`SMOKE_OK`, 5.61 s).
- Evidence: `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w160-x86/`
  (`logs/dist-build.log`, `logs/binary-checks.log`,
  `logs/verify-package.log`, `logs/sbom-generate.log`,
  `logs/assemble-verify.log`, `logs/smoke.log`,
  `logs/smoke-root-reexec.log`, `out/`, `out-rerun/`, `sbom/`,
  `assembly/release/`). No release/smoke script changes were needed.
- Remaining blockers after W160: hosted GitHub Actions disabled (`HTTP 422`),
  so no hosted dry-run/tag release run URL or provenance attestations
  (`actions/attest-build-provenance`/`gh attestation verify`); macOS
  build/smoke and Developer ID signing/notarization not run; tag-triggered
  `release.yml`, `cargo-deny 0.22.3`/`cargo-audit 0.23.0`/syft rerun,
  container SBOM/Docker publish remain open.

**W162 follow-up (2026-12-23):** with hosted Actions still disabled
(`HTTP 422`), W162 locally reran the pinned `cargo-deny 0.22.3` +
`cargo-audit 0.23.0` gates on current 1,161-package `Cargo.lock` (all green,
0 findings, only 4 non-failing duplicate warnings, 1,688 RustSec advisories
loaded; `deny.toml` unchanged) and pinned `syft 1.58.0` whole-checkout
inventory (17,234 components, 1,161/1,161 root lock coverage); W157/W160
extracted tarballs/archive yield 0 syft components. Source SBOM validation
remains green; no release script fix was needed. Remaining blockers are
unchanged: hosted workflow/dispatch evidence, container SBOM/provenance,
Docker publish/digests, remaining Action SHA pinning, and macOS build/signing/
notarization. See `docs/release/supply-chain-baseline.md` §12,
`docs/release/sbom-validation.md` §12, and
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w162-supplychain/`.

## 11. W166 local macOS arm64 build/smoke + signing/notarization scaffolding (2026-12-23)

Status: **local native macOS arm64 dist build + packaged-tarball live smoke
PASS; Developer ID signing/notarization automation added and locally tested
with offline shims + real ad-hoc codesign only.** Performed on branch
`swarm/w166-macos-release` with binaries built/packaged from clean base commit
`46e2a10abc1698d2236fdf116bce7f663f029fe4` (W166 then committed only
`scripts/release/**`, `.github/workflows/release.yml`, release docs, and
`RELEASE_CHECKLIST.md`; no Rust/crate/`Cargo.lock` changes). Host: macOS arm64
(Darwin 27.2.0 / Apple Silicon), pinned `rustc 1.96.0 (ac68faa20 2026-05-25)`
/ `cargo 1.96.0 (30a34c682 2026-05-25)`. GitHub Actions remains disabled
(`HTTP 422`), no hosted run occurred, no tag/release was created, and no Apple
Developer ID/notary credentials exist on the host
(`security find-identity -v -p codesigning` → `0 valid identities found`).
This is **local dry-run evidence only**; nothing here is Developer ID signed
or notarized.

- Host build setup (outside repo, no host package install): the host lacks
  `brew re2`/`pkg-config`, so an isolated static `libre2.a` was built from
  RE2 tag `2021-11-01` with clang++ into
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w166-macos/re2-prefix/`
  (`logs/re2-build.log` states RE2 2021-11-01) and a local `pkg-config` shim
  reported that prefix to `crates/backend/utils/adt/regexp_alt/build.rs`.
  This substitutes for the workflow's `brew install re2 pkg-config`; a hosted
  `macos-15` run with Homebrew `re2` is still required to confirm that lane.
  All Cargo caches/target/outputs live under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w166-macos/`; host
  `~/.cargo` was used read-only as the offline registry cache.
- Dist build:
  `CARGO_INCREMENTAL=0 TZ=UTC LC_ALL=C PGRUST_BUILD_ID=46e2a10 cargo build
  --profile dist --locked --offline --target aarch64-apple-darwin -p main_main
  -p initdb -p psql -p pg_controldata_cli -p pg_checksums_cli -p pg_waldump_cli
  --features main_main/full` — **526 s** (`8m46s`), exit 0, producing all six
  binaries plus 876-file staged `share/` (`logs/dist-build.log`).
- Binary checks (`logs/binary-checks.log`): all six are `Mach-O 64-bit
  executable arm64`; sizes/SHA-256:
  `postgres` 64,633,040 B
  `4650fd7a223760b022ad82fa45d36c127957814cfe00d2313e066041de66b541`;
  `initdb` 471,152 B
  `e0b97dc2511010e28e6f0555261e2d0e95ec0a084e365cd623f64caf93d1e5a3`;
  `psql` 1,331,008 B
  `924e3c591b3f2f45ffdb3b7d3151f6433767f70f5f2a0f20adcdea9f828ba951`;
  `pg_controldata` 555,120 B
  `656da5da502bfde55e11edb2f502194486bd2edccc8139ca44f1f5a4b85abc77`;
  `pg_checksums` 1,002,080 B
  `9d45706bf760789ed9b271e039a876c928b53e51477a05cd6922c32260a888fa`;
  `pg_waldump` 1,416,736 B
  `29cb66db3851d59436c865f86cb45091fe75ff7f3bc75cd3739777089c09b08e`.
  `otool -L` shows only system dylibs: `/usr/lib/libSystem.B.dylib` and
  `/usr/lib/libiconv.2.dylib` for all six, plus `/usr/lib/libc++.1.dylib` for
  `postgres`, `pg_checksums`, `pg_waldump` (no non-system/Homebrew dylibs).
  All six `--version` outputs and `--help` for `pg_controldata`/
  `pg_checksums`/`pg_waldump` pass; `codesign --verify --deep --strict`
  passes. Baseline signatures are **linker ad-hoc only**:
  `flags=0x20002(adhoc,linker-signed)`, `Signature=adhoc`,
  `TeamIdentifier=not set`, no hardened runtime, no trusted timestamp, not
  Developer ID, not notarized.
- Packaging (`scripts/release/build_release.sh` from the clean base tree, no
  `--allow-dirty`): `pgrust-0.4-beta-macos-arm64.tar.gz` is **32,620,645 B**,
  SHA-256
  `c3f475c1cbcbae0ea824d0c2b3929217d9b1f494de35928f99b83ee3395179ca`;
  sidecar and aggregate `SHA256SUMS` SHA-256
  `1aa2de4ca0d9288436150620617006f70828668e7548dd7248ebcac8cdeff63d`;
  `BUILD_INFO.json` 647 B SHA-256
  `e58be494f164fda489b11b57f6a99c1e06e9a55e4e57858335c14205e78a2c66`
  (`commit 46e2a10abc1698d2236fdf116bce7f663f029fe4`, target
  `aarch64-apple-darwin`, platform `macos-arm64`, profile `dist`, features
  `main_main/full`, `dirty: false`, `source_date_epoch: 1798021678`
  / `2026-12-23T10:27:58Z`, rustc/cargo 1.96.0, six-binary contract). Layout:
  916 tar members, single top-level `pgrust-0.4-beta-macos-arm64/` with docs,
  `BUILD_INFO.json`, `SHA256SUMS`, six `bin/` executables and `bin/share/`.
  A second packaging run produced a **byte-identical** tarball (`cmp` OK).
- Smoke: `scripts/release/smoke_release_tarball.sh --tarball
  pgrust-0.4-beta-macos-arm64.tar.gz --version 0.4-beta --platform macos-arm64
  --build-id 46e2a10` natively on macOS **PASS** (`SMOKE_OK`,
  `logs/smoke.log`): sidecar + in-tarball `SHA256SUMS` all OK (BSD `shasum`
  fallback), layout/docs, six-binary `--version`/`--help`, fresh `initdb`,
  `pg_controldata` (`pg_control version number: 1800`, no stderr),
  `pg_checksums --check` (0 bad, data checksum version 1, no stderr), live
  server on a private unix socket reporting `PostgreSQL 18.6 (pgrust
  0.4-beta, build 46e2a10) on aarch64-apple-darwin, 64-bit`, SQL +
  `pgrcolumnar` assertions, clean SIGINT shutdown, and bounded `pg_waldump`
  first-record + `--stats --limit 25` with no stderr. **No existing
  `build_release.sh` or `smoke_release_tarball.sh` change was needed**; the
  osx/BSD tar branch and `shasum` fallback worked natively.
- Signing/notarization automation added:
  `scripts/release/sign_macos.sh`, `scripts/release/notarize_macos.sh`,
  `scripts/release/test_sign_macos.sh`; wired into
  `.github/workflows/release.yml` `build-macos` (Developer ID sign before
  packaging via temporary keychain, notarize a staged `ditto` zip of the
  signed binaries/share after smoke; absent secrets keep prerelease ad-hoc
  with warning and fail closed for non-prerelease/partial secret sets). Modes
  and secret handling
  are documented in `docs/release/process.md` §7.
  `scripts/release/test_sign_macos.sh` passes offline (shim tests for
  `--check`/`--dry-run`/sign/verify-only/import-cert cleanup/secret
  non-disclosure/notarytool Accepted+rejected+staple/key-file/keychain
  profile, plus a real ad-hoc codesign round trip on a tiny Mach-O).
  Local real run of `sign_macos.sh --adhoc-test` on copies of the six built
  binaries (`logs/adhoc-signing.log`, `out/adhoc-signing-report.json`) signed
  with `-`, `--options runtime`, `--timestamp=none`, verified each with
  `codesign --verify --deep --strict`, and produced
  `flags=0x10002(adhoc,runtime)`/`Signature=adhoc`; report explicitly marks
  `production: false`, `ad_hoc_test: true`, `notarized: false`,
  "AD-HOC TEST SIGNATURE ONLY — NON-PRODUCTION; NOT Developer ID signed;
  NOT notarized". The shipped tarball binaries were **not** modified by this
  test (copies only; tarball remains linker-ad-hoc). `sign_macos.sh --check`
  with a placeholder Developer ID on this host fails closed (identity not
  found); `notarize_macos.sh --check` fails closed on tarball input and on
  missing `APPLE_NOTARY_*` credentials (Xcode `xcrun notarytool` is present
  on the host, but no notary credentials were exercised). **No real Developer
  ID signing or Apple notarization happened.**
- Evidence saved outside the repo under
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w166-macos/` (`README.md`,
  `logs/dist-build.log`, `logs/re2-build.log`, `logs/binary-checks.log`,
  `logs/package.log`, `logs/smoke.log`, `logs/adhoc-signing.log`,
  `logs/test-sign-macos.log`, `out/`, `out-rerun/`, `re2-prefix/`, `bin/`).
- Remaining blockers after W166: Apple Developer ID Application certificate +
  password + identity and App Store Connect notary API key secrets, first
  real Developer ID signing + notarytool submission/Accepted verdict +
  stapling decision/verification, hosted `macos-15` run with Homebrew `re2`
  (Actions disabled `HTTP 422`), tag-triggered `release.yml` draft run +
  provenance attestation verification (`gh attestation verify`), container
  SBOM/Docker publish, remaining Action SHA pinning, and macOS x86_64/
  universal/PGO artifacts.

## 12. W168 local Linux container image packaging + live validation (2026-12-23)

Status: **local prebuilt-tarball container image build, reproducible OCI
export, non-root + entrypoint live smoke, and container SBOM validation PASS
for Linux aarch64 and x86_64 (x86_64 under Docker emulation). Local-only: no
registry push, tag, release, signing, or provenance attestation was created;
hosted Actions remains disabled (`HTTP 422`).** Performed on branch
`swarm/w168-container-release` based on clean current-main commit
`f1f6ea6c2e23d1c32b43e26bc33e9bb0c806820b` (`Cargo.lock` SHA-256
`eca614ee89e6023e83eb31ac839071bec1a7ecb9c5e53acf0c2de243c0bbf823`); evidence
under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/`. The
artifact/container builds used the clean base commit; W168's branch commit
adds only `scripts/release/**` container scripts/assets, `verify-all.sh`
offline wiring, docs, and `RELEASE_CHECKLIST.md` (no crate/`Cargo.lock`
changes).

### 12.1 New container packaging path

- `scripts/release/build_container_image.sh` consumes an already-built
  `pgrust-<version>-linux-<platform>.tar.gz` + `.sha256` sidecar; validates
  sidecar hash, internal `SHA256SUMS` (including W260 operator-payload files if
  present), `BUILD_INFO.json` (`schema_version: 1`,
  dist profile, `main_main/full`, `dirty: false` unless `--allow-dirty`,
  version/commit/platform/target), single top-level layout, docs, six
  executable ELF64 binaries with matching e_machine, `bin/share/{postgres.bki,
  timezone,extension}`; W260 operator payload dirs stay in the release tarball
  and are **not** copied into the minimal runtime image; supports `--check`, `--dry-run`,
  `--base-image` (digest-pinned required), `--tag`, `--load`, `--output-oci`,
  `--docker-archive`, `--metadata-out`, `--source-date-epoch`, `--version`,
  `--commit`, `--allow-dirty`; rejects `--push` (no push path). Stages a
  deterministic minimal context (normalized modes/mtimes) and runs buildx
  with `--platform linux/{arm64,amd64}`, pinned Dockerfile, OCI exporter
  `rewrite-timestamp=true`.
- `scripts/release/container/Dockerfile`: runtime base
  `postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`
  (`postgres:18`, PostgreSQL `18.7-1.pgdg13+5`, Debian 13.8 trixie glibc
  2.41). Copies six pgrust binaries (including pgrust `psql`) + `share/` to
  `/usr/local/bin/`, docs/`BUILD_INFO.json`/`SHA256SUMS`/LICENSE/NOTICE to
  `/usr/share/doc/pgrust/`; removes stock server-side/conflicting binaries
  while retaining client tools (`pg_dump`, `pg_restore`, `pg_basebackup`,
  `pg_isready`, `pgbench`, ...); sets `USER postgres` (uid 999),
  `PGDATA=/var/lib/postgresql/18/docker` (inherited), `VOLUME
  /var/lib/postgresql`, `STOPSIGNAL SIGINT`, healthcheck `pg_isready -h
  /var/run/postgresql`, OCI + `dev.pgrust.build.*` labels (version, full
  commit, build id `f1f6ea6`, created `2026-12-23T10:52:34Z`, AGPL license,
  artifact SHA-256, base digest).
- `scripts/release/container/entrypoint-wrapper.sh`: installed as
  `docker-entrypoint.sh`; sources unmodified `docker/entrypoint.sh` staged as
  `docker-entrypoint.pgrust.sh` and overrides only `docker_process_sql` to set
  `PGHOST=/var/run/postgresql` (pgrust `psql` defaults bare socket to `/tmp`,
  unlike stock C/Debian psql; discovered during live validation). Existing
  `docker/entrypoint.sh` was not edited.
- `scripts/release/smoke_container_image.sh`: bounded live smoke as image
  default user, no host mounts, `--network none`, explicit image platform,
  temp container cleanup; direct binary smoke + detached default-entrypoint
  smoke (waits for initdb temp phase marker, checks PG18 PGDATA, psql SQL,
  `pg_isready`, clean SIGINT stop exit 0).
- `scripts/release/generate_container_sbom.sh`: scans OCI/docker archive
  read-only with pinned syft 1.58.0 in Docker (`--user` host uid, `--tmpfs
  /tmp:rw,mode=1777`, `--select-catalogers=-file`), validates CycloneDX
  JSON/root/OS packages, optionally compares source SBOM. No upload/signing.
- `scripts/release/test_build_container_image.sh`: 40 hermetic offline checks
  (fake docker stub/missing tools, fixture tarballs) wired into
  `scripts/ci/verify-all.sh --lane script-dry-runs`.

### 12.2 Fresh source binaries/tarballs (W165 pg_checksums included)

Unlike reusing W157/W160 tarballs (built before W161/W165), W168 rebuilt
current commit `f1f6ea6c2e` dist binaries from clean `git archive` snapshot in
digest-pinned Debian 12 builder images with Rust `1.96.0`:

- arm64 builder `w168-arm64-builder:rust1.96` (from
  `rust@sha256:a339861...`; image `sha256:50985ea8...`): dist build **9m03s**
  (`logs/arm64-dist-build.log`).
- x86_64 builder `w160-x86-builder:rust1.96` (existing W160 builder from same
  pinned base; image `sha256:b9238145...`): dist build **15m10s** under
  emulation (`logs/x86_64-dist-build.log`).
- All six binaries per arch: max symbol `GLIBC_2.34`
  (`logs/{arm64,x86_64}-binary-checks.log`); sizes/SHA-256 recorded in
  `image/{arm64,x86_64}/metadata.json` (`binary_sha256`).
- Packaged twice each from a clean local clone with `build_release.sh`
  (`dirty: false`, `source_date_epoch: 1798023154`); reruns byte-identical:
  - `pgrust-0.4-beta-linux-aarch64.tar.gz`: 33,809,557 B, SHA-256
    `97b6218d0c84da25e627ee8958d7b70ed30c0198cf72b9e51327e8a3f28825ae`.
  - `pgrust-0.4-beta-linux-x86_64.tar.gz`: 36,500,462 B, SHA-256
    `6b35166893e621feab67c211ea6c9fa007c30fcf8361a643eb4e2677db575cb9`.
- Fresh source SBOM at current commit (cargo-cyclonedx 0.5.10, 27 s):
  CycloneDX 1.5, root `main_main 0.1.0`, 1,046 components (916 path + 130
  registry), all present in 1,161-package `Cargo.lock`, 1,942,100 B, SHA-256
  `909f50e74935b1a411dab65d6743da048824daf51d1c1a399e8c363173527a7a`.

### 12.3 Image build results, reproducibility, and smoke

Commands (per arch, local only; `--arch arm64|amd64|x86_64`):
```bash
scripts/release/build_container_image.sh --check --tarball <tar.gz> --arch <arch>
scripts/release/build_container_image.sh --dry-run --tarball <tar.gz> --arch <arch> \
  --output-oci <oci.tar> --metadata-out <meta.json>
scripts/release/build_container_image.sh --tarball <tar.gz> --arch <arch> \
  --tag pgrust-local:0.4-beta-{arm64|amd64} --load \
  --output-oci <oci.tar> --metadata-out <meta.json>
scripts/release/smoke_container_image.sh --image <tag> --version 0.4-beta --build-id f1f6ea6
scripts/release/generate_container_sbom.sh --archive <oci.tar> --archive-format oci \
  --version 0.4-beta --output <container.cdx.json> --source-sbom <source.cdx.json>
```

| Item | linux/arm64 | linux/amd64 (emulated smoke/build) |
| --- | --- | --- |
| build duration | 9 s | 11 s |
| OCI archive bytes / SHA-256 | 202,885,120 / `083f74d12a7764913daa4cf8e8e8838bfb6ef753462ad2439996212587fba9c1` | 206,508,032 / `151fbc711ae9ba48eb5f3a4b19fbdcab7f7242cd400a15c3ac971f97a348c53c` |
| manifest/loaded image ID | `sha256:ea26eb2a18d7a029168a3e567b11a484e32ce66bee20c7e11291ace3e4e2c1e5` | `sha256:b358e83eb736dd16f3338c4d57f1645aad26af17a99a4b81f4d3ea89d5c9a7fd` |
| config digest | `sha256:7c3c5d8c93676b1f0250c398a26615a3103ede115f647d0e31cef4a523f42c2d` | `sha256:2473a153e0a2bac5ce626cd394da276e49fb3e447386accb661dc4e94dc53263` |
| image inspect size / layers | 806,186,378 B / 17 | 793,818,782 B / 17 |
| rerun OCI | byte-identical (`cmp`) | byte-identical (`cmp`) |
| smoke | PASS 7 s | PASS 11 s (QEMU emulation) |

- Reproducibility: two builds per arch with identical tarball/epoch/base
  produced byte-identical OCI archives, manifest digests, config digests, and
  archive SHA-256 (buildx `rewrite-timestamp=true` + `SOURCE_DATE_EPOCH`).
  `--docker-archive` was additionally exercised on arm64 (docker-save
  202,887,168 B SHA-256 `8fd0532b...8fb8`); OCI is canonical.
- Smoke PASS details: config `User=postgres`, direct run uid/gid 999 non-root,
  all six versions/help, docs/share, fresh `initdb`, `pg_controldata` 1800 no
  stderr, `pg_checksums --check` 0 bad/version 1, server `SELECT version()` =
  `PostgreSQL 18.6 (pgrust 0.4-beta, build f1f6ea6) on
  {aarch64,x86_64}-unknown-linux-gnu, 64-bit`, SQL/columnar assertions,
  bounded `pg_waldump`, clean SIGINT; detached default entrypoint with
  `POSTGRES_PASSWORD` reached ready, created
  `/var/lib/postgresql/18/docker/PG_VERSION=18`, passed psql SQL and
  `pg_isready`, and stopped with exit 0; no host mounts, `--network none`, no
  leftover containers. An earlier smoke attempt caught the pgrust-psql
  `/tmp` socket mismatch (fixed with the wrapper) and a temp-server race
  (fixed by waiting for the entrypoint init-complete marker).
- Container SBOMs (pinned syft 1.58.0): each 153 components = 148 Debian
  `pkg:deb` OS packages + Debian 13.8 OS + 4 gosu Go modules, root
  `pgrust 0.4-beta`; arm64 stored file SHA-256
  `3fc83d0dec82d644e9c796561908024905d5bd25443ae20285e4c6d0b7fda86f`
  (400,105 B), x86_64
  `14ed985fe613b521821ab39b96b095ac38fe4f4eb80e2c7ff3a3737d84bd6670`
  (399,774 B). syft did not identify pgrust binaries as package components
  (documented gap); source SBOM overlap 0 `(name,version)`. See
  [`sbom-validation.md`](sbom-validation.md) §13.

### 12.4 Remaining blockers after W168

Registry push/publish + immutable digest recording (no registry credentials
used; no published multi-arch manifest/tag promotion), hosted workflow job /
GitHub Actions run evidence (`HTTP 422`), image signing (`cosign`/notation
approval) and provenance/SBOM attestation/verification, registry-image SBOM
attachment, syft pgrust-binary non-identification gap, base-image policy
(18.7 client tools on Debian 13 vs pgrust-reported 18.6 compatibility; root
`Dockerfile` remains old 18.6 base with tag-pinned `RUST_IMAGE`), native
x86_64 host smoke (current x86_64 smoke emulated on arm64 Docker), and
existing macOS Developer ID/notarization, Action SHA pinning, and
tuned/PGO/universal blockers. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/`
(`README.md`, `logs/`, `out/`, `image/`, `sbom/`).

## 13. W261 local macOS arm64 real rebuild + packaged smoke of the W260 payload layout (2026-12-31)

Status: **local native macOS arm64 `dist` rebuild of all six binaries +
`build_release.sh` packaging of the W260 operator-payload layout + packaged
live smoke PASS.** Performed on branch `swarm/w261-w260-tarball-live` whose
base is clean `32d7a0a702ba4290cd8087e6a1041d3947812057`; W261 commits only
documentation (no Rust/crate/`Cargo.lock`/release-script changes). Host: macOS
arm64 (Darwin 27.2.0, macOS 27.2.1), pinned `rustc 1.96.0 (ac68faa20
2026-05-25)` / `cargo 1.96.0 (30a34c682 2026-05-25)`. No upload, tag/release,
signing/notarization credential, or hosted GitHub Actions run occurred
(Actions remains disabled).

Build and environment:

- Isolated evidence tree outside the repo at
  `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w261-macos-w260-tarball/`
  (`out/`, `out-rerun/`, `smoke/`, `logs/`, `re2-prefix/`, `bin/pkg-config`,
  `target/`, `validate.sh`); the main worktree was verified clean (`git
  status --porcelain` empty, `HEAD=32d7a0a702...`) before build/packaging.
- Isolated static RE2 2021-11-01 prefix and a local `pkg-config` shim (copied
  from the W166 evidence pattern, paths rewritten to the W261 prefix; host has
  no `pkg-config`/brew re2); `PKG_CONFIG` pointed at the shim.
- Target dir seeded by copy-on-write clone of the W166 `target/` cache, so
  this is **not** a cold build; local crates rebuilt. Env:
  `CARGO_TARGET_DIR` isolated, `CARGO_INCREMENTAL=0`, `TMPDIR` isolated,
  `LC_ALL=C`, `TZ=UTC`, `PGRUST_BUILD_ID=32d7a0a`.
- Command: `cargo build --profile dist --locked --offline --target
  aarch64-apple-darwin -p main_main -p initdb -p psql -p pg_controldata_cli
  -p pg_checksums_cli -p pg_waldump_cli --features main_main/full`; rc 0,
  `Finished dist profile [optimized] target(s) in 6m 46s` (`real 406.52 s`,
  `user 886.85 s`, `sys 66.92 s`, start `2026-12-31T04:53:05Z`, end
  `2026-12-31T04:59:51Z`).
- All six binaries are Mach-O 64-bit arm64 and link only
  `/usr/lib/libc++.1.dylib`, `/usr/lib/libiconv.2.dylib`, and
  `/usr/lib/libSystem.B.dylib`; all six are linker ad-hoc signed
  (`flags=0x20002(adhoc,linker-signed)`), **not Developer ID signed or
  notarized**. Binary sizes/SHA-256 and `otool -L`/`codesign -dvv` output are
  in `logs/binary-checks.log`; `bin/share/` contains 876 files.

Packaging (W260 layout, no `--allow-dirty`):

- `scripts/release/build_release.sh --version 0.4-beta --commit
  32d7a0a702ba4290cd8087e6a1041d3947812057 --target aarch64-apple-darwin
  --platform macos-arm64 --bin-dir <dist> --share-dir <dist/share> --out-dir
  <out> --profile dist --features main_main/full --source-date-epoch
  1798692037`, called twice into `out/` and `out-rerun/`; both rc 0 and
  `cmp` byte-identical.
- `pgrust-0.4-beta-macos-arm64.tar.gz`: **35,358,482 B**, SHA-256
  `b21b44effc6c5dcead761f4ea8672defc6ae4dc374ffd8086edd36f33f8c8e94`;
  sidecar `.sha256` file SHA-256
  `2695eb75dd46783abc59a6be2a1e8812723e27e4bb2886cce69787d0a3ac14cb`
  and aggregate `SHA256SUMS` identical to it; `BUILD_INFO.json` 748 B
  SHA-256 `b54db98a6b82e9f09b46856e26abef38fdc7e9a7ebd7707e5e52a1a44674a936`
  with `dirty: false`, `profile: dist`, `features: main_main/full`,
  `source_date_epoch: 1798692037` / `source_date_utc:
  2026-12-31T04:40:37Z`, all six `binaries`,
  `payload_dirs: ["deploy", "docs/runbooks", "scripts/ops"]`, and layout
  `bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}, deploy/, docs/runbooks/, scripts/ops/`.
- Tar inspection: 1,056 members total; extracted tree = 1,013 files + 43
  directories under a single `pgrust-0.4-beta-macos-arm64/` root, 1,012
  in-tarball `SHA256SUMS` entries (verified by `shasum -a 256 -c`), payload =
  124 files (`scripts/ops` 74, `deploy` 43, `docs/runbooks` 7), payload dirs
  present in the tar, 79 executable files, no symlinks, all dirs 0755, all
  non-executable files 0644, and zero official PostgreSQL 18 tools
  (`pg_dump`/`pg_restore`/`pg_basebackup`/`pg_verifybackup`/`pg_upgrade`/
  `pg_rewind`/`pg_ctl` etc.) under `bin/`.

Packaged smoke and preflight:

- `scripts/release/smoke_release_tarball.sh --tarball
  <out>/pgrust-0.4-beta-macos-arm64.tar.gz --version 0.4-beta --platform
  macos-arm64 --build-id 32d7a0a` exited 0: sidecar/internal/aggregate
  checksums, W260 payload dirs/key files/`BUILD_INFO` checks, packaged
  `scripts/ops/single_node_preflight.sh --help` and missing-tree `--json`
  default `<root>/deploy` resolution, official PG18 tool absence, six binary
  version/help, fresh `initdb`, `pg_controldata` 1800, `pg_checksums` 0 bad /
  data checksum version 1, live server/psql SQL + columnar assertions
  (`PostgreSQL 18.6 (pgrust 0.4-beta, build 32d7a0a) on
  aarch64-apple-darwin, 64-bit`), bounded `pg_waldump`, and clean SIGINT
  shutdown; final line `SMOKE_OK` / notice
  `pgrust-0.4-beta-macos-arm64.tar.gz passed layout, operator payload/preflight, checksum, pg_controldata/pg_checksums/pg_waldump, and live SQL/columnar smoke`.
- Independently ran the extracted packaged preflight
  `scripts/ops/single_node_preflight.sh --json --pgrust-dir <extracted> --pg-bin
  /Users/nx3/hb/bin` (host official PostgreSQL 18.7 tools) with no
  `--backup-env`/`--data-dir`: exit 0, `tool: single_node_preflight.sh`,
  22 PASS / 2 WARN / 0 FAIL, WARN only `backup_env` and `data_dir` (optional
  inputs omitted), and `metadata.deploy_dir` resolved the unpacked
  `<root>/deploy` by default (no `--deploy-dir` passed); `metadata.pg_bin`
  `/Users/nx3/hb/bin`, `postgres_version: pgrust 0.4-beta (PostgreSQL 18.6
  compatible)`. JSON output in `logs/preflight-packed.json`.

Remaining limits: local macOS arm64 only; the target cache was seeded from
W166 rather than cold; linker ad-hoc signing only (no Developer ID signature/
notarization/stapling); Linux x86_64/aarch64 real W260-layout tarball rebuilds
were subsequently covered by W262 (§14); no upload/tag/release; no hosted
Actions run; official
PostgreSQL 18 backup/restore/client tools, `docs/production/`, and repo-only
trees (`scripts/replication`, `scripts/ci`, `crates/`) are still not packaged,
and some packaged `scripts/ops` helpers still need a repo checkout; preflight
did not verify online server encoding, backup/restore/PITR, fsync/power-loss,
soak, audit/signing, or HA; pgrust remains `v0.4-beta`,
`production_supported=false`, not recommended for production. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w261-macos-w260-tarball/`.

## 14. W262 local Linux aarch64 + x86_64 real rebuild + packaged smoke of the W260 payload layout (2026-12-31)

Status: **local Docker Linux aarch64 (native container on arm64 host) and
Linux x86_64 (`linux/amd64` under emulation) `dist` rebuilds of all six
binaries + `build_release.sh` W260-payload packaging + source SBOM +
`assemble_release_assets.sh` + packaged live smoke + preflight with official
PG18.7 tools all PASS.** Clean source commit
`cacf4547c72a2b7fe1dbb030bc2f513878c7d838` (`main` after W261 merge). W262
commits documentation only (no Rust/crate/`Cargo.lock`/release-script changes).
No tag/release, upload, registry push, signing, provenance attestation, or
hosted GitHub Actions run occurred.

Environment and isolation:

- Host macOS arm64 (Docker client/server 29.10.2, OrbStack), 18 CPUs, Docker VM
  memory ~31.5 GiB. Builders:
  - `linux/arm64`: `w168-arm64-builder:rust1.96` (image ID
    `sha256:50985ea8dd727acc7e8bf48c38761656fd9fc516f716fa242b8bc2c388e29912`).
  - `linux/amd64`: `w160-x86-builder:rust1.96` (image ID
    `sha256:b9238145198e7778b7ca9d5e78d5219645b483b66e693bb9036713b5e12743fe`).
  Both originate from digest-pinned Debian 12
  `rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`
  with `libre2-dev`, `pkg-config`, `python3`, `procps`, and exact
  `rustc 1.96.0 (ac68faa20 2026-05-25)` / `cargo 1.96.0 (30a34c682 2026-05-25)`
  (`RUSTUP_TOOLCHAIN=1.96.0`).
- All steps ran in disposable `w262-*` containers with `--rm` (0 containers
  left afterwards; other host services untouched). Build containers ran with
  `--network none`, read-only `/repo` checkout of the clean commit
  (`dirty_count=0` before and after), read-only isolated `CARGO_HOME` cloned
  per arch from W157/W160 caches, and separate `CARGO_TARGET_DIR` and `out/`
  dirs under `/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w262-linux-w260-tarball/`.
  Host `~/.cargo` was never mounted writable.
- `cargo fetch --locked --offline --target <triple>` passed for both triples
  before building. Target dirs were seeded by `cp -cR` copy-on-write clones of
  the W157 (aarch64) and W160 (x86_64) `target/` caches, so **these are not
  cold builds**.

Build and binary checks:

- Command per arch: `cargo build --profile dist --locked --offline --target
  <triple> -p main_main -p initdb -p psql -p pg_controldata_cli
  -p pg_checksums_cli -p pg_waldump_cli --features main_main/full` with
  `PGRUST_BUILD_ID=cacf454`, `CARGO_INCREMENTAL=0`, `LC_ALL=C`, `TZ=UTC`.
- The two builds ran in parallel; total wall **862 s**. Per-arch `time -p`
  real: aarch64 **552.84 s** (`BUILD_RC=0`), x86_64 **803.84 s** (`BUILD_RC=0`).
- All six binaries per arch are stripped ELF64 PIE (`Machine: AArch64` for all
  six aarch64, `Machine: Advanced Micro Devices X86-64` for all six x86_64)
  with max symbol version **`GLIBC_2.34`** (fail-closed Python check on
  `objdump -T` symbols passed for all 12 binaries). Binary sizes, SHA-256, and
  `ldd` output are in `logs/dist-build-aarch64.log` and
  `logs/dist-build-x86_64.log`; `bin/share` staged 876 files per arch.
- `postgres` size/SHA-256: aarch64 67,750,088 B
  `8ecf83b82bda7ba8a4cc084fdcfb86a4c5b3d89702a2a02cd6eed3a2d20a9a19`;
  x86_64 78,073,696 B
  `95c0dedac701bdf67beb7c98bf8d22d0c2631498b71336f1fae838411204697f`.

Packaging, SBOM, and `assemble_release_assets.sh`:

- `scripts/release/build_release.sh` (no `--allow-dirty`, `dirty: false`,
  `profile: dist`, `features: main_main/full`, `source_date_epoch: 1798694776`
  / `2026-12-31T05:26:16Z`, `PGRUST_BUILD_ID=cacf454`) run twice per arch into
  separate `out` and `out-rerun` dirs; both pairs `cmp` byte-identical and
  `.sha256` sidecars verified. `BUILD_INFO.json` carries all six `binaries`,
  `payload_dirs: ["deploy", "docs/runbooks", "scripts/ops"]`, and the W260
  layout:

  | Platform | Tarball bytes | Tarball SHA-256 | `BUILD_INFO` bytes / SHA-256 |
  | --- | ---: | --- | --- |
  | linux-aarch64 | 36,739,563 | `24cb35ca7f46d4b63ef4684fa054bba3547f255689d256000da1ce0e0b19c131` | 755 / `d368e1e437861eeeaa6d0e85df4756d45f0013428a0c436c868fe7ef8ee9c770` |
  | linux-x86_64 | 39,590,690 | `4ceead49ded71b13d98e1a1081b95a981ab0e4fb36b4f0aa5cc74bb2f480048b` | 753 / `6c65bfa3cd2e5f62c57edbec41e3083c015f4012030be9a65dadc88fff65057e` |

- Fresh source SBOM with pinned `cargo-cyclonedx 0.5.10` (arm64 builder,
  `--local` mode, `--network none`, `SOURCE_DATE_EPOCH` 1798694776):
  `sbom/pgrust-0.4-beta-source.cdx.json`, **1,942,179 B**, SHA-256
  `0359c053d0b6ab6e740fa052431fb81de7b3f78e6b960d96606158f0e0249b1f`,
  CycloneDX 1.5, root `main_main 0.1.0`, **1,046 components** (916 path + 130
  registry, 148 licensed), all present in `Cargo.lock` (**1,162** packages,
  SHA-256 `34427d437fd92f2ffa01d54748118b32085bae21eef6ecc5233156db03fa109c`).
- `scripts/release/assemble_release_assets.sh --version 0.4-beta --commit
  cacf4547c72a2b7fe1dbb030bc2f513878c7d838 --sbom ... --dist-dir <dist>
  --lockfile ... --platform linux-aarch64 --platform linux-x86_64` passed
  (validating the W260 `payload_dirs`/layout contract on real Linux
  tarballs), rerun + `--verify-only` matched byte-for-byte, and
  `shasum -a 256 -c SHA256SUMS` reported all three files OK. Aggregate
  `SHA256SUMS` SHA-256
  `19c1d95e209674a8306e156f5e25367c3176fc3a0e6eb821cc47255ca3b433ac`;
  `MANIFEST.txt` 1,148 B SHA-256
  `7aafbe5f52344d04dddc7b340c45a5b958438407a02b717c1dcc6b4dfb12833c`
  (`MANIFEST.txt` lists the two Linux platforms only and notes official
  PostgreSQL 18 tools are not included; the macOS W261 tarball was not copied
  into or uploaded with this local bundle).

Inspection, smoke, and preflight:

- Per-tar extraction checks were **identical on both platforms**: 1,056 tar
  members, single top-level root, 1,013 extracted files + 43 directories,
  1,012 `SHA256SUMS` entries all verified OK, payload 124 files
  (`scripts/ops` 74, `deploy` 43, `docs/runbooks` 7), `bin/share` 876 files,
  79 executable files, 0 symlinks, 0 non-0755 dirs, 0 non-0644 non-executable
  files, and 0 official PG18 tools under `bin/`.
- Packaged `smoke_release_tarball.sh --version 0.4-beta --platform
  linux-<arch> --build-id cacf454` **passed (`SMOKE_OK`)** twice per arch:
  1. In disposable `postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579`
     containers with matching `--platform`, `--network none --user postgres`
     (sidecar, 1,012 in-tarball checksums, W260 payload/preflight/official-tool
     absence checks, six binaries `--version`/`--help`, fresh `initdb`,
     `pg_controldata` 1800, `pg_checksums` 0 bad/version 1, live SQL/columnar
     with `PostgreSQL 18.6 (pgrust 0.4-beta, build cacf454) on
     {aarch64,x86_64}-unknown-linux-gnu, 64-bit`, clean SIGINT, bounded
     `pg_waldump`).
  2. As root inside each Debian 12 builder container with `--network none`,
     exercising the script's root→`runuser -u pgrust` re-exec path (`SMOKE_OK`).
- Extracted `scripts/ops/single_node_preflight.sh --json --pgrust-dir
  <extracted> --pg-bin /usr/lib/postgresql/18/bin` run inside the `postgres`
  image (official `pg_dump (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)` and
  sibling official tools, no `--deploy-dir`, no `--backup-env`/`--data-dir`):
  exit **0** on both platforms, `tool: single_node_preflight.sh`, **22 PASS /
  2 WARN / 0 FAIL** (`result: WARN`, only `backup_env` and `data_dir` WARN for
  omitted optional inputs). All nine official tool checks (`tools.pg.pg_dump`,
  `pg_restore`, `psql`, `pg_basebackup`, `pg_verifybackup`, `pg_waldump`,
  `initdb`, `postgres`, `pg_dumpall`) PASS and all eight unit/env baseline
  checks PASS; `metadata.deploy_dir` resolved `<extracted>/deploy` and
  `metadata.pg_bin` `/usr/lib/postgresql/18/bin` (JSON in
  `logs/preflight-linux-{aarch64,x86_64}.json`).

Remaining limits: local Docker evidence on an arm64 host — x86_64 build and
smoke ran under `linux/amd64` emulation rather than a native x86_64 host;
target caches were seeded from W157/W160 (not cold); no upload, tag, GitHub
Release draft, registry push, signing, provenance attestation, or hosted
Actions run; the local `dist/` bundle covers only the two Linux platforms
(macOS W261 tarball not copied or merged into it); official PostgreSQL 18
tools, `docs/production/`, and repo-only trees remain unpackaged and some
`scripts/ops` helpers still need a repo checkout; preflight/smoke do not prove
online encoding via preflight alone, backup/restore/PITR RTO/RPO, power-loss/
fsync, active/72h soak, external audit, or HA; pgrust remains `v0.4-beta`,
`production_supported=false`, not recommended for production. Evidence:
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w262-linux-w260-tarball/`.


## 15. W263 packaged operator-payload standalone audit and minimal fixes (2026-12-31)

Status: **audit of an unpacked W262 `linux-aarch64` tarball plus minimal
payload/test/doc fixes, verified by offline fixture packaging and in the
Digest-pinned Debian 12 builder container.** No Rust/Cargo.lock change, no
tarball rebuild/release/upload, no hosted run; the W261/W262 tarballs retain
their pre-W263 payload until rebuilt.

Audit baseline: extracted
`pgrust-0.4-beta-linux-aarch64.tar.gz` (W262) under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w263-audit/tarball/` and ran the
packaged `scripts/ops/test_*.sh` suites inside the arm64 Debian 12 builder
(`--network none --platform linux/arm64`, read-only mount, non-root `tester`).
Pre-fix results: 28/30 shell test suites passed; `test_preflight_upgrade.sh`
failed because the default share fallback looked only for repo
`crates/bin/initdb/share` and missed the packaged `bin/share`; and
`test_wal_archive_crypt.sh` failed on Debian `mawk 1.3.4`, which rejects the
ERE interval `{64}`. Python checks that need source trees failed in the
unpacked tree (`scripts/ops/test_memory_views.py`,
`scripts/ops/test_monitoring_dashboards.py --json`, and one
`deploy/monitoring/tests/test_dashboards.py` case), and
`deploy/ha/pgrust-ha.service` referenced unpackaged
`docs/production/etcd-ha-supervisor.md` in `Documentation=` and comments;
`deploy/monitoring/live_observability_drill.sh` carried a host-specific default
artifact directory.

Fixes (all within existing W260 payload files; directory/file counts unchanged):

1. `scripts/ops/preflight_upgrade.sh`: when no explicit `--share-dir` or
   `--pgrust-bin` hint is supplied, try `<script-root>/bin/share/postgres.bki`
   before the repository fallback; explicit flags keep their fail-closed
   behavior. `scripts/ops/test_preflight_upgrade.sh` prefers
   `$ROOT_DIR/bin/share` when present, adds a `share-fallback` case
   (unsetting `PGRUST_BIN`/`CURRENT_PGRUST_BIN`/`PGRUST_PGSHAREDIR`), and the
   metadata `share_dir` resolves the packaged share.
2. `scripts/ops/test_wal_archive_crypt.sh`: 64-hex WAL name validation uses
   `length($12) != 64 || $12 !~ /^[0-9a-f]+$/` for POSIX `awk`/`mawk` instead
   of an ERE interval.
3. `deploy/ha/pgrust-ha.service`, `deploy/ha/README.md`,
   `docs/runbooks/ha-production-deployment.md`: remove the unpackaged
   `docs/production/etcd-ha-supervisor.md` `Documentation=` entry and mark the
   repo-only design/lab docs as repository-only; `scripts/ha/check_ha_units.sh`
   and `scripts/ha/test_ha_systemd_units.sh` require exactly the packaged
   runbook entry and reject `docs/production/` references.
4. Repo-only Python contract tests: `scripts/ops/test_memory_views.py`,
   `scripts/ops/test_monitoring_dashboards.py`, and
   `deploy/monitoring/tests/test_dashboards.py` detect a packaged layout
   (`BUILD_INFO.json` present, `Cargo.toml` absent) with missing source inputs
   and emit an explicit repo-only SKIP (exit 77; `--json` reports
   `status: SKIP`; unittest uses `skipTest`) while keeping full checks in a
   repository checkout. `test_monitoring_dashboards.py --self-test` still runs
   offline against the packaged dashboard (`10 passed, 0 failed`).
5. `deploy/monitoring/live_observability_drill.sh`: remove the host-specific
   default artifact directory; `--artifact-dir` or `PGRUST_ARTIFACT_DIR` is
   required for `--check`/`run` (empty/unset fails closed with usage), while
   `--dry-run` is unchanged. `deploy/monitoring/README.md` example uses a
   neutral `/path/to/...` placeholder; `scripts/ops/test_observability_live_drill.sh`
   asserts `--help` contains no host-specific `/Users/` path.
6. `scripts/release/test_build_release.sh` extends the offline fixture tarball
   checks to assert packaged HA unit `Documentation=` (only the packaged
   runbook, exactly one line), packaged `test_preflight_upgrade.sh` passing via
   tarball `bin/share` fallback (`share-fallback` case PASS), packaged
   `test_memory_views.py` exit 77 repo-only SKIP, packaged
   `test_monitoring_dashboards.py --json` SKIP exit 77 and `--self-test` pass,
   and packaged `deploy/monitoring/tests` `unittest` suite `OK (skipped=1)`.
   Count grows **87→93 passed / 0 failed**; payload counts stay 124 files
   (scripts/ops 74, deploy 43, docs/runbooks 7).

Re-verification on a copy of the unpacked W262 tarball with the fixed files
overlaid, inside the same `--network none` arm64 Debian 12 builder as non-root
`tester`: **29/29 packaged `scripts/ops/test_*.sh` suites pass** (the 30th
`test_*.sh` file, `test_offsite_worm_fixture_provider.sh`, is a fixture
provider helper, not a suite); `test_wal_archive_crypt.sh` **182 passed / 0
failed**; `test_preflight_upgrade.sh` passes with the new `share-fallback`
case (`7 marker + 1 share-fallback + 7 CRC + 2 optional-tool failure + 1
checksum-disabled + 2 legacy-current + 2 scan-v03 cases`);
`test_single_node_preflight.sh` **238 passed / 0 failed**; packaged
`test_memory_views.py` prints `SKIP (repo-only source inputs absent ...)` and
exits 77; `test_monitoring_dashboards.py --json` emits `status: SKIP` and exits
77; `--self-test` **10 passed / 0 failed**; packaged
`deploy/monitoring/tests` `unittest discover` **17 tests OK (skipped=1)**.
Local repository runs keep full checks (`memory-views contract: OK`, monitoring
contract PASS, self-test 10/0), `test_build_release.sh` **93 passed / 0
failed**, `test_observability_live_drill.sh` **13 passed / 0 failed**,
`test_preflight_upgrade.sh` and `test_single_node_preflight.sh` pass, and
`verify-all.sh --lane script-lint` / `doc-paths` / `security-ratchet` pass.
Audit log and overlaid unpack tree are under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w263-verify/` (log
`container-standalone.log`).

Remaining limits: W263 is an offline/fixture + local-container audit of the
packed payload only — no new tarball was built, so W261/W262 artifacts keep
pre-W263 payload files; official PostgreSQL 18 tools, `docs/production/`,
`scripts/replication/`, `scripts/ci/`, and `crates/` remain unpackaged; some
helpers or tests still depend on repo-only paths and are not advertised as
standalone; no signing/notarization, upload, hosted CI, production
certification, or new HA/data-safety claims; pgrust remains `v0.4-beta`,
`production_supported=false`.

## 16. W264 rebuilt W260/W263/W264 tarballs and packaged payload audit helper (2027-01-01)

Status: **new local macOS arm64 and Linux aarch64/x86_64 tarballs built from
clean source commit `755441d3c78d09b5de9d281e3933e45911cb5582` with the W263
payload fixes and W264 repo-only runbook link fixes, plus a repo-only
standalone payload audit helper and offline tests.** W264 changes before the
build were limited to `scripts/release/check_packaged_payload.sh`,
`scripts/release/test_check_packaged_payload.sh`,
`scripts/release/test_build_release.sh`, `scripts/ci/verify-all.sh`, and
repo-only link text in `docs/runbooks/backup-restore-pitr.md` and
`docs/runbooks/ha-production-deployment.md`; no Rust/Cargo.lock change. The
build used a clean detached checkout at that commit with `dirty: false`,
`PGRUST_BUILD_ID=755441d`, `CARGO_INCREMENTAL=0`, and
`source_date_epoch=1798777314` (`2027-01-01T04:21:54Z`); the subsequent W264
docs/evidence commit only updates repository status/evidence docs. Target
caches were CoW clones of the W262 Linux and W261 macOS target dirs (not cold
builds), and host `~/.cargo` was not used.

Builds/tarballs (all six binaries each, byte-identical rerun `cmp` OK):

| Platform | Build | Tarball bytes | Tarball SHA-256 | `BUILD_INFO.json` |
| --- | --- | ---: | --- | --- |
| macOS arm64 | native host `dist` `main_main/full`, `real 710.22 s` (concurrent with Linux) | 35,361,001 | `9630049794d1bfc094eab7e15ee452b9bf9f04f8ccfecbdd762d79611b48668d` | 748 B, SHA-256 `66427a39c8ab1eac5841103420419f90de6fae64e3684e1956842b921fcf097c` |
| Linux aarch64 | Debian 12 `w168-arm64-builder:rust1.96`, `--network none`, `real 758.20 s` | 36,740,222 | `46c968b9873dfc7a6fb9e48febe4d5498c7d91b52bb01482d142bac5e8dc2ac0` | 755 B, SHA-256 `4414de534db21c069f424ebf26e5baea6e445824c799d16acf698e19d326b0a1` |
| Linux x86_64 | Debian 12 `w160-x86-builder:rust1.96`, `linux/amd64` emulation, `--network none`, `real 1171.72 s` | 39,596,524 | `272aae36809d89626528de43dcdb24b95c01f229ac1086dd0532084cee344788` | 753 B, SHA-256 `a4fd0d88861902e61758dc602d5012b0db2dfab54ddf5a0ee12acf6ea2a5ae9a` |

Linux builds ran in parallel (total wall 1238 s); all 12 ELF64 binaries have
max symbol `GLIBC_2.34`, clean `--version`/`--help`; macOS six binaries are
Mach-O arm64 linking only system dylibs, linker ad-hoc signed (not Developer
ID signed/notarized). The macOS sidecar SHA-256 is
`f3648a63bc41f0b6c24241fa0b3a6d532d53e229129d2fc02e132cdda92bf1d4`;
Linux sidecars are
`e8d058c48dbf563b2f8ec8c4867a0d03b8545eb526989091707cbf0f09eb05f1`
(aarch64) and
`d3a240b795148125102db423731206bfd427d5d0082eab0359985d4ec9930089`
(x86_64). Each tarball has 1,056 members, 1,013 files + 43 dirs, 1,012
in-tarball `SHA256SUMS` entries verified, 124 operator payload files (74
`scripts/ops`, 43 `deploy`, 7 `docs/runbooks`), 876 `bin/share` files, 79
executables, 0 symlinks, 0 wrong-mode entries, and 0 official PostgreSQL 18
tools. Fresh `cargo-cyclonedx 0.5.10` source SBOM:
`pgrust-0.4-beta-source.cdx.json` 1,942,179 B, SHA-256
`fc9c00e80da8a1a9de689de2742014305e8ab9dd4b78fc05bda8a7d1d469d95e`,
CycloneDX 1.5, 1,046 components all in 1,162-package `Cargo.lock` (SHA-256
`34427d437fd92f2ffa01d54748118b32085bae21eef6ecc5233156db03fa109c`).
`assemble_release_assets.sh` for `linux-aarch64`+`linux-x86_64`,
`--verify-only`, and `shasum -a 256 -c SHA256SUMS` passed; `SHA256SUMS`
SHA-256 `506953e55cbb99e8686f46946cc020accc914f5f3bbace4a7a4abc80a3bf141c`,
`MANIFEST.txt` 1,148 B SHA-256
`cffba7006f20a87cc65dbaf19cc26978b7d7881f798bfd94bf833bc2b75fcef9`
(local `dist-linux/` covers the two Linux platforms; macOS artifact is
separate under `out-macos/`).

Packaged `smoke_release_tarball.sh` PASS (`SMOKE_OK`) for all three: macOS on
host (`PostgreSQL 18.6 (pgrust 0.4-beta, build 755441d) on
aarch64-apple-darwin, 64-bit`), Linux in digest-pinned `postgres` containers
`--network none --user postgres` and in root→`runuser` builder mode
(`... on aarch64-unknown-linux-gnu` / `x86_64-unknown-linux-gnu`). Extracted
preflight passed on all three (`result: WARN`, 22 PASS / 2 WARN / 0 FAIL,
only omitted optional `backup_env`/`data_dir`): Linux inside `postgres` with
`--pgrust-dir /opt/pgrust-extract --pg-bin /usr/lib/postgresql/18/bin`, all
nine `tools.pg.*` checks PASS (official PostgreSQL 18.7 Debian tools),
default `deploy_dir=/opt/pgrust-extract/deploy`; macOS host with `--pg-bin
/Users/nx3/hb/bin` (official PG18.7), default
`deploy_dir=<extracted>/deploy`.

New `scripts/release/check_packaged_payload.sh` (repo-only; not packaged)
audits an extracted tarball root for layout, in-tarball `SHA256SUMS`, payload
counts, HA unit `Documentation=`, relative markdown links under
`docs/runbooks/` and `deploy/`, all 29 packaged `scripts/ops/test_*.sh`
suites (the 30th `test_*.sh` file is the fixture provider helper), and
packaged Python repo-only SKIP semantics (`--skip-shell-suites` available).
On fresh Linux extraction inside the matching `--network none` builder as
non-root `tester`: aarch64 **41 passed / 0 failed** and x86_64 **41 passed / 0 failed**
(each full audit includes all 29 packaged shell suites PASS). On extracted
macOS tree on host with `--skip-shell-suites`: **12 passed / 0 failed**
(layout/SHA/HA/link/payload/29-suite-count + packaged Python repo-only SKIP
checks). Offline fixture tests: `scripts/release/test_build_release.sh`
grew **93→94 passed / 0 failed** (adds the static payload audit assertion),
new `scripts/release/test_check_packaged_payload.sh` **6 passed / 0 failed**
(usage + fail-closed negatives), wired into `verify-all.sh --lane
script-dry-runs` (RC 0); `script-lint`, `doc-paths`, and `security-ratchet`
also pass locally.

Evidence under
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w264-rebuild-payload/`
(`logs/`, `out-aarch64`/`out-x86_64`/`out-macos` + rerun dirs, `inspect/`,
`sbom/`, `dist-linux/`, `smoke/`); all `w264-*` disposable containers used
`--rm`.

Remaining limits: local macOS arm64 host + Docker evidence only (x86_64
emulated, not native x86_64 host); target caches seeded by CoW clone, not
cold builds; no upload/tag/GitHub Release/registry push/signing/
notarization/provenance attestation/hosted Actions run; official PostgreSQL
18 tools, `docs/production/`, `scripts/replication/`, `scripts/ci/`, and
`crates/` remain unpackaged (the packaged root README still references
repo-only docs; the audit link check covers `docs/runbooks/` and `deploy/`);
some helpers/tests still require a repository checkout; preflight/smoke/
payload audit do not prove online encoding, backup/restore/PITR RTO/RPO,
power-loss/fsync, active/72h soak, external audit, or HA; pgrust remains
`v0.4-beta`, `production_supported=false`, not recommended for production.

## 17. W265 live single-node systemd drill on the W264 tarball + preflight overlay (2027-01-01)

W265 did **not** rebuild or re-upload any release tarball; the W261/W262 and
W264 artifacts remain historical records. The W264 Linux aarch64 tarball
(36,740,222 B, SHA-256
`46c968b9873dfc7a6fb9e48febe4d5498c7d91b52bb01482d142bac5e8dc2ac0`,
`build 755441d`, payload 124 files = 74 `scripts/ops` + 43 `deploy` + 7
`docs/runbooks`) therefore contains the **pre-W265 payload** and is not
claimed to include W265 changes (updated `scripts/ops/single_node_preflight.sh`
`--online` + `PG_VERSION=18` expectation, updated packaged runbooks/tests).

W265's repo-only `scripts/ci/single_node_systemd_drill.sh` ran in a disposable
privileged arm64 Debian 13 container (systemd 257.13 PID1, `--network none`,
official PG 18.7 tools at `/usr/lib/postgresql/18/bin`) using that W264
aarch64 tarball plus the W265 worktree `scripts/ops/single_node_preflight.sh`
supplied via `--preflight-script` (recorded in `report.json` metadata
`preflight_script_overlay` vs `installed_preflight`) and `--replace-install`
(the base image carried a W238 fixture `/opt/pgrust`). Result **18 PASS / 0
FAIL**: offline preflight strict 37/0/0; systemd start 222 ms; online
preflight 45 PASS / 1 expected WARN (`data_dir.running`) / 0 FAIL with 9/9
`online.*` checks; heap + pgrcolumnar 42/903 and 1000/1001000; official PG18
logical backup 6,179 B (139 ms, mode 0600) + native PG18 `restore_drill.sh`
`RESTORE_DRILL_OK` (3,871 ms, tables=2); `kill -9` crash restart 5,709 ms
(`NRestarts=1`); stop/start 39 ms + 224 ms; `pg_checksums --check` 1,257
files / 3,838 blocks / 5 columnar / 0 bad / data checksum version 1. Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w265-single-node-live/`
(`artifacts/pgrust-single-node-drill/report.json`, `logs/`, `run-env.txt`).
Payload file counts in the repository remain 124 (74/43/7); a future tarball
rebuild would include the W265 preflight/runbook content, but none was
performed here. Limits: one local privileged arm64 container run
(not a real host/VM, x86_64, or hosted CI); repo-only drill not packaged;
native PG18 logical restore only (not pgrust, no PITR/WAL
archiving/encryption/offsite, no production RPO/RTO claim); small fixture, no
power-loss/fsync, workload/soak, HA/fencing, signing/notarization, external
audit, or production readiness proof. (Follow-up: W266 rebuilt the three
tarballs from clean commit `ebf0b68` so their bundled payload now contains
this W265 preflight/runbook content, and reran the same drill without the
`--preflight-script` overlay — see §18.)

## 18. W266 rebuilt tarballs with W265 payload + overlay-free systemd single-node drill (2027-01-01)

Status: **new local macOS arm64 and Linux aarch64/x86_64 tarballs built from
clean source commit `ebf0b68864c88331d75811328118b5e87caf5fa4`** (the W265
merge commit: packaged `--online` preflight, `PG_VERSION=18` correction,
317-case preflight test, updated packaged runbooks) plus a rerun of the
repo-only systemd single-node drill **without `--preflight-script` overlay**.
No pre-build script changes were needed; W266's repository commit only
updates repo-only status/evidence docs (`README.md`, `docs/release/`,
`docs/production/`), so the 124-file operator payload in the repository stays
byte-identical to the W266 tarballs. Build used a clean detached clone
(`dirty: false`, `PGRUST_BUILD_ID=ebf0b68`,
`source_date_epoch=1798786486` = `2027-01-01T06:54:46Z`,
`CARGO_INCREMENTAL=0`); target caches were CoW clones of the W264 Linux and
macOS target dirs (not cold builds), Linux builders ran with `--network
none` and host `~/.cargo` was not used (isolated `CARGO_HOME` for macOS
toolchain 1.96.0 direct binaries and Linux builders).

Builds/tarballs (all six binaries each, byte-identical rerun `cmp` OK):

| Platform | Build | Tarball bytes | Tarball SHA-256 | `BUILD_INFO.json` |
| --- | --- | ---: | --- | --- |
| macOS arm64 | native host `dist` `main_main/full`, `real 894.31 s` (concurrent with Linux) | 35,367,295 | `b01583251b1422fb9b79e0707d2d300e68cc7af431d3995c450afc7274499df1` | 748 B, SHA-256 `0f44f546376dddb66a1f073a63ec4f02f86b6b876fcf57852569e3edea092982` |
| Linux aarch64 | Debian 12 `w168-arm64-builder:rust1.96`, `--network none`, cargo elapsed 1072 s | 36,748,607 | `bbe24693be5219b2736ff8f585992b21cd1bddaa0f26c21399abac2e16cea2d6` | 755 B, SHA-256 `cd97e0e8216667a0d9d3e5faf6c74ce976541780d047d3645b575c3327e2f4e5` |
| Linux x86_64 | Debian 12 `w160-x86-builder:rust1.96`, `linux/amd64` emulation, `--network none`, cargo elapsed 1358 s | 39,598,129 | `1cec903c4db7219e7d548fad24d6cdf189e5493479074d12f89b2a621de8cd65` | 753 B, SHA-256 `0d33f209c376db829f28481c2523a0970d02aed346a4dd16f9c45e1c9943af1b` |

Linux builds ran in parallel (wall 1426 s); full build+validation wall
3418 s. All 12 ELF64 binaries have max symbol `GLIBC_2.34` and clean
`--version`/`--help`; the six macOS binaries are Mach-O arm64 linking only
system dylibs, linker ad-hoc signed (not Developer ID signed/notarized). The
macOS sidecar SHA-256 is
`0feefa69eb0680e0919fd64bcb894ae0499a68483b7116a846b407e869b5ee74`;
Linux sidecars are
`b6f84863f64e86c435160a44a461b7b1bf1b9908acd59e4ff27a3798117ec54d`
(aarch64) and
`994484ad4a223edbf6076d03a7c4cec63a9d5502c4d00605de9912bee6e4459`
(x86_64). Each tarball has 1,056 members, 1,013 files + 43 dirs, 1,012
in-tarball `SHA256SUMS` entries verified, 124 operator payload files (74
`scripts/ops`, 43 `deploy`, 7 `docs/runbooks`), 876 `bin/share` files, 79
executables, 0 symlinks, 0 wrong-mode entries, and 0 official PostgreSQL 18
tools. Fresh `cargo-cyclonedx 0.5.10` source SBOM:
`pgrust-0.4-beta-source.cdx.json` 1,942,179 B, SHA-256
`f2f1e9af33b58939f71a96665db2fa861bd00b4cd25c033eab6fbdd3a81a9979`,
CycloneDX 1.5, 1,046 components all in the unchanged 1,162-package
`Cargo.lock` (SHA-256
`34427d437fd92f2ffa01d54748118b32085bae21eef6ecc5233156db03fa109c`).
`assemble_release_assets.sh` for `linux-aarch64`+`linux-x86_64`,
`--verify-only`, and `shasum -a 256 -c SHA256SUMS` passed; `SHA256SUMS`
SHA-256 `86ceb0b973b2efbb7125d5e2a773fc9242be0cc5258813fbebd72603914a4cf5`,
`MANIFEST.txt` 1,148 B SHA-256
`af6f9620d0cee82ebbb07074c2ef14c38b0eee686b7dd485cafe7a2830ca695d`
(local `dist-linux/` covers the two Linux platforms; macOS artifact is
separate under `out-macos/`).

Packaged `smoke_release_tarball.sh` PASS (`SMOKE_OK`) for all three: macOS on
host (`PostgreSQL 18.6 (pgrust 0.4-beta, build ebf0b68) on
aarch64-apple-darwin, 64-bit`), Linux in digest-pinned `postgres` containers
`--network none --user postgres` and in root→`runuser` builder mode
(`... on aarch64-unknown-linux-gnu` / `x86_64-unknown-linux-gnu`). Extracted
preflight passed on all three (`result: WARN`, 22 PASS / 2 WARN / 0 FAIL,
only omitted optional `backup_env`/`data_dir`) against official PostgreSQL
18.7 tools (`postgres (PostgreSQL) 18.7 (Homebrew)` on macOS,
`18.7 (Debian 18.7-1.pgdg13+5)` on Linux).

**W265 payload provenance verified inside every tarball:** all three
extracted trees contain the exact W265 blob SHAs from build commit
`ebf0b68` — `scripts/ops/single_node_preflight.sh`
`7d5738e7f321e14a0485e03c30e5f2b36bd30a306424e494b1da498839b71412`
(identical to the W265 overlay SHA and now bundled natively),
`scripts/ops/test_single_node_preflight.sh`
`5733c1a807a46523859641b431047721d07f67049a9c97081b0e56844ccc4cde`,
`docs/runbooks/operations.md`
`57dbf2d545a08f8b64881e08ade7a164ce3d46ad399d7454aa69182523f68514`,
`docs/runbooks/backup-restore-pitr.md`
`db2cec24320ccf9db2b0efa9349d5ecce16836b9e4a7c89dd0cf4641cd618c5f`;
`BUILD_INFO.json` commit `ebf0b68864...`, `dirty: false`. Thus W266 closes
the W265 limitation that W264 tarballs carried a pre-W265 payload.

`scripts/release/check_packaged_payload.sh` (repo-only) on fresh extracted
trees: Linux aarch64 full **41 passed / 0 failed** and Linux x86_64 full
**41 passed / 0 failed** (both include all 29 packaged shell suites, now
including the updated 317-case `test_single_node_preflight.sh`, run as
non-root `tester`), macOS `--skip-shell-suites` **12 passed / 0 failed**.

**Overlay-free systemd single-node drill (W266):** repo-only
`scripts/ci/single_node_systemd_drill.sh` ran in a disposable privileged
arm64 Debian 13 container (systemd 257.13 PID1, `--network none`, official
PG 18.7 tools, image `w238-systemd-prune:local` `db1798deaaef...`,
`--replace-install` for the base image's W238 fixture `/opt/pgrust`) using
the W266 Linux aarch64 tarball (36,748,607 B, SHA-256
`bbe24693be5219b2736ff8f585992b21cd1bddaa0f26c21399abac2e16cea2d6`,
`build ebf0b68`) with **no `--preflight-script`**
(`report.json` metadata `preflight_script_overlay: ""`,
`installed_preflight: /opt/pgrust/scripts/ops/single_node_preflight.sh`,
`install.extract` detail `preflight=bundled`): **18 PASS / 0 FAIL**
(run window `08:32:44Z`–`08:32:58Z`, `SINGLE_NODE_SYSTEMD_DRILL_RESULT=PASS`).
Offline preflight strict 37/0/0; systemd start to SQL-ready **221 ms**
(`MainPID=1008`); online preflight 45 PASS / 1 expected WARN
(`data_dir.running`) / 0 FAIL with 9/9 `online.*` checks; live `version()` =
`PostgreSQL 18.6 (pgrust 0.4-beta, build ebf0b68) on
aarch64-unknown-linux-gnu, 64-bit`; heap `public.items` `42|903` +
`pgrcolumnar public.col_items` `1000|1001000`; official PG18
`backup_logical.sh --encrypt none` 6,179 B / 180 ms / mode 0600
(`appdb_20270101T083247Z.dump`, SHA-256
`3de5e9e020d62049749c9784e0f6ae5b38b9970727c10288c30ca02ec4f91644`) +
native PG18 `restore_drill.sh --mode local` `RESTORE_DRILL_OK` 3,289 ms
(tables=2, verify_sql=2); SIGHUP reload kept `MainPID=1008`; `kill -9`
crash restart 1008→2465 in **5,671 ms** (`NRestarts=1`, backup age 4,364 ms,
post-backup row persisted `items=43|946`); stop 117 ms + start 228 ms
(`MainPID=2569`); final `pg_checksums --check` 1,257 files / 3,838 blocks /
5 columnar / 0 bad / data checksum version 1. The bundled
`/opt/pgrust/scripts/ops/single_node_preflight.sh` SHA-256 equals the repo
blob (`7d5738e7...`), and the bundled
`/opt/pgrust/scripts/ops/test_single_node_preflight.sh` run as the
`postgres` service account printed **317 passed / 0 failed**
(`bundled-preflight-selftest.log`). Evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w266-single-node-live/`
and build evidence
`/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w266-rebuild-payload/`; the
disposable `w266-single-node-drill` container was removed. Note: the bundled
preflight test must run as a non-root user — preflight intentionally rejects
root-owned secret/PGDATA fixtures, so invoking the suite as root fails 38
fixture assertions by design (the Linux payload audits and this live run
invoke it as non-root).

Remaining limits are unchanged from W264/W265: local macOS arm64 host +
Docker evidence only (x86_64 emulated, not a native x86_64 host); target
caches seeded by CoW clone, not cold builds; no upload/tag/GitHub
Release/registry push/signing/notarization/provenance attestation/hosted
Actions run; official PostgreSQL 18 tools, `docs/production/`,
`scripts/replication/`, `scripts/ci/`, and `crates/` remain unpackaged;
the live drill is one local privileged arm64 container small fixture (not a
real host/VM, workload/scale/soak, power-loss/fsync, HA/fencing, or
production proof), restore is native PG18 logical restore only (not pgrust,
no PITR/WAL archiving/encryption/offsite, no production RPO/RTO claim);
pgrust remains `v0.4-beta`, `production_supported=false`, not recommended
for production; G0/G1/G2/G4 and 72h G3 soak gates remain open.
