#!/usr/bin/env bash
# shellcheck disable=SC2317
# pgwaldump_crossverify_drill.sh - W201 live pg_waldump cross-verification
# evidence generator (runs inside a disposable Linux container, typically
# postgres:18 --network none as user postgres).
#
# Generates two real-WAL evidence scenarios plus clean-zero-tail fixtures:
#   native/ - official PostgreSQL 18 workload (heap/index/vacuum/DDL/
#             savepoints/2PC/logical messages/tablespace) decoded by
#             official PG18 pg_waldump, the candidate pgrust pg_waldump and
#             the bundled W168 artifact pg_waldump; every probe must be
#             byte-identical (stdout/stderr/rc) across all three tools.
#   pgrust/ - W168 pgrust 0.4-beta workload (heap + pgrcolumnar
#             pgrc_flush/pgrc_compact + WALGEN + DDL) decoded by the same
#             three tools; candidate vs bundled byte-identical, official
#             structurally compared with only the declared pgrust extension
#             differences normalized (pgrc rmid 150, Storage TABLE_DIR_GEN);
#             pgrust-only -D/--pgdata/--path/--stats-only options compared
#             against -p/--stats.
#   */zero_tail/ - fresh initdb cluster clean all-zero WAL tail: bounded
#             (--limit=1) output identical for all three tools; unbounded
#             official exits 1 with invalid-record-length while
#             candidate/bundled exit 0 with empty stderr and identical
#             stdout.
#
# Writes probes.tsv + probes/<name>/{args.txt,<tool>.{out,err,rc}} and
# meta.env under each scenario. The companion comparator
# scripts/ops/pgwaldump_crossverify.py validates this evidence layout and
# emits the JSON report. Experimental small-scale evidence only.
set -uo pipefail

SCRIPT_NAME=$(basename "$0")
CANDIDATE=""
PGRUST_BIN_DIR=""
PG_BIN=${W201_PG_BIN:-/usr/lib/postgresql/18/bin}
EVIDENCE=""
CHECK_ONLY=0
IMAGE_LABEL=${W201_IMAGE_LABEL:-postgres:18}
PRIMARY_PORT=${W201_PORT:-55433}

usage() {
    cat <<EOF
Usage: $SCRIPT_NAME [options]

Options:
  --candidate PATH       candidate pgrust pg_waldump (built from this tree)
  --pgrust-bin-dir DIR   W168 pgrust artifact bin dir (postgres, initdb,
                         psql, pg_waldump, share/) or artifact root with bin/
  --pg-bin DIR           official PG18 tools dir (default /usr/lib/postgresql/18/bin)
  --evidence-dir DIR     write native/ and pgrust/ evidence scenarios here
  --check                preflight only (no files created); exit 0 if usable
  --help                 show this help

Run inside a disposable Linux container (postgres:18 --network none,
user postgres) with a writable evidence mount. Experimental small-scale
cross-verification; not WAL replay or data-recovery evidence.
EOF
}

die() { printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 1; }
usage_error() { printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 2; }

while [ $# -gt 0 ]; do
    case "$1" in
        --candidate) [ $# -ge 2 ] || usage_error "--candidate needs a value"; CANDIDATE=$2; shift 2 ;;
        --candidate=*) CANDIDATE=${1#*=}; shift ;;
        --pgrust-bin-dir) [ $# -ge 2 ] || usage_error "--pgrust-bin-dir needs a value"; PGRUST_BIN_DIR=$2; shift 2 ;;
        --pgrust-bin-dir=*) PGRUST_BIN_DIR=${1#*=}; shift ;;
        --pg-bin) [ $# -ge 2 ] || usage_error "--pg-bin needs a value"; PG_BIN=$2; shift 2 ;;
        --pg-bin=*) PG_BIN=${1#*=}; shift ;;
        --evidence-dir) [ $# -ge 2 ] || usage_error "--evidence-dir needs a value"; EVIDENCE=$2; shift 2 ;;
        --evidence-dir=*) EVIDENCE=${1#*=}; shift ;;
        --check) CHECK_ONLY=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) usage_error "unknown option '$1' (try --help)" ;;
    esac
done

[ -n "$CANDIDATE" ] || die "--candidate is required"
[ -x "$CANDIDATE" ] || die "candidate pg_waldump not executable: $CANDIDATE"
[ -n "$PGRUST_BIN_DIR" ] || die "--pgrust-bin-dir is required"
[ -d "$PGRUST_BIN_DIR" ] || die "pgrust bin dir not found: $PGRUST_BIN_DIR"
PGRUST_BIN_DIR=$(cd "$PGRUST_BIN_DIR" && pwd -P)
if [ -x "$PGRUST_BIN_DIR/bin/postgres" ]; then
    PGRUST_BIN="$PGRUST_BIN_DIR/bin"
    PGRUST_ROOT="$PGRUST_BIN_DIR"
else
    PGRUST_BIN="$PGRUST_BIN_DIR"
    PGRUST_ROOT="$PGRUST_BIN_DIR"
fi
for b in postgres initdb psql pg_waldump; do
    [ -x "$PGRUST_BIN/$b" ] || die "pgrust artifact missing executable: $PGRUST_BIN/$b"
done
if [ -d "$PGRUST_BIN/share" ]; then
    PGRUST_SHARE="$PGRUST_BIN/share"
elif [ -d "$PGRUST_ROOT/share" ]; then
    PGRUST_SHARE="$PGRUST_ROOT/share"
else
    die "pgrust artifact missing share dir under $PGRUST_BIN_DIR"
fi
for b in initdb pg_ctl psql pg_waldump; do
    [ -x "$PG_BIN/$b" ] || die "official PG18 tool missing: $PG_BIN/$b"
done
CANDIDATE=$(cd "$(dirname "$CANDIDATE")" && pwd -P)/$(basename "$CANDIDATE")
CAND_SHA=$(sha256sum "$CANDIDATE" | awk '{print $1}')
BUNDLED_SHA=$(sha256sum "$PGRUST_BIN/pg_waldump" | awk '{print $1}')
DRILL_SHA=$(sha256sum "$0" | awk '{print $1}')
if [ "$CHECK_ONLY" -eq 1 ]; then
    printf '%s: check OK\n' "$SCRIPT_NAME"
    printf '  candidate=%s (%s)\n' "$CANDIDATE" "$("$CANDIDATE" --version 2>&1 | head -n 1)"
    printf '  candidate_sha256=%s bundled_sha256=%s\n' "$CAND_SHA" "$BUNDLED_SHA"
    printf '  pgrust_bin=%s share=%s\n' "$PGRUST_BIN" "$PGRUST_SHARE"
    printf '  official_pg_bin=%s (%s)\n' "$PG_BIN" "$("$PG_BIN/pg_waldump" --version 2>&1 | head -n 1)"
    exit 0
fi
[ -n "$EVIDENCE" ] || die "--evidence-dir is required for live runs"
mkdir -p "$EVIDENCE/native" "$EVIDENCE/pgrust" || die "cannot create evidence dir $EVIDENCE"
EVIDENCE=$(cd "$EVIDENCE" && pwd -P)
export LC_ALL=C TZ=UTC
export PGRUST_PGSHAREDIR="$PGRUST_SHARE"
[ -d "$PGRUST_SHARE/timezone" ] && export PGRUST_TZDIR="$PGRUST_SHARE/timezone"
export RUST_MIN_STACK=33554432
ulimit -s 65520 2>/dev/null || true
WORK=$(mktemp -d /tmp/w201-crossverify.XXXXXX) || die "cannot create work dir"
chmod 700 "$WORK"
HOME="$WORK/nohome"; mkdir -p "$HOME"; export HOME
SRV_PID=""
cleanup() {
    if [ -n "$SRV_PID" ] && kill -0 "$SRV_PID" 2>/dev/null; then
        kill -TERM -- "-$SRV_PID" 2>/dev/null || true
        sleep 1
        kill -KILL -- "-$SRV_PID" 2>/dev/null || true
        wait "$SRV_PID" 2>/dev/null || true
    fi
    rm -rf -- "$WORK"
}
trap cleanup EXIT INT TERM

info() { printf '%s: %s\n' "$SCRIPT_NAME" "$*"; }
tool_bin() {
    case "$1" in
        official) printf '%s' "$PG_BIN/pg_waldump" ;;
        candidate) printf '%s' "$CANDIDATE" ;;
        bundled) printf '%s' "$PGRUST_BIN/pg_waldump" ;;
        *) die "unknown tool $1" ;;
    esac
}

# run_probe <scenario-dir> <name> <tools-csv> <kind> <equiv|-> [args...]
run_probe() {
    local sdir=$1 name=$2 tools=$3 kind=$4 equiv=$5
    shift 5
    local pdir="$sdir/probes/$name"
    mkdir -p "$pdir"
    if [ $# -gt 0 ]; then
        printf '%s\n' "$@" > "$pdir/args.txt"
    else
        : > "$pdir/args.txt"
    fi
    local tool rc
    for tool in ${tools//,/ }; do
        set +e
        "$(tool_bin "$tool")" "$@" > "$pdir/$tool.out" 2> "$pdir/$tool.err"
        rc=$?
        set -e
        printf '%s\n' "$rc" > "$pdir/$tool.rc"
    done
    printf '%s\t%s\t%s\t%s\n' "$name" "$tools" "$kind" "$equiv" >> "$sdir/probes.tsv"
    info "probe $name tools=$tools kind=$kind"
}

write_meta() { # scenario label
    local sdir=$1 scenario=$2
    {
        printf 'scenario=%s\n' "$scenario"
        printf 'drill=%s\n' "$SCRIPT_NAME"
        printf 'drill_sha256=%s\n' "$DRILL_SHA"
        printf 'official_pg_waldump=%s\n' "$("$PG_BIN/pg_waldump" --version 2>&1 | head -n 1)"
        printf 'candidate_pg_waldump=%s\n' "$("$CANDIDATE" --version 2>&1 | head -n 1)"
        printf 'bundled_pg_waldump=%s\n' "$("$PGRUST_BIN/pg_waldump" --version 2>&1 | head -n 1)"
        printf 'candidate_sha256=%s\n' "$CAND_SHA"
        printf 'bundled_sha256=%s\n' "$BUNDLED_SHA"
        printf 'user=%s uid=%s\n' "$(id -un 2>/dev/null || echo unknown)" "$(id -u)"
    } > "$sdir/meta.env"
}

# run_zero_tail <scenario-dir> <wal-dir> <segment>
run_zero_tail() {
    local sdir=$1 waldir=$2 seg=$3
    local zdir="$sdir/zero_tail"
    mkdir -p "$zdir/wal"
    cp -p "$waldir/$seg" "$zdir/wal/$seg"
    : > "$zdir/probes.tsv"
    run_probe "$zdir" unbounded official,candidate,bundled listing - -p "$zdir/wal" "$seg"
    run_probe "$zdir" limit1 official,candidate,bundled listing - -p "$zdir/wal" --limit=1 "$seg"
}

# ===========================================================================
# native/ scenario: official PostgreSQL 18 workload
# ===========================================================================
info "native scenario: official PostgreSQL 18 workload"
NW="$WORK/native"
mkdir -p "$NW/data" "$NW/sock" "$NW/arch" "$NW/ts"
chmod 700 "$NW/ts"
"$PG_BIN/initdb" -D "$NW/data" --no-locale --encoding UTF8 -U postgres -A trust --data-checksums \
    > "$EVIDENCE/native/initdb.log" 2>&1 || die "native initdb failed"
cat >> "$NW/data/postgresql.conf" <<EOF
listen_addresses = ''
port = $PRIMARY_PORT
unix_socket_directories = '$NW/sock'
wal_level = logical
max_prepared_transactions = 8
track_commit_timestamp = on
archive_mode = on
archive_command = 'cp %p $NW/arch/%f'
autovacuum = off
shared_buffers = 16MB
max_wal_size = 64MB
EOF
"$PG_BIN/pg_ctl" -D "$NW/data" -l "$EVIDENCE/native/server.log" -w start \
    > "$EVIDENCE/native/pgctl.log" 2>&1 || die "native server start failed"
# shellcheck disable=SC2120
native_psql() {
    "$PG_BIN/psql" -X -q -v ON_ERROR_STOP=1 -h "$NW/sock" -p "$PRIMARY_PORT" -U postgres -d postgres "$@"
}
native_psql > "$EVIDENCE/native/workload.log" 2>&1 <<SQL || die "native workload failed"
CREATE DATABASE w201db;
CREATE TABLESPACE w201_ts LOCATION '$NW/ts';
CREATE TABLE w201_heap (id int primary key, note text, val int, tags int[], p point);
INSERT INTO w201_heap
  SELECT g, 'note-' || g, (g * 7) % 101, ARRAY[g, g+1], point(g % 100, g % 50)
  FROM generate_series(1, 200) g;
UPDATE w201_heap SET note = note || '-upd', val = val + 1 WHERE id % 10 = 0;
DELETE FROM w201_heap WHERE id % 17 = 0;
INSERT INTO w201_heap SELECT g, 'extra-' || g, g, ARRAY[g], point(g % 90, g % 40)
  FROM generate_series(201, 260) g;
CREATE INDEX w201_hash ON w201_heap USING hash (val);
CREATE INDEX w201_brin ON w201_heap USING brin (id);
CREATE INDEX w201_gin ON w201_heap USING gin (tags);
CREATE INDEX w201_gist ON w201_heap USING gist (p);
CREATE INDEX w201_spgist ON w201_heap USING spgist (note);
CREATE SEQUENCE w201_seq;
SELECT nextval('w201_seq') FROM generate_series(1, 40);
CREATE TABLE w201_ts_tbl (id int primary key, v text) TABLESPACE w201_ts;
INSERT INTO w201_ts_tbl VALUES (1, 'a'), (2, 'b');
UPDATE w201_ts_tbl SET v = 'c' WHERE id = 1;
DELETE FROM w201_ts_tbl WHERE id = 2;
CREATE TABLE w201_trunc (id int);
INSERT INTO w201_trunc SELECT generate_series(1, 30);
TRUNCATE w201_trunc;
ALTER TABLE w201_heap ADD COLUMN extra text DEFAULT 'def';
ALTER TABLE w201_heap ALTER COLUMN val SET NOT NULL;
ALTER TABLE w201_trunc RENAME COLUMN id TO ident;
CREATE TABLE w201_drop_me (id int);
DROP TABLE w201_drop_me;
DROP TABLE w201_trunc;
VACUUM (ANALYZE) w201_heap;
VACUUM (FULL) w201_ts_tbl;
ANALYZE w201_heap;
CHECKPOINT;
SELECT pg_switch_wal();
BEGIN;
INSERT INTO w201_heap VALUES (900, 'savepoint-base', 1, ARRAY[1], point(1,1));
SAVEPOINT sp1;
INSERT INTO w201_heap VALUES (901, 'savepoint-rollback', 2, ARRAY[2], point(2,2));
ROLLBACK TO SAVEPOINT sp1;
SAVEPOINT sp2;
UPDATE w201_heap SET note = 'sp2' WHERE id = 900;
ROLLBACK TO SAVEPOINT sp2;
COMMIT;
BEGIN;
INSERT INTO w201_heap VALUES (902, 'full-rollback', 3, ARRAY[3], point(3,3));
ROLLBACK;
BEGIN;
SELECT id FROM w201_heap WHERE id = 1 FOR SHARE;
UPDATE w201_heap SET val = val + 5 WHERE id = 1;
COMMIT;
BEGIN;
INSERT INTO w201_heap VALUES (910, 'prepared-commit', 4, ARRAY[4], point(4,4));
PREPARE TRANSACTION 'w201_g1';
COMMIT PREPARED 'w201_g1';
BEGIN;
INSERT INTO w201_heap VALUES (911, 'prepared-rollback', 5, ARRAY[5], point(5,5));
PREPARE TRANSACTION 'w201_g2';
ROLLBACK PREPARED 'w201_g2';
SELECT pg_logical_emit_message(true, 'w201', 'transactional-message');
SELECT pg_logical_emit_message(false, 'w201', 'nontransactional-message');
CREATE TABLE w201_post (id int);
INSERT INTO w201_post SELECT generate_series(1, 50);
CREATE INDEX w201_post_idx ON w201_post(id);
REINDEX INDEX w201_post_idx;
DROP TABLE w201_ts_tbl;
DROP TABLESPACE w201_ts;
DROP DATABASE w201db;
CHECKPOINT;
SELECT pg_switch_wal();
INSERT INTO w201_post VALUES (51);
CHECKPOINT;
SELECT pg_switch_wal();
SQL
"$PG_BIN/pg_ctl" -D "$NW/data" -w stop >> "$EVIDENCE/native/pgctl.log" 2>&1 || true
sleep 1
NWAL="$EVIDENCE/native/wal"
mkdir -p "$NWAL"
cp "$NW/arch"/0* "$NWAL/" 2>/dev/null || true
cp "$NW/data/pg_wal"/0* "$NWAL/" 2>/dev/null || true
N_FIRST=$(find "$NWAL" -maxdepth 1 -name '0???????????????????????' -printf '%f\n' | sort | head -n 1)
N_LAST=$(find "$NWAL" -maxdepth 1 -name '0???????????????????????' -printf '%f\n' | sort | tail -n 1)
[ -n "$N_FIRST" ] && [ -n "$N_LAST" ] || die "native WAL copy produced no segments"
printf 'first=%s last=%s\n' "$N_FIRST" "$N_LAST" > "$EVIDENCE/native/segments_range.txt"
write_meta "$EVIDENCE/native" native
printf 'workload=heap/index_hash/brin/gin/gist/spgist/vacuum/DDL/savepoints/2PC/logical-messages/tablespace/reindex\n' >> "$EVIDENCE/native/meta.env"
printf 'wal_first=%s wal_last=%s\n' "$N_FIRST" "$N_LAST" >> "$EVIDENCE/native/meta.env"
: > "$EVIDENCE/native/probes.tsv"
ALL3="official,candidate,bundled"
run_probe "$EVIDENCE/native" list "$ALL3" listing - -p "$NWAL" "$N_FIRST" "$N_LAST"
run_probe "$EVIDENCE/native" list_limit500 "$ALL3" listing - -p "$NWAL" --limit=500 "$N_FIRST" "$N_LAST"
run_probe "$EVIDENCE/native" limit100 "$ALL3" listing - -p "$NWAL" --limit=100 "$N_FIRST" "$N_LAST"
run_probe "$EVIDENCE/native" rmgr_heap "$ALL3" listing - -p "$NWAL" --rmgr=Heap "$N_FIRST" "$N_LAST"
run_probe "$EVIDENCE/native" rmgr_xact "$ALL3" listing - -p "$NWAL" --rmgr=Transaction "$N_FIRST" "$N_LAST"
run_probe "$EVIDENCE/native" fullpage "$ALL3" listing - -p "$NWAL" --fullpage "$N_FIRST" "$N_LAST"
run_probe "$EVIDENCE/native" bkp "$ALL3" listing - -p "$NWAL" --bkp-details "$N_FIRST" "$N_LAST"
run_probe "$EVIDENCE/native" rel "$ALL3" listing - -p "$NWAL" -R 1663/1/1255 "$N_FIRST" "$N_LAST"
run_probe "$EVIDENCE/native" relblk "$ALL3" listing - -p "$NWAL" -R 1663/1/1255 -B 2 "$N_FIRST" "$N_LAST"
run_probe "$EVIDENCE/native" fork "$ALL3" listing - -p "$NWAL" -F fsm "$N_FIRST" "$N_LAST"
run_probe "$EVIDENCE/native" quiet "$ALL3" aux - -p "$NWAL" --quiet "$N_FIRST" "$N_LAST"
run_probe "$EVIDENCE/native" stats "$ALL3" stats - -p "$NWAL" -z "$N_FIRST" "$N_LAST"
run_probe "$EVIDENCE/native" statsrec "$ALL3" stats_record - -p "$NWAL" --stats=record "$N_FIRST" "$N_LAST"
run_probe "$EVIDENCE/native" start_end "$ALL3" listing - -p "$NWAL" -s 0/01000028 -e 0/01020000 "$N_FIRST" "$N_LAST"
run_probe "$EVIDENCE/native" xid1 "$ALL3" listing - -p "$NWAL" --xid=1 "$N_FIRST" "$N_LAST"

NZ="$WORK/zero-native"
"$PG_BIN/initdb" -D "$NZ" --no-locale --encoding UTF8 -U postgres -A trust --data-checksums \
    > "$EVIDENCE/native/zero_tail_initdb.log" 2>&1 || die "native zero-tail initdb failed"
run_zero_tail "$EVIDENCE/native" "$NZ/pg_wal" 000000010000000000000001

# ===========================================================================
# pgrust/ scenario: W168 pgrust 0.4-beta workload (heap + pgrcolumnar)
# ===========================================================================
info "pgrust scenario: pgrust workload with pgrcolumnar"
PW="$WORK/pgrust"
mkdir -p "$PW/data" "$PW/sock" "$PW/arch" "$PW/logs"
"$PGRUST_BIN/initdb" -D "$PW/data" --no-locale --encoding UTF8 -U postgres -A trust \
    > "$EVIDENCE/pgrust/initdb.log" 2>&1 || die "pgrust initdb failed"
cat >> "$PW/data/postgresql.conf" <<EOF
listen_addresses = ''
port = $((PRIMARY_PORT + 1))
unix_socket_directories = '$PW/sock'
io_method = sync
max_stack_depth = 60000
shared_buffers = 16MB
wal_level = logical
archive_mode = on
archive_command = 'cp %p $PW/arch/%f'
autovacuum = off
max_wal_size = 64MB
pgrust.pgrc_parts_in_wal = 'reference'
pgrust.pgrc_archive_parts = on
pgrust.pgrc_ref_min_bytes = 1
EOF
setsid "$PGRUST_BIN/postgres" -D "$PW/data" >> "$EVIDENCE/pgrust/server.log" 2>&1 &
SRV_PID=$!
ready=0
for _ in $(seq 1 450); do
    if ! kill -0 "$SRV_PID" 2>/dev/null; then break; fi
    if [ "$("$PGRUST_BIN/psql" -X -A -t -w -h "$PW/sock" -p $((PRIMARY_PORT + 1)) -U postgres -d postgres -c 'SELECT 1' 2>/dev/null | tr -d '[:space:]')" = "1" ]; then
        ready=1; break
    fi
    sleep 0.2
done
[ "$ready" = 1 ] || die "pgrust server did not become ready (see $EVIDENCE/pgrust/server.log)"
# shellcheck disable=SC2120
pgrust_psql() {
    "$PGRUST_BIN/psql" -X -q -w -v ON_ERROR_STOP=1 -h "$PW/sock" -p $((PRIMARY_PORT + 1)) -U postgres -d postgres "$@"
}
pgrust_psql > "$EVIDENCE/pgrust/workload.log" 2>&1 <<'SQL' || die "pgrust workload failed"
CREATE TABLE public.heap_w201 (id int primary key, note text, val int);
INSERT INTO public.heap_w201 SELECT g, 'note-' || g, (g * 7) % 101 FROM generate_series(1, 200) g;
UPDATE public.heap_w201 SET note = note || '-upd', val = val + 1 WHERE id % 10 = 0;
DELETE FROM public.heap_w201 WHERE id % 17 = 0;
INSERT INTO public.heap_w201 SELECT g, 'extra-' || g, g FROM generate_series(201, 260) g;
CREATE INDEX heap_w201_val_idx ON public.heap_w201 (val);
CREATE SEQUENCE public.seq_w201;
SELECT nextval('public.seq_w201') FROM generate_series(1, 40);
CREATE TABLE public.alter_w201 (id int);
INSERT INTO public.alter_w201 VALUES (1), (2);
ALTER TABLE public.alter_w201 ADD COLUMN note text DEFAULT 'def';
ALTER TABLE public.alter_w201 ALTER COLUMN id SET NOT NULL;
CREATE TABLE public.trunc_w201 (id int);
INSERT INTO public.trunc_w201 SELECT generate_series(1, 30);
TRUNCATE public.trunc_w201;
CREATE TABLE public.drop_w201 (id int);
DROP TABLE public.drop_w201;
VACUUM (ANALYZE) public.heap_w201;
ANALYZE public.heap_w201;
BEGIN;
INSERT INTO public.heap_w201 VALUES (900, 'savepoint-base', 1);
SAVEPOINT sp1;
INSERT INTO public.heap_w201 VALUES (901, 'savepoint-rollback', 2);
ROLLBACK TO SAVEPOINT sp1;
COMMIT;
BEGIN;
INSERT INTO public.heap_w201 VALUES (902, 'full-rollback', 3);
ROLLBACK;
CHECKPOINT;
SELECT pg_switch_wal();
CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;
CREATE FUNCTION pgrc_flush(regclass) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_flush';
CREATE FUNCTION pgrc_compact(regclass, text) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_compact';
CREATE TABLE public.events_w201 (id bigint, kind text, val double precision) USING pgrcolumnar;
INSERT INTO public.events_w201 SELECT g, 'batch' || (g % 3), (g % 10)::float8 FROM generate_series(1, 300) g;
SELECT pgrc_flush('public.events_w201');
UPDATE public.events_w201 SET kind = 'updated' WHERE id % 50 = 0;
SELECT pgrc_compact('public.events_w201', 'auto');
SELECT pg_switch_wal();
INSERT INTO public.heap_w201 VALUES (903, 'after-columnar', 9);
CHECKPOINT;
SELECT pg_switch_wal();
SQL
"$PGRUST_BIN/psql" -X -A -t -w -h "$PW/sock" -p $((PRIMARY_PORT + 1)) -U postgres -d postgres \
    -c "SELECT pg_walfile_name(pg_current_wal_lsn()), pg_current_wal_lsn()" \
    > "$EVIDENCE/pgrust/current_wal.txt" 2>&1 || true
kill -TERM -- "-$SRV_PID" 2>/dev/null || true
for _ in $(seq 1 300); do
    kill -0 "$SRV_PID" 2>/dev/null || break
    sleep 0.1
done
wait "$SRV_PID" 2>/dev/null || true
SRV_PID=""
sleep 1
PWAL="$EVIDENCE/pgrust/wal"
mkdir -p "$PWAL"
cp "$PW/arch"/0* "$PWAL/" 2>/dev/null || true
cp "$PW/data/pg_wal"/0* "$PWAL/" 2>/dev/null || true
P_FIRST=$(find "$PWAL" -maxdepth 1 -name '0???????????????????????' -printf '%f\n' | sort | head -n 1)
P_LAST=$(find "$PWAL" -maxdepth 1 -name '0???????????????????????' -printf '%f\n' | sort | tail -n 1)
[ -n "$P_FIRST" ] && [ -n "$P_LAST" ] || die "pgrust WAL copy produced no segments"
printf 'first=%s last=%s\n' "$P_FIRST" "$P_LAST" > "$EVIDENCE/pgrust/segments_range.txt"
write_meta "$EVIDENCE/pgrust" pgrust
printf 'workload=heap/index/sequence/DDL/savepoints/vacuum/pgrcolumnar-flush-compact-WALGEN/reference-archive-parts\n' >> "$EVIDENCE/pgrust/meta.env"
printf 'wal_first=%s wal_last=%s\n' "$P_FIRST" "$P_LAST" >> "$EVIDENCE/pgrust/meta.env"
: > "$EVIDENCE/pgrust/probes.tsv"
mkdir -p "$EVIDENCE/pgrust/pgdata"
ln -sfn ../wal "$EVIDENCE/pgrust/pgdata/pg_wal"
PC="candidate,bundled"
run_probe "$EVIDENCE/pgrust" list "$ALL3" listing - -p "$PWAL" "$P_FIRST" "$P_LAST"
run_probe "$EVIDENCE/pgrust" list_limit500 "$ALL3" listing - -p "$PWAL" --limit=500 "$P_FIRST" "$P_LAST"
run_probe "$EVIDENCE/pgrust" limit100 "$ALL3" listing - -p "$PWAL" --limit=100 "$P_FIRST" "$P_LAST"
run_probe "$EVIDENCE/pgrust" rmgr_heap "$ALL3" listing - -p "$PWAL" --rmgr=Heap "$P_FIRST" "$P_LAST"
run_probe "$EVIDENCE/pgrust" rmgr_xact "$ALL3" listing - -p "$PWAL" --rmgr=Transaction "$P_FIRST" "$P_LAST"
run_probe "$EVIDENCE/pgrust" fullpage "$ALL3" listing - -p "$PWAL" --fullpage "$P_FIRST" "$P_LAST"
run_probe "$EVIDENCE/pgrust" bkp "$ALL3" listing - -p "$PWAL" --bkp-details "$P_FIRST" "$P_LAST"
run_probe "$EVIDENCE/pgrust" quiet "$ALL3" aux - -p "$PWAL" --quiet "$P_FIRST" "$P_LAST"
run_probe "$EVIDENCE/pgrust" stats_short "$ALL3" stats - -p "$PWAL" -z "$P_FIRST" "$P_LAST"
run_probe "$EVIDENCE/pgrust" stats_long "$PC" stats stats_short -p "$PWAL" --stats "$P_FIRST" "$P_LAST"
run_probe "$EVIDENCE/pgrust" stats_only "$PC" stats stats_short -p "$PWAL" --stats-only "$P_FIRST" "$P_LAST"
run_probe "$EVIDENCE/pgrust" stats_record "$ALL3" stats_record - -p "$PWAL" --stats=record "$P_FIRST" "$P_LAST"
run_probe "$EVIDENCE/pgrust" path_long "$PC" listing list --path "$PWAL" "$P_FIRST" "$P_LAST"
run_probe "$EVIDENCE/pgrust" dashD "$PC" listing list -D "$EVIDENCE/pgrust/pgdata" "$P_FIRST" "$P_LAST"
run_probe "$EVIDENCE/pgrust" pgdata_long "$PC" listing list --pgdata="$EVIDENCE/pgrust/pgdata" "$P_FIRST" "$P_LAST"

PZ="$WORK/zero-pgrust"
"$PGRUST_BIN/initdb" -D "$PZ" --no-locale --encoding UTF8 -U postgres -A trust \
    > "$EVIDENCE/pgrust/zero_tail_initdb.log" 2>&1 || die "pgrust zero-tail initdb failed"
run_zero_tail "$EVIDENCE/pgrust" "$PZ/pg_wal" 000000010000000000000001

{
    printf 'image=%s\n' "$IMAGE_LABEL"
    printf 'candidate_path=%s\n' "$CANDIDATE"
    printf 'candidate_sha256=%s\n' "$CAND_SHA"
    printf 'bundled_sha256=%s\n' "$BUNDLED_SHA"
    printf 'artifact_path=%s\n' "$PGRUST_BIN_DIR"
    printf 'drill_script_sha256=%s\n' "$DRILL_SHA"
    printf 'user=%s uid=%s\n' "$(id -un 2>/dev/null || echo unknown)" "$(id -u)"
} > "$EVIDENCE/run.env"
info "drill complete: native + pgrust evidence written to $EVIDENCE"
