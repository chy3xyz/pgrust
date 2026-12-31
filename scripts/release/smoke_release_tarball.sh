#!/usr/bin/env bash
# smoke_release_tarball.sh — unpacked tarball smoke test for packaged pgrust releases.
#
# Mirrors the release workflow's inline smoke step (W60/W108/W117/W120):
#   * sidecar and in-tarball SHA256SUMS verification
#   * layout/docs/BUILD_INFO.json/README/LICENSE/NOTICE/release notes
#   * repository operator payload presence: scripts/ops/, deploy/,
#     docs/runbooks/, plus preflight --help/default-deploy-dir resolution
#   * --version/--help for all six packaged binaries
#   * disposable initdb -> pg_controldata -D <data> -> pg_checksums --check -D <data>
#   * server start -> psql SELECT version() + SQL/columnar smoke -> clean shutdown
#   * post-shutdown bounded pg_waldump first-record and --stats --limit 25 checks
#
# Uses no network and never modifies the tarball. In the release workflow Linux
# runs in a root container; the pgrust server refuses root, so this script
# re-executes itself through `runuser -u pgrust` when invoked as root.

set -euo pipefail

SCRIPT_NAME="$(basename "$0")"

usage() {
  cat <<'EOF'
usage: scripts/release/smoke_release_tarball.sh --tarball FILE --version VERSION \
       --platform PLATFORM [--build-id ID]

Unpack and smoke-test a packaged pgrust release tarball:
  - verify <tarball>.sha256 sidecar and in-tarball SHA256SUMS
  - verify layout (README.md, LICENSE, NOTICE, BUILD_INFO.json, bin/share/)
  - verify operator payload (scripts/ops/, deploy/, docs/runbooks/), including
    single_node_preflight.sh --help and default --deploy-dir tarball resolution
  - run --version/--help for postgres, initdb, psql, pg_controldata,
    pg_checksums, and pg_waldump
  - initdb -> pg_controldata/pg_checksums fresh-cluster checks
  - start server on a unix socket, run psql SELECT version() + SQL/columnar
    smoke assertions, stop cleanly with SIGINT
  - run bounded pg_waldump first-record and --stats --limit 25 checks

The --version must match the compiled PGRUST_VERSION embedded in the packaged
server (the workflow derives it from crates/backend/utils/misc/guc_tables/src/consts.rs).
--build-id is optional; when set it must appear in select version().
EOF
}

die() {
  printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
  exit 1
}

TARBALL=""
VERSION=""
PLATFORM=""
BUILD_ID=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --tarball)
      [ "$#" -ge 2 ] || die "--tarball requires a value"
      TARBALL="$2"
      shift 2
      ;;
    --version)
      [ "$#" -ge 2 ] || die "--version requires a value"
      VERSION="$2"
      shift 2
      ;;
    --platform)
      [ "$#" -ge 2 ] || die "--platform requires a value"
      PLATFORM="$2"
      shift 2
      ;;
    --build-id)
      [ "$#" -ge 2 ] || die "--build-id requires a value"
      BUILD_ID="$2"
      shift 2
      ;;
    *)
      die "unknown argument: $1 (try --help)"
      ;;
  esac
done

[ -n "$TARBALL" ] || die "--tarball is required"
[ -n "$VERSION" ] || die "--version is required"
[ -n "$PLATFORM" ] || die "--platform is required"
case "$TARBALL" in
  /*) ;;
  *) TARBALL="$PWD/$TARBALL" ;;
esac
[ -f "$TARBALL" ] || die "tarball not found: $TARBALL"

if [ "$(id -u)" = "0" ] && command -v runuser >/dev/null 2>&1 && [ "${PGRUST_SMOKE_REEXEC:-0}" != "1" ]; then
  # pgrust refuses to run as root (GitHub container jobs default to root), so
  # run the live smoke as a dedicated unprivileged user.
  id -u pgrust >/dev/null 2>&1 || useradd --create-home --shell /bin/bash pgrust
  chmod -R a+rX "$(dirname "$TARBALL")" 2>/dev/null || true
  RUNNER="$(mktemp /tmp/pgrust-smoke-script.XXXXXX)"
  cp "$0" "$RUNNER"
  chmod 0755 "$RUNNER"
  rc=0
  runuser -u pgrust -- env \
    PGRUST_SMOKE_REEXEC=1 \
    TMPDIR=/tmp \
    bash "$RUNNER" \
      --tarball "$TARBALL" \
      --version "$VERSION" \
      --platform "$PLATFORM" \
      --build-id "$BUILD_ID" || rc=$?
  rm -f "$RUNNER"
  exit "$rc"
fi

SHAFILE="${TARBALL}.sha256"
test -f "$TARBALL"
test -f "$SHAFILE"
(
  cd "$(dirname "$TARBALL")"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -c "$(basename "$SHAFILE")"
  else
    shasum -a 256 -c "$(basename "$SHAFILE")"
  fi
)
SMOKE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-smoke.XXXXXX")"
SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill -INT "$SERVER_PID" 2>/dev/null || true
    for _ in $(seq 1 60); do
      kill -0 "$SERVER_PID" 2>/dev/null || break
      sleep 0.5
    done
    if kill -0 "$SERVER_PID" 2>/dev/null; then
      kill -TERM "$SERVER_PID" 2>/dev/null || true
    fi
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$SMOKE_DIR"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

tar -xzf "$TARBALL" -C "$SMOKE_DIR"
ROOT="$(cd "$SMOKE_DIR/pgrust-${VERSION}-${PLATFORM}" && pwd -P)"
test -f "$ROOT/README.md"
test -f "$ROOT/LICENSE"
test -f "$ROOT/NOTICE"
test -f "$ROOT/BUILD_INFO.json"
test -f "$ROOT/SHA256SUMS"
test -f "$ROOT/bin/share/postgres.bki"
test -d "$ROOT/bin/share/timezone"
grep -Fq '"binaries": ["postgres", "initdb", "psql", "pg_controldata", "pg_checksums", "pg_waldump"]' "$ROOT/BUILD_INFO.json"
grep -Fq '"payload_dirs": ["deploy", "docs/runbooks", "scripts/ops"]' "$ROOT/BUILD_INFO.json"
grep -Fq '"layout": "bin/{postgres,initdb,psql,pg_controldata,pg_checksums,pg_waldump,share/}, deploy/, docs/runbooks/, scripts/ops/"' "$ROOT/BUILD_INFO.json"
test -d "$ROOT/scripts/ops"
test -x "$ROOT/scripts/ops/single_node_preflight.sh"
test -x "$ROOT/scripts/ops/test_single_node_preflight.sh"
test -f "$ROOT/deploy/systemd/pgrust.service"
test -f "$ROOT/deploy/systemd/pgrust.env.example"
test -f "$ROOT/deploy/backup/pgrust-backup.service"
test -f "$ROOT/deploy/backup/pgrust-backup.timer"
test -f "$ROOT/deploy/backup/pgrust-backup.env.example"
test -f "$ROOT/docs/runbooks/operations.md"
test -f "$ROOT/docs/runbooks/backup-restore-pitr.md"
test ! -e "$ROOT/bin/pg_dump"
test ! -e "$ROOT/bin/pg_dumpall"
test ! -e "$ROOT/bin/pg_restore"
test ! -e "$ROOT/bin/pg_basebackup"
test ! -e "$ROOT/bin/pg_verifybackup"
(
  cd "$ROOT"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -c SHA256SUMS
  else
    shasum -a 256 -c SHA256SUMS
  fi
)
grep -q '  scripts/ops/single_node_preflight.sh$' "$ROOT/SHA256SUMS"
grep -q '  scripts/ops/test_single_node_preflight.sh$' "$ROOT/SHA256SUMS"
grep -q '  deploy/systemd/pgrust.service$' "$ROOT/SHA256SUMS"
grep -q '  deploy/backup/pgrust-backup.service$' "$ROOT/SHA256SUMS"
grep -q '  docs/runbooks/operations.md$' "$ROOT/SHA256SUMS"
grep -q '  docs/runbooks/backup-restore-pitr.md$' "$ROOT/SHA256SUMS"
"$ROOT/scripts/ops/single_node_preflight.sh" --help >/dev/null
PREFLIGHT_JSON="$SMOKE_DIR/preflight.json"
preflight_rc=0
"$ROOT/scripts/ops/single_node_preflight.sh" --json \
  --pgrust-dir "$SMOKE_DIR/missing-pgrust-tree" \
  >"$PREFLIGHT_JSON" 2>"$SMOKE_DIR/preflight.err" || preflight_rc=$?
if [ "$preflight_rc" -ne 1 ]; then
  cat "$SMOKE_DIR/preflight.err" >&2
  echo "single_node_preflight.sh --json expected exit 1 for missing pgrust tree, got $preflight_rc" >&2
  exit 1
fi
grep -Fq '"tool": "single_node_preflight.sh"' "$PREFLIGHT_JSON"
grep -Fq "\"deploy_dir\": \"$ROOT/deploy\"" "$PREFLIGHT_JSON"
unset PGRUST_PGSHAREDIR PGRUST_TZDIR
"$ROOT/bin/postgres" --version
"$ROOT/bin/initdb" --version
"$ROOT/bin/psql" --version
"$ROOT/bin/pg_controldata" --version
"$ROOT/bin/pg_controldata" --help >/dev/null
"$ROOT/bin/pg_checksums" --version
"$ROOT/bin/pg_checksums" --help >/dev/null
"$ROOT/bin/pg_waldump" --version
"$ROOT/bin/pg_waldump" --help >/dev/null
mkdir -p "$SMOKE_DIR/data" "$SMOKE_DIR/socket"
(
  ulimit -s 65520 2>/dev/null || true
  export RUST_MIN_STACK=33554432
  "$ROOT/bin/initdb" -D "$SMOKE_DIR/data" --no-locale --encoding UTF8 -U postgres -A trust
)
"$ROOT/bin/pg_controldata" -D "$SMOKE_DIR/data" >"$SMOKE_DIR/pg_controldata.out" 2>"$SMOKE_DIR/pg_controldata.err"
grep -q '^pg_control version number: *1800$' "$SMOKE_DIR/pg_controldata.out"
if [ -s "$SMOKE_DIR/pg_controldata.err" ]; then
  echo "pg_controldata reported warnings on fresh initdb cluster:" >&2
  cat "$SMOKE_DIR/pg_controldata.err" >&2
  exit 1
fi
"$ROOT/bin/pg_checksums" --check -D "$SMOKE_DIR/data" \
  >"$SMOKE_DIR/pg_checksums.out" 2>"$SMOKE_DIR/pg_checksums.err"
grep -q '^Checksum operation completed$' "$SMOKE_DIR/pg_checksums.out"
grep -q '^Bad checksums: *0$' "$SMOKE_DIR/pg_checksums.out"
grep -q '^Data checksum version: *1$' "$SMOKE_DIR/pg_checksums.out"
if [ -s "$SMOKE_DIR/pg_checksums.err" ]; then
  echo "pg_checksums reported warnings on fresh initdb cluster:" >&2
  cat "$SMOKE_DIR/pg_checksums.err" >&2
  exit 1
fi
PORT=5432
(
  ulimit -s 65520 2>/dev/null || true
  export RUST_MIN_STACK=33554432
  exec "$ROOT/bin/postgres" -D "$SMOKE_DIR/data" -k "$SMOKE_DIR/socket" -p "$PORT" \
    -c listen_addresses= -c io_method=sync -c max_stack_depth=60000 -c shared_buffers=16MB
) >"$SMOKE_DIR/server.log" 2>&1 &
SERVER_PID=$!
run_psql() {
  "$ROOT/bin/psql" -h "$SMOKE_DIR/socket" -p "$PORT" -U postgres -d postgres \
    -X -v ON_ERROR_STOP=1 -At "$@"
}
ready=0
for _ in $(seq 1 120); do
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    break
  fi
  if run_psql -c "SELECT 1" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 0.5
done
if [ "$ready" -ne 1 ]; then
  echo "server failed to become ready" >&2
  cat "$SMOKE_DIR/server.log" >&2 || true
  exit 1
fi
version="$(run_psql -c 'SELECT version()')"
echo "server version: $version"
case "$version" in
  *"PostgreSQL 18.6 (pgrust ${VERSION}"*) ;;
  *)
    echo "unexpected server version: $version" >&2
    exit 1
    ;;
esac
if [ -n "$BUILD_ID" ]; then
  case "$version" in
    *"build ${BUILD_ID}"*) ;;
    *)
      echo "server version lacks build id ${BUILD_ID}: $version" >&2
      exit 1
      ;;
  esac
fi
cat > "$SMOKE_DIR/smoke.sql" <<'SQL'
CREATE TABLE smoke_rel (id integer PRIMARY KEY, note text, amount numeric(10,2));
INSERT INTO smoke_rel VALUES (1, 'alpha', 10.5), (2, 'beta', NULL);
SELECT count(*) = 2 AND min(note) = 'alpha' AND max(amount) = 10.50 FROM smoke_rel;
CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;
CREATE TABLE smoke_col (id bigint, kind text, val double precision) USING pgrcolumnar;
INSERT INTO smoke_col VALUES (1, 'alpha', 1.5), (2, 'beta', 2.5);
UPDATE smoke_col SET val = val + 10 WHERE id = 2;
DELETE FROM smoke_col WHERE id = 1;
SELECT count(*) = 1 AND min(val) = 12.5 FROM smoke_col;
SQL
sql_out="$(run_psql -f "$SMOKE_DIR/smoke.sql")"
printf '%s\n' "$sql_out"
if [ "$(printf '%s\n' "$sql_out" | grep -c '^t$')" -lt 2 ]; then
  echo "SQL/columnar smoke assertions failed" >&2
  exit 1
fi
kill -INT "$SERVER_PID"
wait_rc=0
wait "$SERVER_PID" || wait_rc=$?
SERVER_PID=""
if [ "$wait_rc" -ne 0 ]; then
  echo "server exited non-zero after SIGINT: $wait_rc" >&2
  exit 1
fi
WAL_SEG="$(find "$SMOKE_DIR/data/pg_wal" -maxdepth 1 -type f -exec basename {} \; \
  | grep -E '^[0-9A-F]{24}$' | LC_ALL=C sort | head -n 1 || true)"
test -n "$WAL_SEG"
# Bounded reads: current pgrust WAL ends in zero space, so a to-end read
# reports an invalid record length at the zero tail.
"$ROOT/bin/pg_waldump" -p "$SMOKE_DIR/data/pg_wal" "$WAL_SEG" --limit 1 \
  >"$SMOKE_DIR/pg_waldump_first.out" 2>"$SMOKE_DIR/pg_waldump_first.err"
grep -q 'rmgr: ' "$SMOKE_DIR/pg_waldump_first.out"
"$ROOT/bin/pg_waldump" -p "$SMOKE_DIR/data/pg_wal" "$WAL_SEG" --stats --limit 25 \
  >"$SMOKE_DIR/pg_waldump_stats.out" 2>"$SMOKE_DIR/pg_waldump_stats.err"
grep -q '^WAL statistics between ' "$SMOKE_DIR/pg_waldump_stats.out"
grep -q '^Total ' "$SMOKE_DIR/pg_waldump_stats.out"
if [ -s "$SMOKE_DIR/pg_waldump_first.err" ] || [ -s "$SMOKE_DIR/pg_waldump_stats.err" ]; then
  echo "pg_waldump reported warnings on fresh initdb cluster:" >&2
  cat "$SMOKE_DIR/pg_waldump_first.err" "$SMOKE_DIR/pg_waldump_stats.err" >&2
  exit 1
fi
echo "SMOKE_OK"
echo "::notice title=Tarball smoke::$(basename "$TARBALL") passed layout, operator payload/preflight, checksum, pg_controldata/pg_checksums/pg_waldump, and live SQL/columnar smoke."
