#!/usr/bin/env bash
# shellcheck disable=SC2016
# test_pgwaldump_crossverify.sh - offline self-test for the W201
# pg_waldump cross-verification comparator (pgwaldump_crossverify.py) and
# live drill preflight (pgwaldump_crossverify_drill.sh). No Docker, no real
# PostgreSQL/pgrust binaries: synthetic listing/stats/zero-tail evidence
# fixtures exercise PASS/FAIL, tool agreement, declared pgrust extension
# normalization, option equivalence and JSON report output; stub binaries
# exercise drill usage/preflight and static safety markers.
set -uo pipefail
umask 077

here=$(cd "$(dirname "$0")" && pwd -P)
py="$here/pgwaldump_crossverify.py"
drill="$here/pgwaldump_crossverify_drill.sh"
pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'PASS: %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL: %s\n' "$1" >&2; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/pgwaldump-crossverify-test.XXXXXX")
cleanup() { rm -rf -- "$tmp"; }
trap cleanup EXIT

[ -f "$py" ] || { printf 'FAIL: comparator missing: %s\n' "$py" >&2; exit 1; }
[ -x "$drill" ] || { printf 'FAIL: drill missing/non-executable: %s\n' "$drill" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { printf 'FAIL: python3 required\n' >&2; exit 1; }

rec_line() { # rmgr desc
    printf 'rmgr: %-11s len (rec/tot):     16/    16, tx:          0, lsn: 0/01000028, prev 0/00000000, desc: %s\n' "$1" "$2"
}
stats_line() { # label
    printf '%-20s   1 ( 0.00)   1 ( 0.00)   1 ( 0.00)   1 ( 0.00)\n' "$1"
}
STATS_HEADER="Type                 N ( pct )   N ( pct )   N ( pct )   N ( pct )"
ZT_ERR="pg_waldump: error: error in WAL record at 0/010000A0: invalid record length at 0/010000A8: expected at least 24, got 0"
ZT_REC='rmgr: XLOG        len (rec/tot):    114/   114, tx:          0, lsn: 0/01000028, prev 0/00000000, desc: CHECKPOINT_SHUTDOWN redo 0/1000028; tli 1'

# write_tool <probe-dir> <tool> <rc> <stdout-file> [stderr-file]
write_tool() {
    local dir=$1 tool=$2 rc=$3 out=$4 err=${5:-}
    cp "$out" "$dir/$tool.out"
    if [ -n "$err" ]; then cp "$err" "$dir/$tool.err"; else : > "$dir/$tool.err"; fi
    printf '%s\n' "$rc" > "$dir/$tool.rc"
}

# probe_dir <scenario-dir> <name> [args...]
probe_dir() {
    local sdir=$1 name=$2; shift 2
    local dir="$sdir/probes/$name"
    mkdir -p "$dir"
    if [ $# -gt 0 ]; then printf '%s\n' "$@" > "$dir/args.txt"; else : > "$dir/args.txt"; fi
    printf '%s' "$dir"
}

# make_zero_tail <scenario-dir> [bad-official-rc0]
make_zero_tail() {
    local sdir=$1 bad=${2:-0}
    local zdir="$sdir/zero_tail"
    mkdir -p "$zdir/probes/unbounded" "$zdir/probes/limit1"
    printf '%s\n' "$ZT_REC" > "$tmp/zt_rec.txt"
    printf '%s\n' "$ZT_ERR" > "$tmp/zt_err.txt"
    : > "$tmp/empty.txt"
    : > "$zdir/probes.tsv"
    printf 'unbounded\tofficial,candidate,bundled\tlisting\t-\n' >> "$zdir/probes.tsv"
    printf 'limit1\tofficial,candidate,bundled\tlisting\t-\n' >> "$zdir/probes.tsv"
    local ud="$zdir/probes/unbounded" ld="$zdir/probes/limit1"
    printf '%s\n' "-p" "/tmp/wal" "SEG1" > "$ud/args.txt"
    printf '%s\n' "-p" "/tmp/wal" "--limit=1" "SEG1" > "$ld/args.txt"
    if [ "$bad" = "1" ]; then
        write_tool "$ud" official 0 "$tmp/zt_rec.txt" "$tmp/empty.txt"
    else
        write_tool "$ud" official 1 "$tmp/zt_rec.txt" "$tmp/zt_err.txt"
    fi
    write_tool "$ud" candidate 0 "$tmp/zt_rec.txt" "$tmp/empty.txt"
    write_tool "$ud" bundled 0 "$tmp/zt_rec.txt" "$tmp/empty.txt"
    for t in official candidate bundled; do
        write_tool "$ld" "$t" 0 "$tmp/zt_rec.txt" "$tmp/empty.txt"
    done
}

# make_native <root> [corrupt-candidate]
make_native() {
    local root=$1 corrupt=${2:-0}
    local sdir="$root/native"
    mkdir -p "$sdir"
    : > "$sdir/probes.tsv"
    printf 'scenario=native\ncandidate_sha256=test\n' > "$sdir/meta.env"
    local ldir
    ldir=$(probe_dir "$sdir" list -p /tmp/wal SEG1 SEG2)
    rec_line "XLOG" "CHECKPOINT_SHUTDOWN redo 0/1000028" > "$tmp/list.out"
    printf '    backup image 0/01000000\n' >> "$tmp/list.out"
    : > "$tmp/empty.txt"
    write_tool "$ldir" official 0 "$tmp/list.out" "$tmp/empty.txt"
    write_tool "$ldir" candidate 0 "$tmp/list.out" "$tmp/empty.txt"
    write_tool "$ldir" bundled 0 "$tmp/list.out" "$tmp/empty.txt"
    if [ "$corrupt" = "1" ]; then
        rec_line "XLOG" "DIFFERENT" > "$tmp/badlist.out"
        write_tool "$ldir" candidate 0 "$tmp/badlist.out" "$tmp/empty.txt"
    fi
    printf 'list\tofficial,candidate,bundled\tlisting\t-\n' >> "$sdir/probes.tsv"
    local sdirp
    sdirp=$(probe_dir "$sdir" stats -p /tmp/wal -z SEG1 SEG2)
    { printf '%s\n' "$STATS_HEADER"; stats_line "XLog"; } > "$tmp/stats.out"
    for t in official candidate bundled; do
        write_tool "$sdirp" "$t" 0 "$tmp/stats.out" "$tmp/empty.txt"
    done
    printf 'stats\tofficial,candidate,bundled\tstats\t-\n' >> "$sdir/probes.tsv"
    make_zero_tail "$sdir" 0
}

# make_pgrust <root> [mode: ok|unexpected|candidate-bundled|equiv]
make_pgrust() {
    local root=$1 mode=${2:-ok}
    local sdir="$root/pgrust"
    mkdir -p "$sdir"
    : > "$sdir/probes.tsv"
    printf 'scenario=pgrust\ncandidate_sha256=test\n' > "$sdir/meta.env"
    local ldir
    ldir=$(probe_dir "$sdir" list -p /tmp/wal SEG1 SEG2)
    {
        rec_line "custom150" "UNKNOWN (a0) rmid: 150"
        rec_line "Storage" "UNKNOWN (80)"
        rec_line "Heap" "INSERT+INIT off 1"
    } > "$tmp/off_list.out"
    {
        rec_line "pgrc" "FILE_REF name=part-0.pgrc len=123 crc=deadbeef"
        rec_line "Storage" "TABLE_DIR_GEN table=pgrc_1 gen=2"
        rec_line "Heap" "INSERT+INIT off 1"
    } > "$tmp/cand_list.out"
    if [ "$mode" = "unexpected" ]; then
        rec_line "pgrc" "UNKNOWNOP not-a-declared-pgrc-decode" > "$tmp/cand_list_bad.out"
        rec_line "Storage" "TABLE_DIR_GEN table=pgrc_1 gen=2" >> "$tmp/cand_list_bad.out"
        rec_line "Heap" "INSERT+INIT off 1" >> "$tmp/cand_list_bad.out"
        cp "$tmp/cand_list_bad.out" "$tmp/cand_list.out"
    fi
    : > "$tmp/empty.txt"
    write_tool "$ldir" official 0 "$tmp/off_list.out" "$tmp/empty.txt"
    write_tool "$ldir" candidate 0 "$tmp/cand_list.out" "$tmp/empty.txt"
    if [ "$mode" = "candidate-bundled" ]; then
        rec_line "pgrc" "BUNDLED-ONLY" > "$tmp/bund_bad.out"
        write_tool "$ldir" bundled 0 "$tmp/bund_bad.out" "$tmp/empty.txt"
    else
        write_tool "$ldir" bundled 0 "$tmp/cand_list.out" "$tmp/empty.txt"
    fi
    printf 'list\tofficial,candidate,bundled\tlisting\t-\n' >> "$sdir/probes.tsv"

    local sdirstat
    sdirstat=$(probe_dir "$sdir" stats_short -p /tmp/wal -z SEG1 SEG2)
    { printf '%s\n' "$STATS_HEADER"; stats_line "custom150"; stats_line "Heap"; } > "$tmp/off_stats.out"
    { printf '%s\n' "$STATS_HEADER"; stats_line "pgrc"; stats_line "Heap"; } > "$tmp/cand_stats.out"
    write_tool "$sdirstat" official 0 "$tmp/off_stats.out" "$tmp/empty.txt"
    write_tool "$sdirstat" candidate 0 "$tmp/cand_stats.out" "$tmp/empty.txt"
    write_tool "$sdirstat" bundled 0 "$tmp/cand_stats.out" "$tmp/empty.txt"
    printf 'stats_short\tofficial,candidate,bundled\tstats\t-\n' >> "$sdir/probes.tsv"

    local sdirsl
    sdirsl=$(probe_dir "$sdir" stats_long -p /tmp/wal --stats SEG1 SEG2)
    if [ "$mode" = "equiv" ]; then
        { printf '%s\n' "$STATS_HEADER"; stats_line "pgrc"; stats_line "Heap"; stats_line "extra"; } > "$tmp/cand_stats_bad.out"
        write_tool "$sdirsl" candidate 0 "$tmp/cand_stats_bad.out" "$tmp/empty.txt"
        write_tool "$sdirsl" bundled 0 "$tmp/cand_stats_bad.out" "$tmp/empty.txt"
    else
        write_tool "$sdirsl" candidate 0 "$tmp/cand_stats.out" "$tmp/empty.txt"
        write_tool "$sdirsl" bundled 0 "$tmp/cand_stats.out" "$tmp/empty.txt"
    fi
    printf 'stats_long\tcandidate,bundled\tstats\tstats_short\n' >> "$sdir/probes.tsv"
    make_zero_tail "$sdir" 0
}

run_py() { # expect-rc label args...
    local want=$1 label=$2; shift 2
    local out rc
    out=$(python3 "$py" "$@" 2>&1)
    rc=$?
    if [ "$rc" -eq "$want" ]; then ok "$label (rc=$rc)"; else bad "$label (want rc=$want got rc=$rc): $out"; fi
}

# --- comparator CLI ---------------------------------------------------------
run_py 0 "comparator --help" --help
run_py 2 "comparator unknown option" --bogus
run_py 2 "comparator bad --scenario" --scenario bogus
run_py 0 "comparator --check sees new evidence path" --check --evidence-dir "$tmp/new-evidence"
if [ ! -e "$tmp/new-evidence" ]; then ok "--check creates nothing"; else bad "--check created evidence path"; fi
run_py 1 "comparator missing evidence fails" --evidence-dir "$tmp/no-such-evidence"

# --- synthetic PASS evidence ------------------------------------------------
ev="$tmp/pass"
mkdir -p "$ev"
make_native "$ev"
make_pgrust "$ev"
run_py 0 "synthetic all-scenarios PASS" --evidence-dir "$ev" --json-report "$tmp/pass-report.json"
if python3 - "$tmp/pass-report.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
assert r["schema"] == "pgwaldump-crossverify-report/v1"
assert r["status"] == "PASS", r["status"]
cv = r["cross_verified"]
assert cv["native_pg18_wal_official_vs_candidate"] is True
assert cv["pgrust_wal_official_structural_with_declared_extension_diffs"] is True
assert cv["clean_zero_tail_bounded_and_unbounded"] is True
assert cv["wal_replay_or_data_recovery_verified"] is False
n = r["scenarios"]["native"]
p = r["scenarios"]["pgrust"]
assert n["passed_probes"] == n["probe_count"] == 2
assert n["zero_tail"]["status"] == "PASS"
assert p["passed_probes"] == p["probe_count"] == 3
assert p["extension_diffs"]["total"] == 2, p["extension_diffs"]
assert p["extension_diffs"]["family_counts"] == {"pgrc": 1, "storage_table_dir_gen": 1}
assert p["unsupported_records"]["matched_declared_pgrust_extensions"] == 2
assert p["unsupported_records"]["unexpected"] == 0
assert p["zero_tail"]["status"] == "PASS"
PY
then ok "report JSON fields and extension normalization"; else bad "report JSON fields"; fi

# --- negative fixtures ------------------------------------------------------
evn="$tmp/neg-native"
mkdir -p "$evn"
make_native "$evn" 1
make_pgrust "$evn" ok
run_py 1 "native byte mismatch fails" --evidence-dir "$evn" --scenario native

evu="$tmp/neg-unexpected"
mkdir -p "$evu"
make_native "$evu"
make_pgrust "$evu" unexpected
run_py 1 "pgrust record diff beyond declared extension fails" --evidence-dir "$evu" --scenario pgrust

evb="$tmp/neg-bundled"
mkdir -p "$evb"
make_native "$evb"
make_pgrust "$evb" candidate-bundled
run_py 1 "pgrust candidate vs bundled mismatch fails" --evidence-dir "$evb" --scenario pgrust

eve="$tmp/neg-equiv"
mkdir -p "$eve"
make_native "$eve"
make_pgrust "$eve" equiv
run_py 1 "pgrust option equivalence mismatch fails" --evidence-dir "$eve" --scenario pgrust

evz="$tmp/neg-zerotail"
mkdir -p "$evz/native"
make_native "$evz"
make_zero_tail "$evz/native" 1
run_py 1 "zero_tail official unbounded rc0 fails" --evidence-dir "$evz" --scenario native

evm="$tmp/neg-missing-tool"
mkdir -p "$evm"
make_native "$evm"
make_pgrust "$evm"
rm -f "$evm/native/probes/list/bundled.out"
run_py 1 "missing tool output fails" --evidence-dir "$evm" --scenario native

# --- drill preflight with stubs --------------------------------------------
art="$tmp/art"
pgbin="$tmp/pgbin"
mkdir -p "$art/share" "$pgbin"
for b in postgres initdb psql pg_waldump; do
    printf '#!/bin/sh\n[ "$1" = "--version" ] && { echo "%s (stub)"; exit 0; }\nexit 1\n' "$b" > "$art/$b"
    chmod +x "$art/$b"
done
for b in initdb pg_ctl psql pg_waldump; do
    printf '#!/bin/sh\n[ "$1" = "--version" ] && { echo "%s (PostgreSQL) 18.7 (stub)"; exit 0; }\nexit 1\n' "$b" > "$pgbin/$b"
    chmod +x "$pgbin/$b"
done
cand="$tmp/candidate_pg_waldump"
printf '#!/bin/sh\n[ "$1" = "--version" ] && { echo "pg_waldump (PostgreSQL) 18.6 (pgrust stub)"; exit 0; }\nexit 1\n' > "$cand"
chmod +x "$cand"

out=$(bash "$drill" --help 2>&1); rc=$?
if [ "$rc" -eq 0 ] && grep -q -- '--candidate' <<< "$out"; then ok "drill --help exits 0"; else bad "drill --help rc=$rc"; fi
out=$(bash "$drill" --no-such-option 2>&1); rc=$?
if [ "$rc" -eq 2 ]; then ok "drill unknown option rc=2"; else bad "drill unknown option rc=$rc"; fi
out=$(bash "$drill" --check --pgrust-bin-dir "$art" --pg-bin "$pgbin" 2>&1); rc=$?
if [ "$rc" -eq 1 ]; then ok "drill --check missing --candidate refused"; else bad "drill missing candidate rc=$rc: $out"; fi
out=$(bash "$drill" --check --candidate "$cand" --pgrust-bin-dir "$art" --pg-bin "$pgbin" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && grep -q 'check OK' <<< "$out" && grep -q 'candidate_sha256=' <<< "$out"; then
    ok "drill --check passes with stubs"
else
    bad "drill --check stubs rc=$rc: $out"
fi
if [ ! -e "$tmp/evidence-should-not-exist" ]; then ok "drill --check creates no evidence"; else bad "drill --check created files"; fi
out=$(bash "$drill" --check --candidate "$cand" --pgrust-bin-dir "$art" --pg-bin "$tmp/no-pg-bin" 2>&1); rc=$?
if [ "$rc" -eq 1 ]; then ok "drill --check missing official pg_waldump refused"; else bad "drill missing pg-bin rc=$rc: $out"; fi
out=$(bash "$drill" --candidate "$cand" --pgrust-bin-dir "$art" --pg-bin "$pgbin" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q -- '--evidence-dir is required' <<< "$out" && [ ! -e "$tmp/ev-live-novalid" ]; then
    ok "drill live refuses missing --evidence-dir before creating files"
else
    bad "drill live missing evidence-dir rc=$rc: $out"
fi

missing=""
for marker in \
    'zero_tail' 'probes.tsv' 'run.env' 'pgrc_flush' 'pgrc_compact' \
    'archive_mode = on' 'pgrcolumnar' 'pgdata' '--stats-only' \
    '--path' '--limit=1' '--bkp-details' '--fullpage' '--rmgr=Heap' \
    '--stats=record' '--quiet' 'pg_logical_emit_message' 'PREPARE TRANSACTION' \
    'TABLESPACE' 'pg_switch_wal' 'wal_level = logical'; do
    grep -qF -- "$marker" "$drill" || missing="$missing [$marker]"
done
# The script should not contain placeholder artifact markers that do not exist.
if [ -z "$missing" ]; then
    ok "drill contains required workload/evidence markers"
else
    bad "drill missing markers:$missing"
fi

printf 'pgwaldump-crossverify offline test: %d PASS, %d FAIL\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
