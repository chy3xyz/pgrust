# Full-feature (`main_main/full`) Linux fast-profile build and live results (W48)

Status: local Linux **aarch64** validation, 2026-12-22. This records a clean
container build of the `fast-profile` binaries with the shipped
`--features main_main/full` feature set, a staged-share and feature-parity
check, a live `scripts/ci/live-pgrust-drills.sh` run, and direct SQL checks
for the extension and encoding-conversion gaps from W35/W42. It is local
Docker evidence, not a GitHub Actions run; the release/dist profile and Linux
x86_64 remain unvalidated. pgrust remains `v0.4-beta` and is not recommended
for production use.

No Rust source, build-script, script or workflow changes were needed. The
Linux full-feature build produced no compile or link errors and no portability
fixes were required. `Cargo.lock` is unchanged.

## Environment

| Item | Value |
|---|---|
| Docker host | macOS arm64 (`Darwin 27.2.0`, Apple arm64), Docker 29.8.2 |
| Container kernel | `Linux ... 7.2.12-orbstack-00394-gbecdd6130068 aarch64 GNU/Linux` (OrbStack) |
| Container OS | Debian GNU/Linux 12 (bookworm), glibc 2.36 (`Debian GLIBC 2.36-9+deb12u14`) |
| Container resources | 18 CPUs, 31 GiB RAM (Docker VM) |
| Rust | `rustc 1.96.0 (ac68faa20 2026-05-25)`, `cargo 1.96.0 (30a34c682 2026-05-25)` |
| Toolchain source | `rust:1.96-bookworm` image (`rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`) had 1.96.1 default; installed `1.96.0` via rustup to match `rust-toolchain.toml` |
| Build deps | `build-essential pkg-config libre2-dev libssl-dev python3 procps ca-certificates` installed inside the container; `perl 5.36.0` was already in the image and is required by `openssl-src` for `vendored-openssl` |
| Build profile | `fast-profile` (release family, `lto=false`, `codegen-units=16`, `strip=false`), `--features main_main/full` |
| Cargo cache | Host `~/.cargo` mounted at `/cargo` with `CARGO_HOME=/cargo`; build ran `--locked` (not `--offline`) |

`main_main/full` in `crates/backend/main/main_main/Cargo.toml` enables
`cjk-encodings`, `pagepool-global`, `pgcrypto`, `parquet-codecs`,
`snowball-languages`, `contrib` (46 `seams_init` features) and
`vendored-openssl`. `native-code` remains on via the default features.

## Exact commands

```sh
docker run -d --name w48-full-build \
  -v /Users/nx3/ws_outrepo/pgrust-wt/w48-full-build:/repo \
  -v /Users/nx3/.cargo:/cargo \
  -e CARGO_HOME=/cargo \
  -w /repo \
  rust:1.96-bookworm sleep infinity

docker exec w48-full-build bash -c '
  set -euo pipefail
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    build-essential pkg-config libre2-dev libssl-dev python3 procps ca-certificates
  rustup toolchain install 1.96.0 --profile minimal --component rustfmt,clippy
  rustc --version
  cargo --version
'

# Full-feature build (timed in-container; output saved to /tmp/w48-build.log)
docker exec w48-full-build bash -c '
  cd /repo
  start=$(date +%s)
  set -o pipefail
  cargo build --locked --profile fast-profile \
    -p main_main -p initdb -p psql --features main_main/full -j 12 \
    2>&1 | tee /tmp/w48-build.log
  rc=${PIPESTATUS[0]}
  end=$(date +%s)
  echo "BUILD_RC=$rc DURATION=$((end-start))s" | tee -a /tmp/w48-build.log
  exit $rc
'

# Live smoke as an unprivileged user (PostgreSQL refuses to run as root)
docker exec w48-full-build useradd -m -s /bin/bash pgrust
docker exec w48-full-build bash -c '
  su -s /bin/bash pgrust -c "
    cd /repo &&
    scripts/ci/live-pgrust-drills.sh \
      --bin-dir target/fast-profile \
      --modes core,columnar,health,supervisor \
      --timeout 180 \
      --report /tmp/w48-linux-report.md \
      --json-report /tmp/w48-linux-report.json
  " 2>&1 | tee /tmp/w48-live.log
'

# Optional test-module staging check: same features + PGRUST_TEST_MODULES=1
# (incremental rebuild; this is a test build, not the shipped full binary)
docker exec w48-full-build bash -c '
  cd /repo
  PGRUST_TEST_MODULES=1 cargo build --locked --profile fast-profile \
    -p main_main -p initdb -p psql --features main_main/full -j 12
'
```

Direct SQL checks were run against a disposable cluster started by the
unprivileged `pgrust` user from the built (and saved artifact) binaries,
using `initdb --no-locale --encoding UTF8 -U postgres -A trust` and the same
server flags as the live harness (`listen_addresses=`, `io_method=sync`,
`max_stack_depth=60000`, `shared_buffers=16MB`, `RUST_MIN_STACK=33554432`,
`ulimit -s 65520`). The exact SQL results are in
`extension-conversion-tests.log` and the plain-build comparison in
`plain-vs-full-comparison.log` in the artifact directory below.

## Build result

- Result: **PASS** (`BUILD_RC=0`), wall duration **108 s**; Cargo reported
  `Finished fast-profile profile [optimized] target(s) in 1m 47s`.
- No compile or link errors; `Cargo.lock` unchanged; no source fixes needed.
- 11 compiler warnings, identical in count/kind to the W42 plain build
  (`fd`, `varsup`, `bufmgr`, `snapmgr`, `parallel`;
  unused-import/unused-variable only); none are full-feature or Linux-specific.
- Outputs (ELF 64-bit LSB PIE, ARM aarch64, with debug_info and not stripped
  because `fast-profile` sets `strip = false`):
  - `postgres`: 114,945,360 bytes (~110 MB; plain W42 was 100,823,408 bytes,
    +14.1 MB)
  - `initdb`: 4,632,512 bytes (SHA-256 identical to the plain W42 `initdb`)
  - `psql`: 5,229,016 bytes (SHA-256 identical to the plain W42 `psql`)
- `ldd` for `postgres`: only `libstdc++.so.6`, `libgcc_s.so.1`, `libm.so.6`,
  `libc.so.6` (plus vdso/loader). Unlike the plain W42 binary, it does **not**
  dynamically link `libssl.so.3` / `libcrypto.so.3`: `main_main/full` enables
  `vendored-openssl`, linked statically from `openssl-src`.
- `postgres --version`: `pgrust 0.4-beta (PostgreSQL 18.6 compatible)`;
  `postgres -V`: `postgres (PostgreSQL) 18.6`; no build id was stamped because
  the container cannot resolve the host worktree `.git` path (same as W42).

## Full-vs-plain feature and share-tree comparison

The staged `share/` tree is **identical in file list** to the W42 plain
artifact: 876 files (228 under `share/extension/`, 5.0 MB, including
`postgres.bki`, `timezone/`, `tsearch_data/`). Diffing the sorted relative
file lists produced no differences. This is expected: `build.rs` stages all
`contrib`/`pl` extension and `tsearch_data` files unconditionally; the
feature flags change what is compiled and registered inside `postgres`, not
which files are staged. Staged extension controls: **48** (42 from the full
contrib/pgcrypto features, plus 6 always-built `bloom`, `intagg`, `plpgsql`,
`tsm_system_rows`, `tsm_system_time`, `vector`).

| Feature row | Plain default | `main_main/full` | Verified effect |
|---|---|---|---|
| `cjk-encodings` | off | on | Enables the CJK conversion procs/maps in the `conv` crate (`crates/backend/utils/mb/conv`). Exact `euc_kr` query passes; plain fails `could not access file "utf8_and_euc_kr"`. |
| `pgcrypto` | off | on | `CREATE EXTENSION pgcrypto` and digest/HMAC/AES round-trip pass; plain fails `could not access file "pgcrypto"`. |
| `contrib` | off | on | 41 contrib SQL extensions create successfully plus 5 library/hook features; plain fails `CREATE EXTENSION hstore` with `could not access file "hstore"`. |
| `snowball-languages` | off (English only) | on (all 30 languages) | German/French/Russian `ts_lexize` pass; plain fails German with `no Snowball stemmer available for language "german"`. Binary strings show all language names in full vs only `english` in plain. |
| `parquet-codecs` | off | on | Snappy/Brotli fallback error strings (`built without the ... feature`) are present in plain `postgres` and absent in full. Codec round-trip was not exercised live. |
| `vendored-openssl` | off (system `libssl`) | on (static vendored OpenSSL) | `ldd` drops `libssl`/`libcrypto`; `perl` is needed at build time. |
| `pagepool-global` / `native-code` | on | on | Already default; both profiles include them. |

### Conversion modules are Rust built-ins, not `.so` files

`crates/backend/utils/mb/conv/Cargo.toml` implements all 25 C conversion
modules as in-tree Rust procs; `cjk-encodings` gates the CJK procs/maps
(OIDs 4322..=4337, 4352..=4353, 4360..=4371, 4376..=4387). When disabled,
`fmgr_core` finds no builtin and reports the C-style
`could not access file "utf8_and_euc_kr"`; when enabled, the procs resolve
without any conversion `.so` in `share/`. No conversion files are expected or
staged.

### `injection_points` and `test_custom_types` are test-gated, not in `full`

- Both crates are compiled as non-optional dependencies of `seams_init`, and
  both controls/scripts exist in source
  (`crates/contrib/injection_points/extension/injection_points.control`,
  `crates/contrib/injection_points/extension/injection_points--1.0.sql`, and
  the `test_custom_types` pair).
- However, `crates/contrib/injection_points/Cargo.toml` has no feature row;
  `crates/_support/seams_init/src/lib.rs` defines
  `const TEST_MODULES = option_env!("PGRUST_TEST_MODULES") == "1"` and only
  calls `injection_points::init_seams()` / `test_custom_types::init_seams()`
  under that const. `crates/backend/main/main_main/build.rs` separately
  removes the `injection_points` and `test_custom_types` files from the staged
  `share/extension/` unless `PGRUST_TEST_MODULES=1`.
- Therefore **`main_main/full` does not stage or enable `injection_points`**:
  the full build's `share/extension/` has no `injection_points.*` or
  `test_custom_types.*`, and `CREATE EXTENSION injection_points` fails with
  `extension "injection_points" is not available`. The same is true of plain
  builds. This is not a missing Rust feature; it is an explicit test-build
  gate.
- Verified with a 10 s incremental
  `PGRUST_TEST_MODULES=1 cargo build --locked --profile fast-profile -p main_main -p initdb -p psql --features main_main/full`:
  both controls/scripts are staged, and live `CREATE EXTENSION injection_points`
  (1.0), `injection_points_attach`/`_detach`, and
  `CREATE EXTENSION test_custom_types` (1.0) all pass. Use that env var for
  the test binary that runs the six `pgrc-*` isolation specs; do not use it
  for the shipped product binary.

## Live extension and conversion checks

All results below are from the **full** `fast-profile` binary/artifacts.
Artifact log summary: 65 PASS, 7 FAIL, where all 7 FAILs are the expected
test-module or library-only cases described below; every staged extension
control created successfully (with `plpgsql` already present at initdb) and
all conversion/pgcrypto/Snowball probes passed.

| Check | Result | Evidence |
|---|---|---|
| `euc_kr` exact upstream query (`POSITION(convert_from(...) IN convert_from(...))`) | **PASS** | Output `5` (upstream expected `5`). This is the query that failed in W35 with `could not access file "utf8_and_euc_kr"`. |
| EUC_KR conversion/round-trip | **PASS** | `convert_from('\xbcf6c7d0','EUC_KR')` -> `수학`; `encode(convert_to(...,'EUC_KR'),'hex')` -> `bcf6c7d0` |
| Other CJK conversions | **PASS** | BIG5 `\xa4a4` -> `中`; SJIS `\x82a0` -> `あ` |
| `CREATE EXTENSION pgcrypto` + `digest('abc','sha256')` | **PASS** | `ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad` |
| pgcrypto HMAC + `encrypt`/`decrypt` (`aes-cbc`) | **PASS** | HMAC `9c196e32dc0175f86f4b1cb89289d6619de6bee699e4c378e68309ed97a1a6ab`; round-trip `secret` |
| All 48 staged extension controls | **PASS** | 47 `CREATE EXTENSION` succeed; `plpgsql` already installed (reported exists, skipped) |
| Representative contrib behavior | **PASS** | `hstore` `->` = `1`; `ltree` `nlevel('a.b.c')` = `3`; `pg_trgm` `similarity('hello','hallo')` = `0.333`; `citext` `'A'='a'` = `t`; `uuid-ossp` v5 = `21f7f8de-8051-5b89-8680-0195ef798b6a` (matches Python `uuid.uuid5`) |
| Snowball stemmers | **PASS** | `ts_lexize` german `Häuser` -> `{haus}`, french `mangeais` -> `{mang}`, russian `слово` -> `{слов}`, english `running` -> `{run}` |
| `CREATE EXTENSION injection_points` / `test_custom_types` on shipped full | **FAIL (expected)** | Both absent from staged share; `extension ... is not available`. Passes with `PGRUST_TEST_MODULES=1` test build (above). |
| 5 contrib features without SQL controls | **FAIL (expected)** | `auto_explain`, `passwordcheck`, `test_decoding`, `pg_overexplain`, `test_oat_hooks` have no `extension/` directory in pgrust; they are library/hook/output features, so `CREATE EXTENSION` reports not available. |

### Plain-build comparison on the same harness

Running the same probes against the read-only W42 plain artifact produced:

```text
FAIL|euc_kr_position|ERROR:  could not access file "utf8_and_euc_kr": No such file or directory
FAIL|create_pgcrypto|ERROR:  could not access file "pgcrypto": No such file or directory ...
FAIL|create_hstore|ERROR:  could not access file "hstore": No such file or directory ...
FAIL|snowball_german|ERROR:  no Snowball stemmer available for language "german" and encoding "UTF8"
FAIL|create_injection_points|ERROR:  extension "injection_points" is not available
```

This confirms the full feature set closes the `euc_kr`, `pgcrypto`, contrib
and Snowball gaps, while `injection_points` remains gated in both profiles.

## Live smoke result

Command: `scripts/ci/live-pgrust-drills.sh --bin-dir target/fast-profile --modes core,columnar,health,supervisor --timeout 180 --report /tmp/w48-linux-report.md --json-report /tmp/w48-linux-report.json`

Overall: **PASS** — 11 PASS, 0 FAIL, 0 SKIP; report duration 2 s. Server
version: `PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu,
64-bit`. Steps passed: `prerequisites`, `initdb`, `server_start`,
`core_version`, `core_dml`, `core_transaction`, `core_types`,
`core_encoding_gate`, `columnar`, `health`, `supervisor` (same scope as W42:
`supervisor` is `--check` only, no supervised crash/restart drill).

## Artifacts (outside the repository)

Saved for follow-up workers at:

```text
/Users/nx3/ws_outrepo/pgrust-linux-artifacts/full-fast-profile/
  postgres                        114.9 MB full-feature binary
  initdb                          4.6 MB
  psql                            5.2 MB
  share/                          5.0 MB (876 files, same file list as plain)
  SHA256SUMS                      binaries only
  build.log                       full-feature build log
  live.log, linux-report.md, linux-report.json
  extension-conversion-tests.log  full direct SQL extension/conversion results
  plain-vs-full-comparison.log    same probes against W42 plain artifact
  binary-info.txt                 file/ldd/versions/sizes
  staged-extension-controls.txt   48 staged control names
  share-file-list.txt             sorted relative paths under share/
  test-modules-build.log          separate PGRUST_TEST_MODULES=1 incremental build
  test-modules-test.log           injection_points/test_custom_types live check
```

The existing `fast-profile/` artifact directory was not modified. SHA-256 of
the full-feature binaries:

```text
d01825e02a94eba50b59794a1061f39333311f84fd3892c8ccb3c10a683c5851  postgres
fc48998e81bbe0022af28a03f15171d1abc6a4ee9f02f83c7e85feb97bc17906  initdb
cba36f4526f8e166b171779aa959e66f048bd6eb39c1ee6ef40b66acea4d6a26  psql
```

`initdb` and `psql` match the W42 hashes; only `postgres` differs (full
features). No binaries were committed to the repository.

## Remaining gaps

- **`injection_points` is not in the shipped `main_main/full` feature set.**
  The six `pgrc-*` isolation specs still fail `CREATE EXTENSION
  injection_points` against a default full or plain binary; they need a test
  build with `PGRUST_TEST_MODULES=1`. Whether that test build should be wired
  into an isolation CI lane is a separate harness/CI decision.
- **`euc_kr` is resolved only in full-feature builds.** A plain default build
  still lacks `cjk-encodings` and reports `could not access file
  "utf8_and_euc_kr"`; the upstream `euc_kr` regression should be run on a
  full-feature binary (the exact failing query was verified here, not the
  entire 112-test expanded suite).
- **`fast-profile` is not the release/dist artifact.** This run used
  `fast-profile` (no fat LTO, no strip) and did not run
  `scripts/release/build_release.sh`, tarball layout/checksum validation, or
  the Docker image build.
- **x86_64 Linux and GitHub Actions are still unvalidated.** Only aarch64
  Linux was built locally; `.github/workflows/live-smoke.yml` still builds
  plain default features and has no recorded GitHub Actions run.
- **Not exercised live:** Parquet Snappy/Brotli codec round-trips (verified
  only by compiled-out fallback strings and build success), the five
  library-only contrib hooks (`auto_explain`, `passwordcheck`, `test_decoding`,
  `pg_overexplain`, `test_oat_hooks`), `backup-restore`/replication/PITR/upgrade/soak
  drills, and the six `pgrc-*` isolation specs under a test-module build.
