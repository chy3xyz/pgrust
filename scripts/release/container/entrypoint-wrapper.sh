#!/usr/bin/env bash
# Container entrypoint wrapper for the packaged pgrust image.
#
# The pgrust-compatible PostgreSQL entrypoint is staged as
# /usr/local/bin/docker-entrypoint.pgrust.sh (from docker/entrypoint.sh).
# This wrapper sources it and overrides only the internal SQL helper so that
# pgrust's psql (which defaults to /tmp for a bare socket connection, unlike
# the Debian C psql wrapper) connects to the image's /var/run/postgresql
# socket during initdb/init-script setup. All other entrypoint behavior is
# unchanged from docker/entrypoint.sh.

set -Eeo pipefail

ENTRYPOINT_LIB="${PGRUST_ENTRYPOINT_LIB:-/usr/local/bin/docker-entrypoint.pgrust.sh}"
if [ ! -f "$ENTRYPOINT_LIB" ]; then
    echo "error: pgrust entrypoint library missing: $ENTRYPOINT_LIB" >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$ENTRYPOINT_LIB"
if ! declare -F _main >/dev/null 2>&1; then
    echo "error: pgrust entrypoint library did not define _main" >&2
    exit 1
fi

# Override the sourced helper: keep upstream semantics, but point PGHOST at
# the pgrust socket directory instead of clearing it.
docker_process_sql() {
    local query_runner=( psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --no-password --no-psqlrc )
    if [ -n "${POSTGRES_DB:-}" ]; then
        query_runner+=( --dbname "$POSTGRES_DB" )
    fi
    PGHOST="${PGRUST_SOCKET_DIR:-/var/run/postgresql}" PGHOSTADDR="" "${query_runner[@]}" "$@"
}

_main "$@"
