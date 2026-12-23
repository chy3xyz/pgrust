#!/usr/bin/env bash
# ha_multicontainer_node.sh — disposable container helper for the W181
# experimental multi-container HA/fencing drill (ha_multicontainer_drill.sh).
#
# Runs INSIDE disposable postgres:18 containers on an isolated Docker bridge
# network. Not a production supervisor or HA agent.
#
# Subcommands:
#   server primary|standby
#       Container entrypoint. When started as root, chowns the container-local
#       PGDATA and drops to the postgres user via gosu. Primary runs pgrust
#       initdb on first start then execs pgrust postgres. Standby waits for
#       the primary, runs official PG18 pg_basebackup + pg_verifybackup into
#       the container-local data dir, writes recovery config and execs pgrust
#       postgres as a hot standby streaming over TCP.
#   witness_rpc HOST PORT REQUEST
#       Bounded single-line TCP client for quorum_witness.pl (used by the
#       coordinator container). Prints the response or UNAVAILABLE code=...
set -euo pipefail

SCRIPT_NAME=$(basename "$0")

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: ha_multicontainer_node.sh server primary|standby
       ha_multicontainer_node.sh witness_rpc HOST PORT REQUEST
       ha_multicontainer_node.sh --help

Disposable container helper for ha_multicontainer_drill.sh (experimental,
single Docker host; not a production supervisor or HA agent). Database server
modes drop to the postgres user and run pgrust initdb/basebackup/verifybackup
and pgrust postgres inside the container; witness_rpc is a bounded one-line
TCP client for quorum_witness.pl.
EOF
}

cmd=${1:-}
case "$cmd" in
    -h|--help)
        usage
        exit 0
        ;;
    server)
        mode=${2:-}
        case "$mode" in
            primary|standby) ;;
            *) die "server mode must be primary or standby" ;;
        esac
        PGDATA=${PGDATA:-/var/lib/pgrust}
        PGPORT=${PGPORT:-55432}
        PGRUST_BIN=${PGRUST_BIN:-/opt/pgrust/bin}
        PGRUST_PGSHAREDIR=${PGRUST_PGSHAREDIR:-/opt/pgrust/share}
        if [ "$(id -u)" = "0" ]; then
            mkdir -p "$PGDATA" /var/run/postgresql
            chown -R postgres:postgres "$PGDATA" /var/run/postgresql
            chmod 700 "$PGDATA"
            exec gosu postgres "$0" server "$mode"
        fi
        if [ "$(id -un)" != "postgres" ]; then
            die "server must run as postgres (got $(id -un)); starting as root drops via gosu"
        fi
        [ -x "$PGRUST_BIN/postgres" ] || die "missing pgrust postgres binary at $PGRUST_BIN/postgres"
        [ -f "$PGRUST_PGSHAREDIR/postgres.bki" ] || die "missing pgrust share/postgres.bki at $PGRUST_PGSHAREDIR"
        export PGRUST_PGSHAREDIR
        export RUST_MIN_STACK=${RUST_MIN_STACK:-33554432}
        ulimit -s 65520 2>/dev/null || true
        cd /tmp

        write_base_config() {
            cat > "$PGDATA/postgresql.conf" <<EOF
listen_addresses = '*'
port = $PGPORT
unix_socket_directories = '/var/run/postgresql'
max_connections = 50
wal_level = replica
max_wal_senders = 10
max_replication_slots = 10
max_prepared_transactions = 10
hot_standby = on
wal_receiver_status_interval = 1
wal_retrieve_retry_interval = 1
wal_sender_timeout = 5s
io_method = sync
max_stack_depth = 60000
logging_collector = off
log_min_messages = debug1
EOF
            cat > "$PGDATA/pg_hba.conf" <<EOF
local all all trust
host all all all trust
host replication all all trust
EOF
            chmod 600 "$PGDATA/postgresql.conf" "$PGDATA/pg_hba.conf"
        }

        if [ "$mode" = "primary" ]; then
            if [ ! -f "$PGDATA/PG_VERSION" ]; then
                "$PGRUST_BIN/initdb" -D "$PGDATA" --no-locale --encoding=UTF8 \
                    -U postgres -A trust --data-checksums
                echo "W181_EVENT=initdb_ok node=$(hostname)"
            fi
            write_base_config
            echo "W181_EVENT=server_start role=primary node=$(hostname) port=$PGPORT"
            exec "$PGRUST_BIN/postgres" -D "$PGDATA" \
                -c io_method=sync -c max_stack_depth=60000
        fi

        PRIMARY_HOST=${PRIMARY_HOST:-primary}
        APP_NAME=${APP_NAME:-s1}
        if [ ! -f "$PGDATA/PG_VERSION" ]; then
            i=0
            until pg_isready -h "$PRIMARY_HOST" -p "$PGPORT" -U postgres -d postgres -q; do
                i=$((i + 1))
                if [ "$i" -ge 300 ]; then
                    die "primary $PRIMARY_HOST:$PGPORT did not become ready for pg_basebackup"
                fi
                sleep 0.2
            done
            pg_basebackup -h "$PRIMARY_HOST" -p "$PGPORT" -U postgres -D "$PGDATA" \
                -X stream -c fast -w
            echo "W181_EVENT=basebackup_ok source=$PRIMARY_HOST node=$(hostname)"
            pg_verifybackup "$PGDATA"
            echo "W181_EVENT=verifybackup_ok node=$(hostname)"
        fi
        write_base_config
        cat >> "$PGDATA/postgresql.conf" <<EOF
primary_conninfo = 'host=$PRIMARY_HOST port=$PGPORT user=postgres application_name=$APP_NAME connect_timeout=10'
EOF
        touch "$PGDATA/standby.signal"
        echo "W181_EVENT=server_start role=standby node=$(hostname) port=$PGPORT primary=$PRIMARY_HOST app=$APP_NAME"
        exec "$PGRUST_BIN/postgres" -D "$PGDATA" \
            -c io_method=sync -c max_stack_depth=60000
        ;;
    witness_rpc)
        [ "$#" -eq 4 ] || die "usage: witness_rpc HOST PORT REQUEST"
        host=$2
        port=$3
        req=$4
        # shellcheck disable=SC2016
        exec timeout 5 perl -MIO::Socket::INET -e '
            my ($host, $port, $req) = @ARGV;
            my $s = IO::Socket::INET->new(
                PeerAddr => $host, PeerPort => $port, Proto => "tcp", Timeout => 3)
                or do { print "UNAVAILABLE code=CONNECT_FAILED\n"; exit 0; };
            print $s "$req\n";
            my $line = <$s>;
            if (!defined $line) {
                print "UNAVAILABLE code=NO_RESPONSE\n";
            } else {
                chomp $line;
                print "$line\n";
            }
        ' "$host" "$port" "$req" 2>/dev/null || printf 'UNAVAILABLE code=CLIENT_ERROR\n'
        ;;
    *)
        usage >&2
        die "unknown or missing subcommand"
        ;;
esac
