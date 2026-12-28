#!/usr/bin/env bash
# shellcheck disable=SC2317
# standby_pgchecksums_drill.sh - W200 live drill: real stopped pgrust hot
# standby PGDATA validated by the offline pg_checksums --wal-dir scanner.
#
# Builds a real primary -> physical hot standby topology with the pgrust
# artifact (official PG18 pg_basebackup/pg_verifybackup/psql), drives
# columnar (pgrcolumnar + pgrc_flush) and heap workload (committed,
# rolled-back, and an open transaction), waits for standby replay, then
# stops the standby in three ways and runs the offline read-only scanner on
# the stopped copies:
#   - fast shutdown (SIGTERM): DB_SHUTDOWNED_IN_RECOVERY (or clean shutdown)
#   - immediate shutdown (SIGQUIT): DB_IN_ARCHIVE_RECOVERY, read-only
#     --check accepted with the declared warning; mutating modes refuse
#   - crash kill (SIGKILL): DB_IN_ARCHIVE_RECOVERY, read-only --check
#     accepted with the declared warning
# Every check must be byte-identical before/after (read-only) and exit 0
# with 0 bad checksums/columnar files/WAL generations and WALGEN/CURRENT
# agreement. Negative controls on copies (corrupt heap page, corrupt
# columnar part, corrupt WAL magic, truncated WAL, empty/missing --wal-dir)
# must fail closed.
#
# This is real standby-stop evidence, not synthetic copy/state-patching;
# it remains single-host, small-scale experimental evidence
# (production_supported=false).
set -uo pipefail

SCRIPT_NAME=$(basename "$0")
ARTIFACT_DIR=${STANDBY_PGCHECKSUMS_ARTIFACT_DIR:-}
PG_CHECKSUMS=${STANDBY_PGCHECKSUMS_BIN:-}
PG_BIN=${STANDBY_PGCHECKSUMS_PG_BIN:-/usr/lib/postgresql/18/bin}
EVIDENCE_DIR=${STANDBY_PGCHECKSUMS_EVIDENCE_DIR:-}
WORK_PARENT=${STANDBY_PGCHECKSUMS_WORK_DIR:-${TMPDIR:-/tmp}}
CHECK_ONLY=0
PRIMARY_PORT=${STANDBY_PGCHECKSUMS_PRIMARY_PORT:-55873}
STANDBY_PORT=${STANDBY_PGCHECKSUMS_STANDBY_PORT:-55874}

usage() {
    cat <<EOF
Usage: $SCRIPT_NAME [options]

Options:
  --artifact-dir DIR     pgrust artifact root (initdb, postgres, share/)
                         [env STANDBY_PGCHECKSUMS_ARTIFACT_DIR]
  --pg-checksums PATH    fixed pgrust pg_checksums with --wal-dir support
                         (W194+; default ARTIFACT_DIR/pg_checksums)
                         [env STANDBY_PGCHECKSUMS_BIN]
  --pg-bin DIR           official PG18 tools dir (psql/pg_basebackup/
                         pg_verifybackup/pg_controldata)
                         [env STANDBY_PGCHECKSUMS_PG_BIN, default
                         /usr/lib/postgresql/18/bin]
  --evidence-dir DIR     write logs/copies/summary/report here
                         [env STANDBY_PGCHECKSUMS_EVIDENCE_DIR]
  --work-dir DIR         writable parent for the disposable topology
  --primary-port N       primary port (default $PRIMARY_PORT)
  --standby-port N       standby port (default $STANDBY_PORT)
  --check                preflight only (no files created); exit 0 when
                         the artifact, tools, and fixed pg_checksums are usable
  --help                 show this help

Live prerequisites: Linux, pgrust artifact binaries runnable, official PG18
tools and a writable temp filesystem. No root required. Experimental
single-host evidence (production_supported=false).
EOF
}

die() { printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 1; }
usage_error() { printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 2; }

while [ $# -gt 0 ]; do
    case "$1" in
        --artifact-dir) need=$2; [ $# -ge 2 ] || usage_error "--artifact-dir needs a value"; ARTIFACT_DIR=$need; shift 2 ;;
        --artifact-dir=*) ARTIFACT_DIR=${1#*=}; shift ;;
        --pg-checksums) [ $# -ge 2 ] || usage_error "--pg-checksums needs a value"; PG_CHECKSUMS=$2; shift 2 ;;
        --pg-checksums=*) PG_CHECKSUMS=${1#*=}; shift ;;
        --pg-bin) [ $# -ge 2 ] || usage_error "--pg-bin needs a value"; PG_BIN=$2; shift 2 ;;
        --pg-bin=*) PG_BIN=${1#*=}; shift ;;
        --evidence-dir) [ $# -ge 2 ] || usage_error "--evidence-dir needs a value"; EVIDENCE_DIR=$2; shift 2 ;;
        --evidence-dir=*) EVIDENCE_DIR=${1#*=}; shift ;;
        --work-dir) [ $# -ge 2 ] || usage_error "--work-dir needs a value"; WORK_PARENT=$2; shift 2 ;;
        --work-dir=*) WORK_PARENT=${1#*=}; shift ;;
        --primary-port) [ $# -ge 2 ] || usage_error "--primary-port needs a value"; PRIMARY_PORT=$2; shift 2 ;;
        --primary-port=*) PRIMARY_PORT=${1#*=}; shift ;;
        --standby-port) [ $# -ge 2 ] || usage_error "--standby-port needs a value"; STANDBY_PORT=$2; shift 2 ;;
        --standby-port=*) STANDBY_PORT=${1#*=}; shift ;;
        --check) CHECK_ONLY=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) usage_error "unknown option '$1' (try --help)" ;;
    esac
done

[ -n "$ARTIFACT_DIR" ] || die "--artifact-dir is required (or STANDBY_PGCHECKSUMS_ARTIFACT_DIR)"
[ -d "$ARTIFACT_DIR" ] || die "artifact dir not found: $ARTIFACT_DIR"
ARTIFACT_DIR=$(cd "$ARTIFACT_DIR" && pwd -P)
[ -n "$PG_CHECKSUMS" ] || PG_CHECKSUMS="$ARTIFACT_DIR/pg_checksums"
[ -x "$PG_CHECKSUMS" ] || die "pg_checksums not executable: $PG_CHECKSUMS"
for b in initdb postgres; do
    [ -x "$ARTIFACT_DIR/$b" ] || die "artifact missing executable: $ARTIFACT_DIR/$b"
done
[ -d "$ARTIFACT_DIR/share" ] || die "artifact missing share dir: $ARTIFACT_DIR/share"
for b in psql pg_basebackup pg_verifybackup pg_controldata; do
    [ -x "$PG_BIN/$b" ] || die "official PG18 tool missing: $PG_BIN/$b"
done
PG_CHECKSUMS_HELP=$("$PG_CHECKSUMS" --help 2>&1 || true)
if ! grep -q -- '--wal-dir' <<< "$PG_CHECKSUMS_HELP"; then
    die "$PG_CHECKSUMS --help does not advertise --wal-dir (fixed pg_checksums required)"
fi
PG_CHECKSUMS_SHA256=$(sha256sum "$PG_CHECKSUMS" | awk '{print $1}')
PG_CHECKSUMS_VERSION=$("$PG_CHECKSUMS" --version 2>/dev/null || echo unknown)
PGRUST_VERSION=$("$ARTIFACT_DIR/postgres" --version 2>&1 | head -n 1 || echo unknown)
PG_TOOLS_VERSION=$("$PG_BIN/psql" --version 2>&1 | head -n 1 || echo unknown)

if [ "$CHECK_ONLY" -eq 1 ]; then
    printf '%s: check OK\n' "$SCRIPT_NAME"
    printf '  artifact_dir=%s (%s)\n' "$ARTIFACT_DIR" "$PGRUST_VERSION"
    printf '  pg_checksums=%s (%s sha256=%s)\n' "$PG_CHECKSUMS" "$PG_CHECKSUMS_VERSION" "$PG_CHECKSUMS_SHA256"
    printf '  pg_bin=%s (%s)\n' "$PG_BIN" "$PG_TOOLS_VERSION"
    exit 0
fi

[ -n "$EVIDENCE_DIR" ] || die "--evidence-dir is required for live runs"
mkdir -p "$EVIDENCE_DIR"/{logs,copies} || die "cannot create evidence dir $EVIDENCE_DIR"
EVIDENCE_DIR=$(cd "$EVIDENCE_DIR" && pwd -P)
[ -d "$WORK_PARENT" ] || die "work parent not found: $WORK_PARENT"
WORK=$(mktemp -d "$WORK_PARENT/standby-pgchecksums.XXXXXX") || die "cannot create work dir"
chmod 700 "$WORK"
export PGRUST_PGSHAREDIR="$ARTIFACT_DIR/share"
export PGRUST_TZDIR="$ARTIFACT_DIR/share/timezone"
export RUST_MIN_STACK=33554432
ulimit -s 65520 2>/dev/null || true
HOME="$WORK/nohome"; mkdir -p "$HOME"; export HOME

SRC_PID=""; STBY_PID=""; OPEN_PID=""
CHECKS_PASS=0; CHECKS_FAIL=0; NEG_PASS=0; NEG_FAIL=0
FAILED=""
info() { printf '%s: %s\n' "$SCRIPT_NAME" "$*"; }
okc() { CHECKS_PASS=$((CHECKS_PASS + 1)); printf 'CHECK PASS %s %s\n' "$1" "${2:-}" | tee -a "$EVIDENCE_DIR/steps.log"; }
badc() { CHECKS_FAIL=$((CHECKS_FAIL + 1)); FAILED="$FAILED $1"; printf 'CHECK FAIL %s %s\n' "$1" "${2:-}" | tee -a "$EVIDENCE_DIR/steps.log"; }
okn() { NEG_PASS=$((NEG_PASS + 1)); printf 'NEG PASS %s %s\n' "$1" "${2:-}" | tee -a "$EVIDENCE_DIR/steps.log"; }
badn() { NEG_FAIL=$((NEG_FAIL + 1)); FAILED="$FAILED $1"; printf 'NEG FAIL %s %s\n' "$1" "${2:-}" | tee -a "$EVIDENCE_DIR/steps.log"; }

psql_src() { "$PG_BIN/psql" -X -q -w -v ON_ERROR_STOP=1 -h "$WORK/src-sock" -p "$PRIMARY_PORT" -U postgres "$@"; }
psql_src_at() { "$PG_BIN/psql" -X -A -t -w -v ON_ERROR_STOP=1 -h "$WORK/src-sock" -p "$PRIMARY_PORT" -U postgres "$@"; }
psql_stby_at() { "$PG_BIN/psql" -X -A -t -w -v ON_ERROR_STOP=1 -h "$WORK/stby-sock" -p "$STANDBY_PORT" -U postgres "$@"; }
ctl_state() { od -An -tu4 -j 16 -N4 "$1/global/pg_control" 2>/dev/null | tr -d '[:space:]'; }
tree_hash() { (cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | awk '{print $1}'); }

kill_wait() {
    local pid=$1 sig=$2 i=0
    [ -n "$pid" ] || return 0
    kill "-$sig" "$pid" 2>/dev/null || true
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
    if kill -0 "$pid" 2>/dev/null; then kill -KILL "$pid" 2>/dev/null || true; fi
    wait "$pid" 2>/dev/null || true
}
cleanup() {
    kill_wait "$OPEN_PID" KILL
    kill_wait "$STBY_PID" TERM
    kill_wait "$SRC_PID" TERM
    rm -rf -- "$WORK"
}
trap cleanup EXIT INT TERM

start_standby() {
    "$ARTIFACT_DIR/postgres" -D "$WORK/standby" >>"$EVIDENCE_DIR/logs/standby.log" 2>&1 &
    STBY_PID=$!
    local i=0 v=""
    while [ "$i" -lt 400 ]; do
        if ! kill -0 "$STBY_PID" 2>/dev/null; then
            die "standby exited during start (see $EVIDENCE_DIR/logs/standby.log)"
        fi
        v=$(psql_stby_at -d postgres -c 'SELECT pg_is_in_recovery()' 2>/dev/null | tr -d '[:space:]' || true)
        [ "$v" = "t" ] && break
        sleep 0.1; i=$((i + 1))
    done
    [ "$v" = "t" ] || die "standby did not enter hot standby"
}
stop_standby() {
    local sig=$1
    kill "-$sig" "$STBY_PID" 2>/dev/null || true
    local i=0
    while kill -0 "$STBY_PID" 2>/dev/null && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
    if kill -0 "$STBY_PID" 2>/dev/null; then kill -KILL "$STBY_PID" 2>/dev/null || true; fi
    wait "$STBY_PID" 2>/dev/null || true
    STBY_PID=""
}

run_check() { # name copy [extra args...]
    local name=$1 copy=$2; shift 2
    local rc=0
    set +e
    "$PG_CHECKSUMS" --check "$@" -D "$copy" >"$EVIDENCE_DIR/$name.out" 2>"$EVIDENCE_DIR/$name.err"
    rc=$?
    set -e
    printf '%s\n' "$rc" > "$EVIDENCE_DIR/$name.rc"
    return "$rc"
}

assert_check_pass() { # name copy extra...
    local name=$1 copy=$2; shift 2
    local before after rc=0
    before=$(tree_hash "$copy")
    run_check "$name" "$copy" "$@" || rc=$?
    after=$(tree_hash "$copy")
    local problems=""
    [ "$rc" -eq 0 ] || problems="$problems rc=$rc"
    grep -q 'Bad checksums:  0' "$EVIDENCE_DIR/$name.out" || problems="$problems bad-checksum-summary"
    grep -q 'Bad columnar files: 0' "$EVIDENCE_DIR/$name.out" || problems="$problems bad-columnar-summary"
    if grep -q 'Columnar WAL generations bound:' "$EVIDENCE_DIR/$name.out"; then
        grep -q 'Bad columnar WAL generations: 0' "$EVIDENCE_DIR/$name.out" || problems="$problems bad-walgen-summary"
    fi
    [ "$before" = "$after" ] || problems="$problems modified-pgdata"
    if [ -z "$problems" ]; then
        okc "$name" "rc=0 read-only(same hash)"
    else
        badc "$name" "$problems"
    fi
}

assert_check_neg() { # name copy expect-substr extra...
    local name=$1 copy=$2 want=$3; shift 3
    local rc=0
    set +e
    "$PG_CHECKSUMS" --check "$@" -D "$copy" >"$EVIDENCE_DIR/$name.out" 2>"$EVIDENCE_DIR/$name.err"
    rc=$?
    set -e
    printf '%s\n' "$rc" > "$EVIDENCE_DIR/$name.rc"
    if [ "$rc" -ne 0 ] && grep -qF -- "$want" "$EVIDENCE_DIR/$name.err" "$EVIDENCE_DIR/$name.out"; then
        okn "$name" "rc=$rc match='$want'"
    else
        badn "$name" "rc=$rc missing='$want' (see $name.err)"
    fi
}

# ---- 1. primary + basebackup + standby -------------------------------------
info "starting primary on $PRIMARY_PORT (artifact $ARTIFACT_DIR)"
"$ARTIFACT_DIR/initdb" -D "$WORK/data" --no-locale --encoding UTF8 -U postgres -A trust >"$EVIDENCE_DIR/logs/initdb.log" 2>&1 \
    || die "initdb failed"
mkdir -p "$WORK/src-sock" "$WORK/stby-sock"
"$ARTIFACT_DIR/postgres" -D "$WORK/data" -k "$WORK/src-sock" -p "$PRIMARY_PORT" \
    -c "listen_addresses=127.0.0.1" -c "io_method=sync" -c "max_stack_depth=60000" \
    -c "shared_buffers=16MB" -c "wal_level=replica" -c "max_wal_senders=10" \
    -c "max_replication_slots=10" -c "hot_standby=on" -c "wal_keep_size=128MB" \
    >"$EVIDENCE_DIR/logs/primary.log" 2>&1 &
SRC_PID=$!
v=""; i=0
while [ "$i" -lt 400 ]; do
    if ! kill -0 "$SRC_PID" 2>/dev/null; then die "primary exited (see $EVIDENCE_DIR/logs/primary.log)"; fi
    v=$(psql_src_at -d postgres -c 'SELECT 1' 2>/dev/null | tr -d '[:space:]' || true)
    [ "$v" = "1" ] && break
    sleep 0.1; i=$((i + 1))
done
[ "$v" = "1" ] || die "primary not ready"
okc "primary-ready" "pid=$SRC_PID"

psql_src -d postgres -c "CREATE DATABASE d;" >/dev/null
psql_src -d d -c "CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;" >/dev/null
psql_src -d d -c "CREATE FUNCTION pgrc_flush(regclass) RETURNS integer LANGUAGE internal STRICT VOLATILE AS 'pgrc_flush';" >/dev/null
psql_src -d d -c "CREATE TABLE t (id bigint, v text) USING pgrcolumnar;" >/dev/null
psql_src -d d -c "INSERT INTO t VALUES (1,'base1'),(2,'base2'); SELECT pgrc_flush('t');" >/dev/null
psql_src -d d -c "CREATE TABLE h (id bigint primary key, note text); INSERT INTO h VALUES (1,'committed');" >/dev/null
psql_src -d postgres -c "CHECKPOINT;" >/dev/null

"$PG_BIN/pg_basebackup" -h 127.0.0.1 -p "$PRIMARY_PORT" -U postgres -D "$WORK/standby" \
    -X stream -c fast >"$EVIDENCE_DIR/logs/basebackup.log" 2>&1 || die "pg_basebackup failed"
"$PG_BIN/pg_verifybackup" "$WORK/standby" >"$EVIDENCE_DIR/logs/verifybackup.log" 2>&1 || die "pg_verifybackup failed"
chmod 0700 "$WORK/standby"
: > "$WORK/standby/standby.signal"
cat >> "$WORK/standby/postgresql.conf" <<EOF
port = $STANDBY_PORT
listen_addresses = '127.0.0.1'
unix_socket_directories = '$WORK/stby-sock'
primary_conninfo = 'host=127.0.0.1 port=$PRIMARY_PORT user=postgres application_name=w200_standby connect_timeout=10'
hot_standby = on
wal_keep_size = 128MB
io_method = sync
max_stack_depth = 60000
EOF
start_standby
okc "standby-ready" "in_recovery=t state=$(ctl_state "$WORK/standby")"

# ---- 2. workload -----------------------------------------------------------
# Committed columnar flush + heap commit.
psql_src -d d -c "INSERT INTO h VALUES (2,'committed-2');" >/dev/null
CID=$(psql_src_at -d d -c "BEGIN; INSERT INTO t VALUES (3,'committed-flush'); SELECT txid_current(); SELECT pgrc_flush('t'); COMMIT;" | tr '\n' ' ')
# Rolled-back columnar flush + heap rollback.
RBID=$(psql_src_at -d d -c "BEGIN; INSERT INTO t VALUES (4,'rolled-back-flush'); SELECT txid_current(); SELECT pgrc_flush('t'); ROLLBACK;" | tr '\n' ' ')
psql_src -d d -c "BEGIN; INSERT INTO h VALUES (3,'rolled-back-heap'); ROLLBACK;" >/dev/null
# Open transaction with an uncommitted heap row held across the standby stops.
cat > "$WORK/open.sql" <<'SQL'
BEGIN;
INSERT INTO h VALUES (4,'open-uncommitted');
SELECT pg_sleep(300);
ROLLBACK;
SQL
"$PG_BIN/psql" -X -q -w -v ON_ERROR_STOP=1 -h "$WORK/src-sock" -p "$PRIMARY_PORT" -U postgres -d d -f "$WORK/open.sql" \
    >"$EVIDENCE_DIR/logs/open-client.log" 2>&1 &
OPEN_PID=$!
sleep 1
psql_src -d postgres -c "SELECT pg_switch_wal();" >/dev/null
psql_src -d postgres -c "CHECKPOINT;" >/dev/null
TARGET_LSN=$(psql_src_at -d postgres -c "SELECT pg_current_wal_lsn();" | tr -d '[:space:]')
caught=""
i=0
while [ "$i" -lt 600 ]; do
    caught=$(psql_stby_at -d postgres -c "SELECT pg_last_wal_replay_lsn() >= '$TARGET_LSN'::pg_lsn" 2>/dev/null | tr -d '[:space:]' || true)
    [ "$caught" = "t" ] && break
    sleep 0.1; i=$((i + 1))
done
[ "$caught" = "t" ] || die "standby did not catch up to $TARGET_LSN"
primary_h=$(psql_src_at -d d -c "SELECT string_agg(id||':'||note, ',' ORDER BY id) FROM h;" | tr -d '[:space:]')
standby_h=$(psql_stby_at -d d -c "SELECT string_agg(id||':'||note, ',' ORDER BY id) FROM h;" | tr -d '[:space:]')
primary_t=$(psql_src_at -d d -c "SELECT string_agg(id||':'||v, ',' ORDER BY id) FROM t;" | tr -d '[:space:]')
standby_t=$(psql_stby_at -d d -c "SELECT string_agg(id||':'||v, ',' ORDER BY id) FROM t;" | tr -d '[:space:]')
if [ "$primary_h" = "1:committed,2:committed-2" ] && [ "$standby_h" = "$primary_h" ] \
   && [ "$primary_t" = "1:base1,2:base2,3:committed-flush" ] && [ "$standby_t" = "$primary_t" ]; then
    okc "replay-rows" "heap=[$standby_h] columnar=[$standby_t]"
else
    badc "replay-rows" "primary_h=[$primary_h] standby_h=[$standby_h] primary_t=[$primary_t] standby_t=[$standby_t]"
fi
TDIR=$(psql_src_at -d d -c "SELECT pg_relation_filepath('t');" | tr -d '[:space:]')
TDIR="$WORK/data/$(dirname "$TDIR")/pgrc_${TDIR##*/}"
HREL=$(psql_src_at -d d -c "SELECT pg_relation_filepath('h');" | tr -d '[:space:]')
printf 'artifact_dir=%s pg_checksums_sha256=%s pg_checksums_version=%s\n' \
    "$ARTIFACT_DIR" "$PG_CHECKSUMS_SHA256" "$PG_CHECKSUMS_VERSION" > "$EVIDENCE_DIR/env.txt"
{
    printf 'primary_port=%s standby_port=%s target_lsn=%s\n' "$PRIMARY_PORT" "$STANDBY_PORT" "$TARGET_LSN"
    printf 'committed_flush_tx=[%s] rollback_flush_tx=[%s]\n' "$CID" "$RBID"
    printf 'primary_h=[%s] standby_h=[%s]\n' "$primary_h" "$standby_h"
    printf 'primary_t=[%s] standby_t=[%s]\n' "$primary_t" "$standby_t"
    printf 'primary_control_state=%s standby_running_state=%s\n' "$(ctl_state "$WORK/data")" "$(ctl_state "$WORK/standby")"
    printf 'primary_WALGEN=[%s] primary_CURRENT=%s\n' "$(tr '\n' '|' < "$TDIR/WALGEN" 2>/dev/null)" "$(od -An -tu8 -N8 "$TDIR/CURRENT" 2>/dev/null | tr -d '[:space:]')"
    SREL=$(cd "$WORK/standby" && find base -type d -name "pgrc_*" | head -n 1)
    if [ -n "$SREL" ]; then
        printf 'standby_WALGEN=[%s] standby_CURRENT=%s\n' "$(tr '\n' '|' < "$WORK/standby/$SREL/WALGEN" 2>/dev/null)" "$(od -An -tu8 -N8 "$WORK/standby/$SREL/CURRENT" 2>/dev/null | tr -d '[:space:]')"
    fi
} > "$EVIDENCE_DIR/topology.txt"

# ---- 3. fast shutdown (SIGTERM) -------------------------------------------
stop_standby TERM
FAST_STATE=$(ctl_state "$WORK/standby")
cp -a "$WORK/standby" "$EVIDENCE_DIR/copies/standby-fast"
"$PG_BIN/pg_controldata" -D "$EVIDENCE_DIR/copies/standby-fast" > "$EVIDENCE_DIR/logs/controldata-fast.txt" 2>&1 || true
printf 'fast_state=%s\n' "$FAST_STATE" >> "$EVIDENCE_DIR/topology.txt"
assert_check_pass "fast-wal" "$EVIDENCE_DIR/copies/standby-fast" --wal-dir "$EVIDENCE_DIR/copies/standby-fast/pg_wal"
assert_check_pass "fast-plain" "$EVIDENCE_DIR/copies/standby-fast"
FAST_WARN=$(wc -l < "$EVIDENCE_DIR/fast-wal.err")

# ---- 4. immediate shutdown (SIGQUIT) --------------------------------------
start_standby
stop_standby QUIT
IMM_STATE=$(ctl_state "$WORK/standby")
cp -a "$WORK/standby" "$EVIDENCE_DIR/copies/standby-immediate"
"$PG_BIN/pg_controldata" -D "$EVIDENCE_DIR/copies/standby-immediate" > "$EVIDENCE_DIR/logs/controldata-immediate.txt" 2>&1 || true
printf 'immediate_state=%s\n' "$IMM_STATE" >> "$EVIDENCE_DIR/topology.txt"
assert_check_pass "immediate-wal" "$EVIDENCE_DIR/copies/standby-immediate" --wal-dir "$EVIDENCE_DIR/copies/standby-immediate/pg_wal"
if grep -q 'cluster is in archive recovery state' "$EVIDENCE_DIR/immediate-wal.err"; then
    okc "immediate-archive-recovery-warning" "state=$IMM_STATE"
else
    badc "immediate-archive-recovery-warning" "missing warning (state=$IMM_STATE)"
fi
assert_check_pass "immediate-plain" "$EVIDENCE_DIR/copies/standby-immediate"
bhash=$(tree_hash "$EVIDENCE_DIR/copies/standby-immediate")
set +e
"$PG_CHECKSUMS" --enable -D "$EVIDENCE_DIR/copies/standby-immediate" >"$EVIDENCE_DIR/immediate-enable.out" 2>"$EVIDENCE_DIR/immediate-enable.err"
enable_rc=$?
set -e
printf '%s\n' "$enable_rc" > "$EVIDENCE_DIR/immediate-enable.rc"
ahash=$(tree_hash "$EVIDENCE_DIR/copies/standby-immediate")
if [ "$enable_rc" -ne 0 ] && grep -q 'cluster must be shut down' "$EVIDENCE_DIR/immediate-enable.err" \
   && [ "$bhash" = "$ahash" ]; then
    okn "immediate-mutating-refused" "rc=$enable_rc message='cluster must be shut down' byte-identical"
else
    badn "immediate-mutating-refused" "rc=$enable_rc hash_equal=$([ "$bhash" = "$ahash" ] && echo yes || echo no)"
fi

# ---- 5. crash kill (SIGKILL) ----------------------------------------------
start_standby
kill -KILL "$STBY_PID" 2>/dev/null || true
wait "$STBY_PID" 2>/dev/null || true
STBY_PID=""
sleep 0.2
KILL_STATE=$(ctl_state "$WORK/standby")
cp -a "$WORK/standby" "$EVIDENCE_DIR/copies/standby-killed"
"$PG_BIN/pg_controldata" -D "$EVIDENCE_DIR/copies/standby-killed" > "$EVIDENCE_DIR/logs/controldata-killed.txt" 2>&1 || true
printf 'killed_state=%s\n' "$KILL_STATE" >> "$EVIDENCE_DIR/topology.txt"
assert_check_pass "killed-wal" "$EVIDENCE_DIR/copies/standby-killed" --wal-dir "$EVIDENCE_DIR/copies/standby-killed/pg_wal"
if grep -q 'cluster is in archive recovery state' "$EVIDENCE_DIR/killed-wal.err"; then
    okc "killed-archive-recovery-warning" "state=$KILL_STATE"
else
    badc "killed-archive-recovery-warning" "missing warning (state=$KILL_STATE)"
fi
assert_check_pass "killed-plain" "$EVIDENCE_DIR/copies/standby-killed"

# ---- 6. negative controls on copies ---------------------------------------
NEGW="$WORK/neg"
mkdir -p "$NEGW"
flip_byte() { # file offset
    perl -e 'my ($p, $o) = @ARGV; open my $f, "+<:raw", $p or die "$p: $!"; seek($f, $o, 0) or die "seek $o"; read($f, my $b, 1) == 1 or die "short read at $o"; seek($f, $o, 0) or die "seek $o"; print $f chr(ord($b) ^ 0x55); close $f;' "$1" "$2"
}
cp -a "$EVIDENCE_DIR/copies/standby-fast" "$NEGW/neg-heap"
flip_byte "$NEGW/neg-heap/$HREL" 4096
assert_check_neg "neg-corrupt-heap-page" "$NEGW/neg-heap" "checksum" --wal-dir "$NEGW/neg-heap/pg_wal"

cp -a "$EVIDENCE_DIR/copies/standby-fast" "$NEGW/neg-columnar"
PART=$(find "$NEGW/neg-columnar" -type f -name 'part-*.pgrc' | head -n 1)
if [ -n "$PART" ]; then
    flip_byte "$PART" 200
    assert_check_neg "neg-corrupt-columnar-part" "$NEGW/neg-columnar" "columnar" --wal-dir "$NEGW/neg-columnar/pg_wal"
else
    badn "neg-corrupt-columnar-part" "no part-*.pgrc found in standby copy"
fi

cp -a "$EVIDENCE_DIR/copies/standby-fast" "$NEGW/neg-wal-magic"
SEG=""
for f in "$NEGW"/neg-wal-magic/pg_wal/*; do
    n=${f##*/}
    case "$n" in
        [0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F]) ;;
        *) continue ;;
    esac
    if [ -n "$(dd if="$NEGW/neg-wal-magic/pg_wal/$n" bs=4096 count=1 2>/dev/null | od -An -v -tu1 | tr -d ' 0\n')" ]; then
        SEG=$n; break
    fi
done
if [ -n "$SEG" ]; then
    flip_byte "$NEGW/neg-wal-magic/pg_wal/$SEG" 0
    assert_check_neg "neg-corrupt-wal-magic" "$NEGW/neg-wal-magic" "invalid WAL page magic" --wal-dir "$NEGW/neg-wal-magic/pg_wal"
else
    badn "neg-corrupt-wal-magic" "no initialized WAL segment found in standby pg_wal"
fi

cp -a "$EVIDENCE_DIR/copies/standby-fast" "$NEGW/neg-wal-trunc"
SEG_LAST=""
for f in "$NEGW"/neg-wal-trunc/pg_wal/*; do
    n=${f##*/}
    case "$n" in
        [0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F]) ;;
        *) continue ;;
    esac
    if [ -n "$(dd if="$NEGW/neg-wal-trunc/pg_wal/$n" bs=4096 count=1 2>/dev/null | od -An -v -tu1 | tr -d ' 0\n')" ]; then
        SEG_LAST=$n
    fi
done
if [ -n "$SEG_LAST" ]; then
    truncate -s 100000 "$NEGW/neg-wal-trunc/pg_wal/$SEG_LAST"
    rc=0
    set +e
    "$PG_CHECKSUMS" --check --wal-dir "$NEGW/neg-wal-trunc/pg_wal" -D "$NEGW/neg-wal-trunc" >"$EVIDENCE_DIR/neg-corrupt-wal-truncated.out" 2>"$EVIDENCE_DIR/neg-corrupt-wal-truncated.err"
    rc=$?
    set -e
    printf '%s\n' "$rc" > "$EVIDENCE_DIR/neg-corrupt-wal-truncated.rc"
    if [ "$rc" -ne 0 ]; then
        okn "neg-truncated-wal" "rc=$rc segment=$SEG_LAST"
    else
        badn "neg-truncated-wal" "rc=0 unexpectedly"
    fi
else
    badn "neg-truncated-wal" "no initialized WAL segment found"
fi

cp -a "$EVIDENCE_DIR/copies/standby-fast" "$NEGW/neg-missing-wal"
mkdir -p "$NEGW/empty-wal"
assert_check_neg "neg-empty-waldir" "$NEGW/neg-missing-wal" "could not find any WAL segment file" --wal-dir "$NEGW/empty-wal"
assert_check_neg "neg-missing-waldir-path" "$NEGW/neg-missing-wal" "could not open directory" --wal-dir "$NEGW/no-such-dir"

# ---- 7. summary/report ----------------------------------------------------
STATUS=PASS
[ "$CHECKS_FAIL" -eq 0 ] && [ "$NEG_FAIL" -eq 0 ] || STATUS=FAIL
{
    printf 'status=%s\n' "$STATUS"
    printf 'checks_pass=%s checks_fail=%s neg_pass=%s neg_fail=%s\n' "$CHECKS_PASS" "$CHECKS_FAIL" "$NEG_PASS" "$NEG_FAIL"
    printf 'failed=%s\n' "$FAILED"
    printf 'fast_state=%s immediate_state=%s killed_state=%s\n' "$FAST_STATE" "$IMM_STATE" "$KILL_STATE"
    printf 'fast_check_stderr_lines=%s\n' "$FAST_WARN"
    printf 'production_supported=false experimental=true real_hot_standby=true\n'
} > "$EVIDENCE_DIR/summary.txt"
{
    printf '{\n'
    printf '  "drill": "standby_pgchecksums",\n'
    printf '  "status": "%s",\n' "$STATUS"
    printf '  "production_supported": false,\n'
    printf '  "experimental": true,\n'
    printf '  "real_hot_standby": true,\n'
    printf '  "synthetic_state_patch": false,\n'
    printf '  "checks": {"pass": %d, "fail": %d},\n' "$CHECKS_PASS" "$CHECKS_FAIL"
    printf '  "negatives": {"pass": %d, "fail": %d},\n' "$NEG_PASS" "$NEG_FAIL"
    printf '  "control_states": {"fast": %s, "immediate": %s, "killed": %s},\n' "${FAST_STATE:-0}" "${IMM_STATE:-0}" "${KILL_STATE:-0}"
    printf '  "pg_checksums_sha256": "%s",\n' "$PG_CHECKSUMS_SHA256"
    printf '  "target_lsn": "%s",\n' "$TARGET_LSN"
    printf '  "scope": "single-host experimental: real pgrust primary->physical hot standby via official PG18 pg_basebackup; stopped standby copies (fast/immediate/crash) checked read-only with offline pg_checksums --wal-dir; DB_IN_ARCHIVE_RECOVERY accepted only for read-only --check with warning, mutating modes refuse"\n'
    printf '}\n'
} > "$EVIDENCE_DIR/report.json"
cat "$EVIDENCE_DIR/summary.txt"
info "result: $STATUS checks=$CHECKS_PASS/$CHECKS_FAIL negatives=$NEG_PASS/$NEG_FAIL"
[ "$STATUS" = "PASS" ]
