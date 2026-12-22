# Linux fast-profile build and live smoke results (W42)

Status: local Linux **aarch64** validation, 2026-12-22. This records a clean
container build of the `fast-profile` binaries with default features and a
live `scripts/ci/live-pgrust-drills.sh` run on Linux. It is local Docker
evidence, not a GitHub Actions run: `.github/workflows/live-smoke.yml` is
still unexecuted on GitHub Actions. pgrust remains `v0.4-beta` and is not
recommended for production use.

No Rust source changes were needed; the Linux build produced no compile or
link errors and no portability fixes were required. `.github/workflows/live-smoke.yml`
was left unchanged because the workflow's dependency list and build/live
commands worked as written.

## Environment

| Item | Value |
|---|---|
| Docker host | macOS arm64 (`Darwin 27.2.0`, Apple arm64), Docker 29.8.2 |
| Container kernel | `Linux ... 7.2.12-orbstack-00394-gbecdd6130068 aarch64 GNU/Linux` (OrbStack) |
| Container OS | Debian GNU/Linux 12 (bookworm), glibc 2.36 (`Debian GLIBC 2.36-9+deb12u14`) |
| Container resources | 18 CPUs, 31 GiB RAM (Docker VM) |
| Rust | `rustc 1.96.0 (ac68faa20 2026-05-25)`, `cargo 1.96.0 (30a34c682 2026-05-25)` |
| Toolchain source | `rust:1.96-bookworm` image (`rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663`) had 1.96.1 default; installed `1.96.0` via rustup to match `rust-toolchain.toml` and the workflow |
| Build deps | `build-essential pkg-config libre2-dev libssl-dev python3 procps ca-certificates` installed inside the container |
| Build profile | `fast-profile` (release family, `lto=false`, `codegen-units=16`, `strip=false`), default features only |
| Cargo cache | Host `~/.cargo` mounted at `/cargo` with `CARGO_HOME=/cargo`; build ran `--locked --offline` |

The Rust image did not have the build dependencies; apt install was required
inside the container. `libre2-dev` and `pkg-config` were sufficient for the
release-family `regexp_alt` build check, and system OpenSSL (`libssl-dev`)
linked successfully. The build staged `target/fast-profile/share` (including
`postgres.bki` and `timezone/`) automatically.

## Exact commands

```sh
docker pull rust:1.96-bookworm

docker run -d --name w42-linux-build \
  -v /Users/nx3/ws_outrepo/pgrust-wt/w42-linux-build:/repo \
  -v /Users/nx3/.cargo:/cargo \
  -e CARGO_HOME=/cargo \
  -w /repo \
  rust:1.96-bookworm sleep infinity

docker exec w42-linux-build bash -c '
  set -euo pipefail
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    build-essential pkg-config libre2-dev libssl-dev python3 procps ca-certificates
  rustup toolchain install 1.96.0 --profile minimal --component rustfmt,clippy
  rustc --version
  cargo --version
'

# Build (timed in-container; output saved to /tmp/w42-build.log)
docker exec w42-linux-build bash -c '
  cd /repo
  start=$(date +%s)
  set -o pipefail
  cargo build --locked --offline --profile fast-profile \
    -p main_main -p initdb -p psql -j 12 2>&1 | tee /tmp/w42-build.log
  rc=${PIPESTATUS[0]}
  end=$(date +%s)
  echo "BUILD_RC=$rc DURATION=$((end-start))s"
  exit $rc
'

# PostgreSQL refuses to run as root; create an unprivileged user for the live run
# (GitHub-hosted runners already run as the non-root `runner` user).
docker exec w42-linux-build useradd -m -s /bin/bash pgrust

docker exec w42-linux-build bash -c '
  su -s /bin/bash pgrust -c "
    cd /repo &&
    scripts/ci/live-pgrust-drills.sh \
      --bin-dir target/fast-profile \
      --modes core,columnar,health,supervisor \
      --timeout 180 \
      --report /tmp/linux-report.md \
      --json-report /tmp/linux-report.json
  "
'

# Copy reports/logs/artifacts out, then clean up
docker cp w42-linux-build:/tmp/linux-report.md ...
docker cp w42-linux-build:/tmp/linux-report.json ...
docker cp w42-linux-build:/tmp/w42-build.log ...
docker cp w42-linux-build:/tmp/w42-live-pgrust.log ...
docker rm -f w42-linux-build
```

## Build result

- Result: **PASS** (`BUILD_RC=0`), duration **89 s** (`Finished fast-profile
  profile [optimized] target(s) in 1m 29s`), `--locked --offline` from the
  mounted host cargo registry cache.
- No compile or link errors; `Cargo.lock` unchanged.
- 11 compiler warnings, all pre-existing unused-import/unused-variable
  warnings (`fd`, `varsup`, `bufmgr`, `snapmgr`, `parallel`); none
  Linux-specific or fatal.
- Outputs (ELF 64-bit LSB PIE, ARM aarch64, dynamically linked against
  `libssl.so.3`, `libcrypto.so.3`, `libstdc++.so.6`, `libgcc_s.so.1`, `libm.so.6`,
  `libc.so.6`; debug info present because `fast-profile` sets `strip = false`):
  - `postgres`: 97 MB
  - `initdb`: 4.5 MB
  - `psql`: 5.0 MB
  - `share/`: 5.1 MB (876 files, including `postgres.bki` and `timezone/`)

## Live smoke result

Command: `scripts/ci/live-pgrust-drills.sh --bin-dir target/fast-profile --modes core,columnar,health,supervisor --timeout 180 --report /tmp/linux-report.md --json-report /tmp/linux-report.json`

Overall: **PASS** — 11 PASS, 0 FAIL, 0 SKIP; report duration 2 s (outer
command duration 3 s). Server version reported as
`PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu, 64-bit`.

| Step | Status | Seconds | Detail (report excerpt) |
|---|---|---|---|
| prerequisites | PASS | 0 | postgres=`pgrust 0.4-beta (PostgreSQL 18.6 compatible)`; initdb=`initdb (pgrust) 18.6`; psql=`psql (PostgreSQL) 18.6 (pgrust)`; share timezone=yes |
| initdb | PASS | 1 | initialized disposable cluster with `initdb --no-locale --encoding UTF8 -U postgres -A trust` |
| server_start | PASS | 1 | server ready on unix socket with `listen_addresses=''`, `io_method=sync`, `max_stack_depth=60000`, `shared_buffers=16MB` |
| core_version | PASS | 0 | `PostgreSQL 18.6 (pgrust 0.4-beta) on aarch64-unknown-linux-gnu, 64-bit`; `server_encoding=UTF8` |
| core_dml | PASS | 0 | database/table create, insert/select/update/delete, NULL and UTF8 text checks passed |
| core_transaction | PASS | 0 | BEGIN/INSERT/UPDATE/ROLLBACK left row count and values unchanged |
| core_types | PASS | 0 | basic types, aggregates, join and sort assertions passed |
| core_encoding_gate | PASS | 0 | SQL_ASCII database rejected with UTF-8-only error as expected |
| columnar | PASS | 0 | pgrcolumnar registered; insert/select/update/delete verified (final 2 rows, sum 14.0) |
| health | PASS | 0 | `deploy/monitoring/healthcheck.sh` status=healthy exit=0 (JSON; process/socket/SQL/data-dir/disk checks) |
| supervisor | PASS | 0 | `deploy/supervisor/pgrust-supervisor.sh --check` OK (configuration validation only; no supervised crash/restart drill) |

Note: the first attempt ran as container `root` and failed in `initdb` with
`"root" execution of the PostgreSQL server is not permitted.` This is the
expected upstream PostgreSQL privilege guard, not a pgrust bug; rerunning as
the unprivileged `pgrust` user passed. GitHub-hosted `ubuntu-24.04` jobs run
as the non-root `runner` user, so the workflow does not need a change.

## Workflow assumptions verified

- The apt dependency list in `.github/workflows/live-smoke.yml`
  (`build-essential pkg-config libre2-dev libssl-dev`) is sufficient to build
  `fast-profile` default features; no extra package was needed.
- `cargo build --locked --profile fast-profile -p main_main -p initdb -p psql`
  succeeds with Rust 1.96.0 and stages `target/fast-profile/share/postgres.bki`.
- The live harness modes and arguments in the workflow
  (`core,columnar,health,supervisor`, `--timeout 180`, Markdown/JSON reports)
  pass on Linux with Python 3 present (used for dynamic port selection) and
  `procps` present (used by the healthcheck's process checks; standard on
  GitHub Ubuntu runners).
- `bash -n scripts/ci/live-pgrust-drills.sh`, `actionlint`, Ruby YAML parse,
  and `shellcheck` all pass locally for the unchanged workflow and harness.

## Artifacts (outside the repository)

Saved for follow-up Linux workers at:

```text
/Users/nx3/ws_outrepo/pgrust-linux-artifacts/fast-profile/
  postgres            96 MB
  initdb              4.4 MB
  psql                5.0 MB
  share/              5.0 MB (876 files)
  SHA256SUMS
  build.log
  live.log
  linux-report.md
  linux-report.json
```

Total size: ~111 MB. SHA-256 of binaries:

```text
0c0cf6d1ad43a23a15e038a2434c5d3726946e10529b239ccc52a611da18e038  postgres
fc48998e81bbe0022af28a03f15171d1abc6a4ee9f02f83c7e85feb97bc17906  initdb
cba36f4526f8e166b171779aa959e66f048bd6eb39c1ee6ef40b66acea4d6a26  psql
```

The binaries are dynamically linked against glibc 2.36 and OpenSSL 3
(`libssl.so.3`/`libcrypto.so.3`); run them on a Linux arm64 host with those
libraries or inside the `rust:1.96-bookworm` container. No binaries were
committed to the repository.

## What remains unvalidated

- GitHub Actions execution of `.github/workflows/live-smoke.yml` (still no CI
  run evidence; local container proof only).
- Linux **x86_64** build and live run (this run was aarch64 only; workflow
  targets `ubuntu-24.04` x86_64 with glibc 2.39).
- Release/dist profile and `main_main/full` features (Snowball stemmers,
  extra contrib, vendored OpenSSL, LTO/strip); this was `fast-profile` default
  features only.
- `backup-restore` mode (needs official PostgreSQL 18 tools; omitted from
  `--modes`), experimental pgrust PITR, replication/failover, logical/physical
  upgrade, long connection/RSS soak, crash injection, and supervised
  crash/restart behavior (supervisor step is `--check` only).
- Negative/fault paths for healthcheck and server shutdown beyond the
  disposable-cluster clean shutdown exercised by the harness.
- Performance, memory floor, and 24–72 h stability on Linux.
