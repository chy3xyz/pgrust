#!/usr/bin/env bash
# smoke_container_image.sh — bounded live smoke test for a built pgrust image.
#
# Runs as the image's default non-root USER with no host mounts and no network:
#   1. direct binary smoke: all six pgrust binaries --version/--help, fresh
#      initdb, pg_controldata, pg_checksums --check, server start on a private
#      unix socket, psql SELECT version() + SQL/columnar assertions, clean
#      SIGINT shutdown, bounded pg_waldump reads;
#   2. entrypoint smoke: detached container with POSTGRES_PASSWORD, wait for
#      pgrust psql via the official entrypoint/initdb path, verify PG18 PGDATA
#      layout, pg_isready, simple SQL, then clean `docker stop` (SIGINT) and
#      exit code 0.
#
# No registry push, no image pull, no host bind mounts, and no artifacts are
# written. Temporary containers are removed on EXIT.

set -euo pipefail

export LC_ALL=C
export TZ=UTC

SCRIPT_NAME="$(basename "$0")"

usage() {
    cat <<'EOF'
usage: scripts/release/smoke_container_image.sh --image TAG --version VERSION \
           [--build-id ID] [--help]

Smoke-test a locally built pgrust container image (non-root runtime):
  * verify the image config declares a non-root USER (not empty/root/0)
  * docker run --rm --network none as default user:
      six-binary --version/--help checks, share tree, fresh initdb,
      pg_controldata, pg_checksums --check, server + psql version/SQL/columnar,
      clean SIGINT stop, bounded pg_waldump
  * detached entrypoint smoke (--network none, no host mounts):
      POSTGRES_PASSWORD startup through docker-entrypoint.sh, PG18 PGDATA
      /var/lib/postgresql/18/docker, psql readiness/version/SQL, pg_isready,
      docker stop -> exit code 0
  * remove all temporary containers on exit

--version must match the compiled PGRUST_VERSION. --build-id, when set, must
appear in SELECT version() (normally the 7-character commit short id).
Requires a working local Docker daemon and the image already loaded locally.
Exit status: 0 pass, 1 smoke failure, 2 usage error.
EOF
}

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

usage_error() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf "Try '%s --help' for usage.\n" "$SCRIPT_NAME" >&2
    exit 2
}

IMAGE=""
VERSION=""
BUILD_ID=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --image)
            [ "$#" -ge 2 ] || usage_error "--image requires a value"
            IMAGE="$2"
            shift 2
            ;;
        --version)
            [ "$#" -ge 2 ] || usage_error "--version requires a value"
            VERSION="$2"
            shift 2
            ;;
        --build-id)
            [ "$#" -ge 2 ] || usage_error "--build-id requires a value"
            BUILD_ID="$2"
            shift 2
            ;;
        -*)
            usage_error "unknown option: $1"
            ;;
        *)
            usage_error "unexpected argument: $1"
            ;;
    esac
done

[ -n "$IMAGE" ] || usage_error "--image is required"
[ -n "$VERSION" ] || usage_error "--version is required"
case "$VERSION" in
    *[!0-9A-Za-z._+-]*)
        usage_error "--version contains unexpected characters"
        ;;
esac
if [ -n "$BUILD_ID" ]; then
    case "$BUILD_ID" in
        *[!0-9A-Za-z._+-]*)
            usage_error "--build-id contains unexpected characters"
            ;;
    esac
fi

if ! command -v docker >/dev/null 2>&1; then
    die "required tool 'docker' not found in PATH"
fi
if ! docker info >/dev/null 2>&1; then
    die "Docker daemon is not reachable"
fi
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    die "image not found locally: $IMAGE"
fi

CONFIG_USER="$(docker image inspect "$IMAGE" --format '{{.Config.User}}')"
case "$CONFIG_USER" in
    ''|0|root|*:0|*:root)
        die "image must declare a non-root USER (got: '${CONFIG_USER}')"
        ;;
esac
IMAGE_ARCH="$(docker image inspect "$IMAGE" --format '{{.Architecture}}')"
case "$IMAGE_ARCH" in
    arm64|amd64) ;;
    *) die "unsupported image architecture: $IMAGE_ARCH" ;;
esac
IMAGE_PLATFORM="linux/$IMAGE_ARCH"
printf 'container image: %s (config User=%s, platform=%s)\n' "$IMAGE" "$CONFIG_USER" "$IMAGE_PLATFORM"

# 1. Direct smoke as the default non-root user; no host mounts, no network.
if ! docker run --rm --network none --platform "$IMAGE_PLATFORM" -i \
    -e "SMOKE_VERSION=$VERSION" \
    -e "SMOKE_BUILD_ID=$BUILD_ID" \
    --entrypoint /bin/bash "$IMAGE" -s <<'PGRUST_CONTAINER_SMOKE_EOF'
set -euo pipefail
uid="$(id -u)"
if [ "$uid" = "0" ]; then
    echo "container smoke must run as non-root (got uid 0)" >&2
    exit 1
fi
echo "container user: uid=$uid gid=$(id -g) user=$(id -un)"
test -x /usr/local/bin/postgres
test -x /usr/local/bin/initdb
test -x /usr/local/bin/psql
test -x /usr/local/bin/pg_controldata
test -x /usr/local/bin/pg_checksums
test -x /usr/local/bin/pg_waldump
test -f /usr/local/bin/share/postgres.bki
test -d /usr/local/bin/share/timezone
test -d /usr/local/bin/share/extension
test -f /usr/share/doc/pgrust/LICENSE
test -f /usr/share/doc/pgrust/NOTICE
test -f /usr/share/doc/pgrust/BUILD_INFO.json
printf 'postgres: '; /usr/local/bin/postgres --version
printf 'initdb: '; /usr/local/bin/initdb --version
printf 'psql: '; /usr/local/bin/psql --version
printf 'pg_controldata: '; /usr/local/bin/pg_controldata --version
printf 'pg_checksums: '; /usr/local/bin/pg_checksums --version
printf 'pg_waldump: '; /usr/local/bin/pg_waldump --version
/usr/local/bin/pg_controldata --help >/dev/null
/usr/local/bin/pg_checksums --help >/dev/null
/usr/local/bin/pg_waldump --help >/dev/null

SMOKE_DIR="$(mktemp -d /tmp/pgrust-container-smoke.XXXXXX)"
SERVER_PID=""
cleanup() {
    if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill -INT "$SERVER_PID" 2>/dev/null || true
        for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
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
mkdir -p "$SMOKE_DIR/data" "$SMOKE_DIR/socket"
(
    ulimit -s 65520 2>/dev/null || true
    export RUST_MIN_STACK=33554432
    /usr/local/bin/initdb -D "$SMOKE_DIR/data" --no-locale --encoding UTF8 -U postgres -A trust
)
/usr/local/bin/pg_controldata -D "$SMOKE_DIR/data" \
    >"$SMOKE_DIR/pg_controldata.out" 2>"$SMOKE_DIR/pg_controldata.err"
grep -q '^pg_control version number: *1800$' "$SMOKE_DIR/pg_controldata.out"
if [ -s "$SMOKE_DIR/pg_controldata.err" ]; then
    echo "pg_controldata reported warnings:" >&2
    cat "$SMOKE_DIR/pg_controldata.err" >&2
    exit 1
fi
/usr/local/bin/pg_checksums --check -D "$SMOKE_DIR/data" \
    >"$SMOKE_DIR/pg_checksums.out" 2>"$SMOKE_DIR/pg_checksums.err"
grep -q '^Checksum operation completed$' "$SMOKE_DIR/pg_checksums.out"
grep -q '^Bad checksums: *0$' "$SMOKE_DIR/pg_checksums.out"
grep -q '^Data checksum version: *1$' "$SMOKE_DIR/pg_checksums.out"
if [ -s "$SMOKE_DIR/pg_checksums.err" ]; then
    echo "pg_checksums reported warnings:" >&2
    cat "$SMOKE_DIR/pg_checksums.err" >&2
    exit 1
fi
(
    ulimit -s 65520 2>/dev/null || true
    export RUST_MIN_STACK=33554432
    exec /usr/local/bin/postgres -D "$SMOKE_DIR/data" -k "$SMOKE_DIR/socket" -p 5432 \
        -c listen_addresses= -c io_method=sync -c max_stack_depth=60000 -c shared_buffers=16MB
) >"$SMOKE_DIR/server.log" 2>&1 &
SERVER_PID=$!
run_psql() {
    /usr/local/bin/psql -h "$SMOKE_DIR/socket" -p 5432 -U postgres -d postgres \
        -X -v ON_ERROR_STOP=1 -At "$@"
}
ready=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 61 62 63 64 65 66 67 68 69 70 71 72 73 74 75 76 77 78 79 80 81 82 83 84 85 86 87 88 89 90; do
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
        break
    fi
    if run_psql -c "SELECT 1" >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 1
done
if [ "$ready" -ne 1 ]; then
    echo "server failed to become ready" >&2
    cat "$SMOKE_DIR/server.log" >&2 || true
    exit 1
fi
version="$(run_psql -c 'SELECT version()')"
echo "server version: $version"
case "$version" in
    *"PostgreSQL 18.6 (pgrust ${SMOKE_VERSION}"*) ;;
    *)
        echo "unexpected server version: $version" >&2
        exit 1
        ;;
esac
if [ -n "${SMOKE_BUILD_ID:-}" ]; then
    case "$version" in
        *"build ${SMOKE_BUILD_ID}"*) ;;
        *)
            echo "server version lacks build id ${SMOKE_BUILD_ID}: $version" >&2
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
WAL_SEG=""
for candidate in "$SMOKE_DIR/data/pg_wal"/*; do
    base="${candidate##*/}"
    case "$base" in
        [0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F])
            if [ -f "$candidate" ]; then
                if [ -z "$WAL_SEG" ] || [ "$base" \< "$WAL_SEG" ]; then
                    WAL_SEG="$base"
                fi
            fi
            ;;
    esac
done
test -n "$WAL_SEG"
/usr/local/bin/pg_waldump -p "$SMOKE_DIR/data/pg_wal" "$WAL_SEG" --limit 1 \
    >"$SMOKE_DIR/pg_waldump_first.out" 2>"$SMOKE_DIR/pg_waldump_first.err"
grep -q 'rmgr: ' "$SMOKE_DIR/pg_waldump_first.out"
/usr/local/bin/pg_waldump -p "$SMOKE_DIR/data/pg_wal" "$WAL_SEG" --stats --limit 25 \
    >"$SMOKE_DIR/pg_waldump_stats.out" 2>"$SMOKE_DIR/pg_waldump_stats.err"
grep -q '^WAL statistics between ' "$SMOKE_DIR/pg_waldump_stats.out"
grep -q '^Total ' "$SMOKE_DIR/pg_waldump_stats.out"
if [ -s "$SMOKE_DIR/pg_waldump_first.err" ] || [ -s "$SMOKE_DIR/pg_waldump_stats.err" ]; then
    echo "pg_waldump reported warnings:" >&2
    cat "$SMOKE_DIR/pg_waldump_first.err" "$SMOKE_DIR/pg_waldump_stats.err" >&2
    exit 1
fi
echo "CONTAINER_SMOKE_OK"
PGRUST_CONTAINER_SMOKE_EOF
then
    die "direct non-root container smoke failed"
fi
printf 'direct non-root container smoke: OK\n'

# 2. Entrypoint/initdb/health smoke via the official PostgreSQL 18 entrypoint
# shape. No host mounts, no network; removes the container on exit.
NAME="pgrust-container-smoke-$$"
cleanup_container() {
    docker rm -f "$NAME" >/dev/null 2>&1 || true
}
trap cleanup_container EXIT
trap 'exit 1' HUP INT TERM
cleanup_container
if ! docker run -d --name "$NAME" --network none --platform "$IMAGE_PLATFORM" \
    -e POSTGRES_PASSWORD=smoke-pass "$IMAGE" >/dev/null; then
    die "failed to start entrypoint smoke container"
fi
entry_ready=0
i=0
while [ "$i" -lt 90 ]; do
    state="$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null || true)"
    if [ "$state" != "true" ]; then
        docker logs "$NAME" >&2 || true
        die "entrypoint smoke container exited before becoming ready"
    fi
    # Wait for the entrypoint to finish the temporary initdb/setup server
    # phase before treating the socket as the final server.
    container_logs="$(docker logs "$NAME" 2>&1 || true)"
    case "$container_logs" in
        *"PostgreSQL init process complete"*)
            if docker exec -e PGPASSWORD=smoke-pass "$NAME" \
                psql -h /var/run/postgresql -U postgres -d postgres -tAc 'SELECT 1' \
                >/dev/null 2>&1; then
                entry_ready=1
                break
            fi
            ;;
    esac
    i=$((i + 1))
    sleep 1
done
if [ "$entry_ready" -ne 1 ]; then
    docker logs "$NAME" >&2 || true
    die "entrypoint smoke container did not become ready"
fi
if ! docker exec "$NAME" sh -c \
    'test -f /var/lib/postgresql/18/docker/PG_VERSION && grep -qx 18 /var/lib/postgresql/18/docker/PG_VERSION'; then
    die "entrypoint did not initialize the PG18 PGDATA layout (/var/lib/postgresql/18/docker)"
fi
entry_version="$(docker exec -e PGPASSWORD=smoke-pass "$NAME" \
    psql -h /var/run/postgresql -U postgres -d postgres -X -tAc 'SELECT version()')"
printf 'entrypoint version: %s\n' "$entry_version"
case "$entry_version" in
    *"PostgreSQL 18.6 (pgrust ${VERSION}"*) ;;
    *) die "unexpected entrypoint server version: $entry_version" ;;
esac
if [ -n "$BUILD_ID" ]; then
    case "$entry_version" in
        *"build ${BUILD_ID}"*) ;;
        *) die "entrypoint server version lacks build id ${BUILD_ID}: $entry_version" ;;
    esac
fi
if ! docker exec -e PGPASSWORD=smoke-pass "$NAME" \
    psql -h /var/run/postgresql -U postgres -d postgres -X -v ON_ERROR_STOP=1 -q \
    -c "CREATE TABLE entry_smoke (id int); INSERT INTO entry_smoke VALUES (1)" >/dev/null; then
    die "entrypoint SQL setup failed"
fi
entry_sql_out=""
if ! entry_sql_out="$(docker exec -e PGPASSWORD=smoke-pass "$NAME" \
    psql -h /var/run/postgresql -U postgres -d postgres -X -tAc 'SELECT count(*) FROM entry_smoke')"; then
    die "entrypoint SQL query failed"
fi
if [ "$entry_sql_out" != "1" ]; then
    die "entrypoint SQL smoke returned unexpected output: $entry_sql_out"
fi
if ! docker exec "$NAME" pg_isready -h /var/run/postgresql -U postgres -d postgres >/dev/null; then
    die "pg_isready health probe failed"
fi
if ! docker stop -t 30 "$NAME" >/dev/null; then
    die "docker stop failed for entrypoint smoke container"
fi
exit_code="$(docker inspect -f '{{.State.ExitCode}}' "$NAME" 2>/dev/null || echo unknown)"
if [ "$exit_code" != "0" ]; then
    docker logs "$NAME" >&2 || true
    die "entrypoint smoke container exited with $exit_code after SIGINT stop"
fi
cleanup_container
trap - EXIT HUP INT TERM
printf 'entrypoint/initdb/health container smoke: OK\n'
printf 'SMOKE_CONTAINER_IMAGE_OK\n'
