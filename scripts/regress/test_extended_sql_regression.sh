#!/usr/bin/env bash
# test_extended_sql_regression.sh — offline tests for
# scripts/regress/run-extended-sql-regression.sh (no Docker daemon, no server,
# no network). Uses --help/--plan/--check/--dry-run, mutated temp copies of the
# script for negative selection checks, and a fake DOCKER executable that
# writes synthetic raw batch artifacts to exercise the report parser/JSON
# generator and fail-closed harness paths.
#
# Bash 3.2 compatible. Prints "<name>: N passed, M failed"; exit 1 on failure.

# shellcheck disable=SC2329
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
ROOT_DIR=$(cd "$SCRIPT_DIR/../.." && pwd -P)
SCRIPT="$SCRIPT_DIR/run-extended-sql-regression.sh"
BASE_SCRIPT="$ROOT_DIR/scripts/ci/linux-full-regress.sh"

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-extended-sql-test.XXXXXX")
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

PASSED=0
FAILED=0

pass() {
    PASSED=$((PASSED + 1))
}

fail() {
    FAILED=$((FAILED + 1))
    printf 'FAIL: %s\n' "$1" >&2
}

check_contains() {
    local haystack="$1" needle="$2" label="$3"
    case "$haystack" in
        *"$needle"*) pass ;;
        *)
            fail "$label: expected output to contain '$needle'"
            printf '%s\n' "$haystack" | sed -n '1,60p' >&2
            ;;
    esac
}

check_not_contains() {
    local haystack="$1" needle="$2" label="$3"
    case "$haystack" in
        *"$needle"*) fail "$label: expected output NOT to contain '$needle'" ;;
        *) pass ;;
    esac
}

expect_rc() {
    local expected="$1" label="$2"
    shift 2
    local rc=0
    set +e
    LAST_OUT="$("$@" 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -eq "$expected" ]; then
        pass
    else
        fail "$label: expected exit $expected, got $rc"
        printf '%s\n' "$LAST_OUT" | sed -n '1,80p' >&2
    fi
}

make_fake_bin() {
    local root="$1"
    mkdir -p "$root/share"
    printf '#!/bin/sh\necho "pgrust 0.4-beta"\n' > "$root/postgres"
    printf '#!/bin/sh\necho "initdb (pgrust) 18.6"\n' > "$root/initdb"
    printf '#!/bin/sh\necho "psql (PostgreSQL) 18.6 (pgrust)"\n' > "$root/psql"
    chmod +x "$root/postgres" "$root/initdb" "$root/psql"
    printf 'bki\n' > "$root/share/postgres.bki"
}

make_fake_root() {
    local root="$1"
    mkdir -p "$root/scripts/regress" "$root/scripts/ci" "$root/crates/postgres-18.6-reference/src/test"
    cp "$SCRIPT" "$root/scripts/regress/run-extended-sql-regression.sh"
    chmod +x "$root/scripts/regress/run-extended-sql-regression.sh"
    cp "$SCRIPT_DIR/run-sql-regression.sh" "$root/scripts/regress/run-sql-regression.sh"
    cp "$BASE_SCRIPT" "$root/scripts/ci/linux-full-regress.sh"
    ln -s "$ROOT_DIR/crates/postgres-18.6-reference/src/test/regress" \
        "$root/crates/postgres-18.6-reference/src/test/regress"
}

# --- help/usage refusal -----------------------------------------------------
expect_rc 0 "help" bash "$SCRIPT" --help
check_contains "$LAST_OUT" "--plan" "help documents --plan"
check_contains "$LAST_OUT" "--check" "help documents --check"
check_contains "$LAST_OUT" "--dry-run" "help documents --dry-run"
check_contains "$LAST_OUT" "--artifacts-dir" "help documents artifacts dir"
check_contains "$LAST_OUT" "--profile NAME" "help documents profile option"
check_contains "$LAST_OUT" "batch2" "help documents batch2 profile"
check_contains "$LAST_OUT" "batch3" "help documents batch3 profile"
check_contains "$LAST_OUT" "batch4" "help documents batch4 profile"
check_contains "$LAST_OUT" "postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579" "help documents pinned postgres image"

expect_rc 2 "unknown option" bash "$SCRIPT" --no-such-option
expect_rc 2 "plan+check conflict" bash "$SCRIPT" --plan --check
expect_rc 2 "missing value" bash "$SCRIPT" --artifacts-dir
expect_rc 2 "bad timeout" bash "$SCRIPT" --timeout 0 --plan
expect_rc 2 "bad platform" bash "$SCRIPT" --platform "linux/arm64;rm" --plan
expect_rc 2 "unpinned image" bash "$SCRIPT" --plan --postgres-image postgres:18
expect_rc 2 "artifacts inside repo" bash "$SCRIPT" --dry-run \
    --artifacts-dir "$ROOT_DIR/forbidden-w212-artifacts"

# --- fake docker (no real Docker) ------------------------------------------
FAKE_DOCKER="$TMP_DIR/fake-docker"
cat > "$FAKE_DOCKER" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${FAKE_DOCKER_LOG:?}"
if [ "${1:-}" = "version" ] || [ "--version" = "${1:-}" ]; then
    printf '29.8.2 arm64\n'
    exit 0
fi
if [ "${1:-}" = "rm" ]; then
    exit 0
fi
if [ "${1:-}" != "run" ]; then
    exit 0
fi
out_dir=""
for a in "$@"; do
    case "$a" in
        *:/out:rw) out_dir="${a%:/out:rw}" ;;
    esac
done
mode="${FAKE_MODE:-pass}"
fail_tests="${FAKE_FAIL_TESTS:-}"
if [ -z "$out_dir" ] || [ ! -f "$out_dir/env/batches.tsv" ]; then
    exit 0
fi
python3 - "$out_dir" "$mode" "$fail_tests" <<'PY'
import os, sys
out_dir, mode, fail_tests = sys.argv[1], sys.argv[2], sys.argv[3]
fail_set = set(fail_tests.split())
rows = []
with open(os.path.join(out_dir, "env", "batches.tsv"), "r", encoding="utf-8") as fh:
    for line in fh:
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        bname, btimeout, bprereq, bext = line.split("|")
        tests = (bprereq.replace(",", " ") + " " + bext.replace(",", " ")).split()
        rows.append((bname, tests))
first = True
for bname, tests in rows:
    bdir = os.path.join(out_dir, "sql", bname)
    os.makedirs(os.path.join(bdir, "results"), exist_ok=True)
    os.makedirs(os.path.join(out_dir, "reports"), exist_ok=True)
    tap_lines = ["1..%d" % len(tests)]
    passed = failed = skipped = 0
    for i, t in enumerate(tests, 1):
        status = "pass"
        if t in fail_set:
            status = "fail"
        elif mode == "skip" and first and i == 1:
            status = "skip"
        if mode == "missing" and first and i == 1:
            continue
        if status == "pass":
            passed += 1
            tap_lines.append("ok %d - %s (5 ms)" % (i, t))
        elif status == "fail":
            failed += 1
            tap_lines.append("not ok %d - %s (5 ms)" % (i, t))
        else:
            skipped += 1
            tap_lines.append("ok %d - %s # SKIP synthetic skip" % (i, t))
        if not (mode == "missing" and first and i == 1):
            with open(os.path.join(bdir, "results", t + ".out"), "w", encoding="utf-8") as fh:
                fh.write("-- synthetic result for %s\n" % t)
    with open(os.path.join(bdir, "pg_regress.log"), "w", encoding="utf-8") as fh:
        fh.write("\n".join(tap_lines) + "\n")
    if failed:
        with open(os.path.join(bdir, "regression.diffs"), "w", encoding="utf-8") as fh:
            fh.write("diff --git a/%s.out b/%s.out\n+synthetic diff\n" % (bname, bname))
    exit_code = 1 if failed else 0
    if mode == "timeout" and first:
        exit_code = 124
        with open(os.path.join(bdir, "regression.diffs"), "w", encoding="utf-8") as fh:
            fh.write("synthetic timeout diff\n")
    if mode == "harness_missing_report" and first:
        pass
    else:
        report = []
        report.append("# SQL regression live results (pgrust)\n")
        report.append("- Overall: **%s**\n" % ("PASS" if exit_code == 0 else "FAIL"))
        report.append("- Executed tests: %s passed, %s failed\n" % (passed, failed))
        report.append("- pg_regress exit code: `%s`\n" % exit_code)
        if skipped:
            report.append("\n## Excluded / skipped tests\n\n- `%s`: synthetic skip\n" % tests[0])
        with open(os.path.join(out_dir, "reports", bname + ".md"), "w", encoding="utf-8") as fh:
            fh.write("\n".join(report))
    with open(os.path.join(bdir, "exit_code"), "w", encoding="utf-8") as fh:
        fh.write("%d\n" % exit_code)
    outcome = "PASS" if exit_code == 0 else "FAIL"
    with open(os.path.join(bdir, "run.out"), "w", encoding="utf-8") as fh:
        fh.write("synthetic run\n")
        if mode == "timeout" and first:
            fh.write("run-sql-regression.sh: pg_regress timed out after 300s\n")
        fh.write("run-sql-regression.sh: %s: %s passed, %s failed, %s skipped (pg_regress rc=%s)\n" % (
            outcome, passed, failed, skipped, exit_code))
    with open(os.path.join(bdir, "server.log"), "w", encoding="utf-8") as fh:
        fh.write("synthetic server log\n")
    with open(os.path.join(bdir, "setup.log"), "w", encoding="utf-8") as fh:
        fh.write("synthetic setup log\n")
    first = False
PY
if [ -n "${FAKE_DOCKER_RUN_EXIT:-}" ]; then
    exit "$FAKE_DOCKER_RUN_EXIT"
fi
exit 0
EOS
chmod +x "$FAKE_DOCKER"
export FAKE_DOCKER_LOG="$TMP_DIR/fake-docker.log"
: > "$FAKE_DOCKER_LOG"

# --- --plan / --check never invoke Docker/heavy actions ---------------------
expect_rc 0 "plan" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --plan
PLAN_OUT="$LAST_OUT"
check_contains "$PLAN_OUT" "profile=all" "plan profile"
check_contains "$PLAN_OUT" "baseline_tests=112" "plan baseline count"
check_contains "$PLAN_OUT" "batches=23" "plan batch count"
check_contains "$PLAN_OUT" "extended_tests=101" "plan extended count"
check_contains "$PLAN_OUT" "prerequisite_tests=20" "plan prerequisite count"
check_contains "$PLAN_OUT" "total_requested_tests=121" "plan total count"
check_contains "$PLAN_OUT" "extended_count_bounds=10..110" "plan count bounds"
check_contains "$PLAN_OUT" "corpus_tests=233" "plan corpus count"
check_contains "$PLAN_OUT" "harness_excluded_tests=15" "plan harness excluded count"
check_contains "$PLAN_OUT" "explicit_excluded_tests=5" "plan explicit excluded count"
check_contains "$PLAN_OUT" "accounted_corpus_tests=233" "plan accounted corpus count"
check_contains "$PLAN_OUT" "batch brin timeout=420 prerequisites=create_index extended=brin_bloom brin_multi" "plan brin prerequisite"
check_contains "$PLAN_OUT" "batch catalog_xml timeout=420 prerequisites=create_index line lseg box path polygon circle geometry hash_index create_index_spgist brin extended=stats_ext stats alter_operator amutils cluster collate object_address oidjoins reindex_catalog xml xmlmap sanity_check" "plan batch2 catalog_xml prerequisite"
check_contains "$PLAN_OUT" "batch numeric_window timeout=420 prerequisites=numeric extended=numeric_big window temp matview compression" "plan batch3 numeric_window prerequisite"
check_contains "$PLAN_OUT" "batch catalog_ts timeout=420 prerequisites=none extended=stats_import tsearch tsdicts psql_crosstab psql_pipeline" "plan batch3 catalog_ts batch"
check_contains "$PLAN_OUT" "batch copy_io timeout=420 prerequisites=none extended=copy copyselect copydml copyencoding" "plan batch4 copy_io batch"
check_contains "$PLAN_OUT" "batch psql timeout=600 prerequisites=create_index create_am extended=psql" "plan batch4 psql prerequisite"
check_contains "$PLAN_OUT" "batch event_triggers timeout=420 prerequisites=create_index create_am extended=event_trigger event_trigger_login" "plan batch4 event_triggers batch"
check_not_contains "$PLAN_OUT" "docker run" "plan no docker run"
check_not_contains "$PLAN_OUT" "apt-get" "plan no apt-get"
if [ -s "$FAKE_DOCKER_LOG" ]; then
    fail "--plan invoked the fake docker binary"
    cat "$FAKE_DOCKER_LOG" >&2
else
    pass
fi

# profiles select deterministic disjoint subsets; batch1 is W212, batch2 is W216.
expect_rc 0 "plan profile batch1" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --profile batch1 --plan
B1_OUT="$LAST_OUT"
check_contains "$B1_OUT" "profile=batch1" "batch1 profile field"
check_contains "$B1_OUT" "batches=5" "batch1 plan batch count"
check_contains "$B1_OUT" "extended_tests=35" "batch1 plan extended count"
check_contains "$B1_OUT" "prerequisite_tests=1" "batch1 plan prerequisite count"
check_contains "$B1_OUT" "total_requested_tests=36" "batch1 plan total count"
check_not_contains "$B1_OUT" "batch dml " "batch1 excludes batch2 batches"
expect_rc 0 "plan profile batch2" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --profile batch2 --plan
B2_OUT="$LAST_OUT"
check_contains "$B2_OUT" "profile=batch2" "batch2 profile field"
check_contains "$B2_OUT" "batches=5" "batch2 plan batch count"
check_contains "$B2_OUT" "extended_tests=32" "batch2 plan extended count"
check_contains "$B2_OUT" "prerequisite_tests=11" "batch2 plan prerequisite count"
check_contains "$B2_OUT" "total_requested_tests=43" "batch2 plan total count"
check_contains "$B2_OUT" "batch dml timeout=300 prerequisites=none extended=insert_conflict returning merge fast_default rowtypes" "batch2 plan dml batch"
check_not_contains "$B2_OUT" "batch ddl " "batch2 excludes batch1 batches"
expect_rc 0 "plan profile batch3" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --profile batch3 --plan
B3_OUT="$LAST_OUT"
check_contains "$B3_OUT" "profile=batch3" "batch3 profile field"
check_contains "$B3_OUT" "batches=6" "batch3 plan batch count"
check_contains "$B3_OUT" "extended_tests=20" "batch3 plan extended count"
check_contains "$B3_OUT" "prerequisite_tests=4" "batch3 plan prerequisite count"
check_contains "$B3_OUT" "total_requested_tests=24" "batch3 plan total count"
check_contains "$B3_OUT" "batch queries_cte timeout=420 prerequisites=create_misc extended=with insert foreign_key" "batch3 plan queries_cte batch"
check_contains "$B3_OUT" "batch parallel timeout=420 prerequisites=create_misc extended=select_parallel write_parallel vacuum_parallel maintain_every" "batch3 plan parallel batch"
check_not_contains "$B3_OUT" "batch ddl " "batch3 excludes batch1 batches"
check_not_contains "$B3_OUT" "batch dml " "batch3 excludes batch2 batches"
expect_rc 0 "plan profile batch4" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --profile batch4 --plan
B4_OUT="$LAST_OUT"
check_contains "$B4_OUT" "profile=batch4" "batch4 profile field"
check_contains "$B4_OUT" "batches=7" "batch4 plan batch count"
check_contains "$B4_OUT" "extended_tests=14" "batch4 plan extended count"
check_contains "$B4_OUT" "prerequisite_tests=4" "batch4 plan prerequisite count"
check_contains "$B4_OUT" "total_requested_tests=18" "batch4 plan total count"
check_contains "$B4_OUT" "batch copy_io timeout=420 prerequisites=none extended=copy copyselect copydml copyencoding" "batch4 plan copy_io batch"
check_contains "$B4_OUT" "batch copy2_lobj timeout=420 prerequisites=none extended=copy2 largeobject" "batch4 plan copy2_lobj batch"
check_contains "$B4_OUT" "batch plpgsql timeout=600 prerequisites=none extended=plpgsql" "batch4 plan plpgsql batch"
check_contains "$B4_OUT" "batch psql timeout=600 prerequisites=create_index create_am extended=psql" "batch4 plan psql batch"
check_contains "$B4_OUT" "batch event_triggers timeout=420 prerequisites=create_index create_am extended=event_trigger event_trigger_login" "batch4 plan event_triggers batch"
check_contains "$B4_OUT" "batch pubsub timeout=420 prerequisites=none extended=publication subscription" "batch4 plan pubsub batch"
check_contains "$B4_OUT" "batch numa_tablespace timeout=420 prerequisites=none extended=numa tablespace" "batch4 plan numa_tablespace batch"
check_not_contains "$B4_OUT" "batch ddl " "batch4 excludes batch1 batches"
check_not_contains "$B4_OUT" "batch dml " "batch4 excludes batch2 batches"
check_not_contains "$B4_OUT" "batch numeric_window " "batch4 excludes batch3 batches"
expect_rc 0 "plan profile all explicit" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --profile all --plan
if [ "$LAST_OUT" = "$PLAN_OUT" ]; then pass; else fail "explicit --profile all differs from default"; fi
expect_rc 2 "bad profile rejected" bash "$SCRIPT" --profile no_such_profile --plan
check_contains "$LAST_OUT" "must be one of all, batch1, batch2, batch3, batch4" "bad profile diagnostic"
expect_rc 1 "only-batch outside profile rejected" bash "$SCRIPT" --profile batch2 --only-batch ddl --plan
check_contains "$LAST_OUT" "is not a planned batch in profile 'batch2'" "only-batch profile diagnostic"
if [ -s "$FAKE_DOCKER_LOG" ]; then
    fail "profile plan checks invoked the fake docker binary"
else
    pass
fi

expect_rc 0 "check" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --check
check_contains "$LAST_OUT" "check OK: profile all: 23 batches, 101 extended tests, 20 baseline prerequisite run(s), 121 total requested; corpus accounting 233/233 (112 baseline + 101 extended-selected + 15 harness-excluded + 5 explicit-excluded" "check summary"
expect_rc 0 "check profile batch1" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --profile batch1 --check
check_contains "$LAST_OUT" "check OK: profile batch1: 5 batches, 35 extended tests, 1 baseline prerequisite run(s), 36 total requested" "check batch1 summary"
expect_rc 0 "check profile batch2" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --profile batch2 --check
check_contains "$LAST_OUT" "check OK: profile batch2: 5 batches, 32 extended tests, 11 baseline prerequisite run(s), 43 total requested" "check batch2 summary"
expect_rc 0 "check profile batch3" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --profile batch3 --check
check_contains "$LAST_OUT" "check OK: profile batch3: 6 batches, 20 extended tests, 4 baseline prerequisite run(s), 24 total requested" "check batch3 summary"
expect_rc 0 "check profile batch4" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --profile batch4 --check
check_contains "$LAST_OUT" "check OK: profile batch4: 7 batches, 14 extended tests, 4 baseline prerequisite run(s), 18 total requested" "check batch4 summary"
if [ -s "$FAKE_DOCKER_LOG" ]; then
    fail "--check invoked the fake docker binary"
else
    pass
fi

# --- selection sanity: no overlap with 112 baseline, prerequisites, bounds ---
BASELINE_LIST=$(awk '
    /^sql_batches_spec\(\)/ { infn=1; next }
    infn && /^}/ { infn=0; next }
    infn && /\|/ {
        line=$0; sub(/^[ \t]+/, "", line)
        n=split(line, f, "|")
        if (n >= 3) {
            m=split(f[3], a, ",")
            for (i = 1; i <= m; i++) { gsub(/[ \t]/, "", a[i]); if (a[i] != "") print a[i] }
        }
    }
' "$BASE_SCRIPT" | sort -u)
BASELINE_COUNT=$(printf '%s\n' "$BASELINE_LIST" | grep -c . || true)
if [ "$BASELINE_COUNT" -eq 112 ]; then pass; else fail "expected 112 baseline tests, got $BASELINE_COUNT"; fi
EXT_LINE=$(printf '%s\n' "$PLAN_OUT" | sed -n 's/^batch [^ ]* timeout=[^ ]* prerequisites=[^ ]* extended=//p' | tr '\n' ' ')
PREREQ_LINE=$(printf '%s\n' "$PLAN_OUT" | sed -n 's/^batch [^ ]* timeout=[^ ]* prerequisites=\([^ ]*\) extended=.*/\1/p' | grep -v '^none$' | tr '\n' ' ')
EXT_COUNT=$(printf '%s' "$EXT_LINE" | wc -w | tr -d '[:space:]')
if [ "$EXT_COUNT" -ge 10 ] && [ "$EXT_COUNT" -le 110 ]; then pass; else fail "extended count $EXT_COUNT outside 10..110"; fi
printf '%s\n' "$BASELINE_LIST" > "$TMP_DIR/baseline-list.txt"
OVERLAP=""
for t in $EXT_LINE; do
    if grep -qx "$t" "$TMP_DIR/baseline-list.txt"; then
        OVERLAP="$OVERLAP $t"
    fi
done
if [ -z "$OVERLAP" ]; then pass; else fail "extended selection overlaps 112 baseline:$OVERLAP"; fi
check_contains " $PREREQ_LINE " " create_index " "prerequisite is baseline create_index"
if grep -qx "create_index" "$TMP_DIR/baseline-list.txt"; then pass; else fail "create_index not in parsed baseline"; fi
ALL_SELECTED=" $EXT_LINE $PREREQ_LINE "
for excl in collate.icu.utf8 collate.linux.utf8 collate.windows.win1252 opr_sanity select_views; do
    case "$ALL_SELECTED" in
        *" $excl "*) fail "explicit excluded test selected: $excl" ;;
        *) pass ;;
    esac
done
for excl in test_setup alter_generic compression_pglz conversion create_function_c create_type create_view encoding foreign_data indirect_toast lock misc_functions misc triggers type_sanity; do
    case "$ALL_SELECTED" in
        *" $excl "*) fail "built-in excluded test selected: $excl" ;;
        *) pass ;;
    esac
done
# Verify plan determinism.
expect_rc 0 "plan deterministic" bash "$SCRIPT" --plan
if [ "$LAST_OUT" = "$PLAN_OUT" ]; then pass; else fail "plan output is not deterministic"; fi

# --- negative selection checks via mutated temp script tree ----------------
FAKE_ROOT="$TMP_DIR/fakeroot"
make_fake_root "$FAKE_ROOT"
MUT_SCRIPT="$FAKE_ROOT/scripts/regress/run-extended-sql-regression.sh"

# unknown test
cp "$SCRIPT" "$MUT_SCRIPT"
python3 - "$MUT_SCRIPT" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
s = s.replace("|sequence identity", "|no_such_test identity", 1)
open(p, "w", encoding="utf-8").write(s)
PY
expect_rc 1 "unknown test rejected" bash "$MUT_SCRIPT" --plan
check_contains "$LAST_OUT" "unknown extended test 'no_such_test'" "unknown test diagnostic"

# overlap with 112 baseline
cp "$SCRIPT" "$MUT_SCRIPT"
python3 - "$MUT_SCRIPT" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
s = s.replace("|sequence identity", "|boolean identity", 1)
open(p, "w", encoding="utf-8").write(s)
PY
expect_rc 1 "baseline overlap rejected" bash "$MUT_SCRIPT" --plan
check_contains "$LAST_OUT" "overlaps the 112-test baseline" "overlap diagnostic"

# prerequisite not in baseline
cp "$SCRIPT" "$MUT_SCRIPT"
python3 - "$MUT_SCRIPT" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
s = s.replace("brin|420|create_index|", "brin|420|no_such_prereq|", 1)
open(p, "w", encoding="utf-8").write(s)
PY
expect_rc 1 "non-baseline prerequisite rejected" bash "$MUT_SCRIPT" --plan
check_contains "$LAST_OUT" "not in the 112-test baseline" "non-baseline prerequisite diagnostic"

# duplicate prerequisite within one batch is rejected; cross-batch reuse is
# allowed because every batch gets a fresh cluster (default has create_index
# in both brin and catalog_xml).
cp "$SCRIPT" "$MUT_SCRIPT"
python3 - "$MUT_SCRIPT" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
s = s.replace("catalog_xml|420|create_index,", "catalog_xml|420|create_index,create_index,", 1)
open(p, "w", encoding="utf-8").write(s)
PY
expect_rc 1 "duplicate prerequisite in batch rejected" bash "$MUT_SCRIPT" --plan
check_contains "$LAST_OUT" "duplicate prerequisite test 'create_index' in batch catalog_xml" "duplicate prerequisite diagnostic"

# duplicate prerequisite within a batch3 batch is also rejected.
cp "$SCRIPT" "$MUT_SCRIPT"
python3 - "$MUT_SCRIPT" <<'PY2'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
s = s.replace("numeric_window|420|numeric|", "numeric_window|420|numeric,numeric|", 1)
open(p, "w", encoding="utf-8").write(s)
PY2
expect_rc 1 "duplicate batch3 prerequisite rejected" bash "$MUT_SCRIPT" --plan
check_contains "$LAST_OUT" "duplicate prerequisite test 'numeric' in batch numeric_window" "duplicate batch3 prerequisite diagnostic"

# bounded count (only one batch -> under 15)
cp "$SCRIPT" "$MUT_SCRIPT"
python3 - "$MUT_SCRIPT" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
old = """# W212 batch1
ddl|300||sequence identity create_table_like generated_stored generated_virtual truncate domain without_overlaps
query|300||limit prepare incremental_sort tid tidscan tidrangescan bitmapops combocid async advisory_lock predicate portals_p2
planner_json|300||sqljson sqljson_queryfuncs sqljson_jsontable jsonb_jsonpath groupingsets equivclass tsrf
brin|420|create_index|brin_bloom brin_multi
catalog|300||collate.utf8 create_role password security_label guc reloptions
# W216 batch2
dml|300||insert_conflict returning merge fast_default rowtypes
query_rules|300||rules rangefuncs plancache functional_deps polymorphism
partition|420||hash_part partition_info partition_aggregate partition_join partition_prune indexing
planner|300||explain memoize tuplesort join_hash
catalog_xml|420|create_index,line,lseg,box,path,polygon,circle,geometry,hash_index,create_index_spgist,brin|stats_ext stats alter_operator amutils cluster collate object_address oidjoins reindex_catalog xml xmlmap sanity_check
# W221 batch3
numeric_window|420|numeric|numeric_big window temp matview compression
queries_cte|420|create_misc|with insert foreign_key
security|420||privileges rowsecurity
alter_table|420|create_index|alter_table
parallel|420|create_misc|select_parallel write_parallel vacuum_parallel maintain_every
catalog_ts|420||stats_import tsearch tsdicts psql_crosstab psql_pipeline
# W225 batch4
copy_io|420||copy copyselect copydml copyencoding
copy2_lobj|420||copy2 largeobject
plpgsql|600||plpgsql
psql|600|create_index,create_am|psql
event_triggers|420|create_index,create_am|event_trigger event_trigger_login
pubsub|420||publication subscription
numa_tablespace|420||numa tablespace"""
new = """ddl|300||sequence identity"""
assert old in s
s = s.replace(old, new, 1)
open(p, "w", encoding="utf-8").write(s)
PY
expect_rc 1 "under-bound count rejected" bash "$MUT_SCRIPT" --plan
check_contains "$LAST_OUT" "outside bounded range 10..110" "under-bound diagnostic"

# explicit excluded test overlapping selected extended test is rejected
cp "$SCRIPT" "$MUT_SCRIPT"
python3 - "$MUT_SCRIPT" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
s = s.replace("select_views|depends on create_view", "sequence|depends on create_view", 1)
open(p, "w", encoding="utf-8").write(s)
PY
expect_rc 1 "explicit excluded overlap rejected" bash "$MUT_SCRIPT" --plan
check_contains "$LAST_OUT" "explicit excluded test 'sequence' is also an extended test" "explicit excluded overlap diagnostic"

# duplicate explicit excluded test is rejected
cp "$SCRIPT" "$MUT_SCRIPT"
python3 - "$MUT_SCRIPT" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
s = s.replace("select_views|depends on create_view fixture objects (create_view is harness-excluded because it requires C regress.so interpt_pp)",
              "select_views|depends on create_view fixture objects (create_view is harness-excluded because it requires C regress.so interpt_pp)\nselect_views|duplicate", 1)
open(p, "w", encoding="utf-8").write(s)
PY
expect_rc 1 "duplicate explicit excluded rejected" bash "$MUT_SCRIPT" --plan
check_contains "$LAST_OUT" "duplicate explicit excluded test 'select_views'" "duplicate explicit excluded diagnostic"

# removing an explicit exclusion breaks full-corpus accounting
cp "$SCRIPT" "$MUT_SCRIPT"
python3 - "$MUT_SCRIPT" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
s = s.replace("select_views|depends on create_view fixture objects (create_view is harness-excluded because it requires C regress.so interpt_pp)\n", "", 1)
open(p, "w", encoding="utf-8").write(s)
PY
expect_rc 1 "corpus accounting gap rejected" bash "$MUT_SCRIPT" --plan
check_contains "$LAST_OUT" "corpus accounting mismatch" "corpus accounting gap diagnostic"

# --- dry-run: no Docker/no files -------------------------------------------
DRY_BIN="$TMP_DIR/dry-bin"
DRY_ART="$TMP_DIR/dry-artifacts"
make_fake_bin "$DRY_BIN"
: > "$FAKE_DOCKER_LOG"
expect_rc 0 "dry-run" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --dry-run \
    --bin-dir "$DRY_BIN" --artifacts-dir "$DRY_ART"
check_contains "$LAST_OUT" "planned docker command" "dry-run prints docker command"
check_contains "$LAST_OUT" "- brin: timeout=420" "dry-run prints batches"
check_contains "$LAST_OUT" "artifact_prerequisites=OK" "dry-run artifact OK"
if [ -s "$FAKE_DOCKER_LOG" ]; then fail "dry-run invoked docker"; else pass; fi
if [ -e "$DRY_ART" ]; then fail "dry-run created artifacts dir"; else pass; fi
expect_rc 0 "dry-run profile batch2" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --dry-run \
    --profile batch2 --bin-dir "$DRY_BIN" --artifacts-dir "$DRY_ART"
check_contains "$LAST_OUT" "profile=batch2" "dry-run profile field"
check_contains "$LAST_OUT" "- dml: timeout=300" "dry-run batch2 prints dml batch"
check_not_contains "$LAST_OUT" "- ddl: timeout=300" "dry-run batch2 excludes batch1"
if [ -s "$FAKE_DOCKER_LOG" ]; then fail "dry-run batch2 invoked docker"; else pass; fi
if [ -e "$DRY_ART" ]; then fail "dry-run batch2 created artifacts dir"; else pass; fi
expect_rc 0 "dry-run profile batch3" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --dry-run \
    --profile batch3 --bin-dir "$DRY_BIN" --artifacts-dir "$DRY_ART"
check_contains "$LAST_OUT" "profile=batch3" "dry-run batch3 profile field"
check_contains "$LAST_OUT" "- numeric_window: timeout=420" "dry-run batch3 prints numeric_window batch"
check_contains "$LAST_OUT" "- catalog_ts: timeout=420" "dry-run batch3 prints catalog_ts batch"
check_not_contains "$LAST_OUT" "- ddl: timeout=300" "dry-run batch3 excludes batch1"
check_not_contains "$LAST_OUT" "- dml: timeout=300" "dry-run batch3 excludes batch2"
if [ -s "$FAKE_DOCKER_LOG" ]; then fail "dry-run batch3 invoked docker"; else pass; fi
if [ -e "$DRY_ART" ]; then fail "dry-run batch3 created artifacts dir"; else pass; fi
expect_rc 0 "dry-run profile batch4" env DOCKER="$FAKE_DOCKER" bash "$SCRIPT" --dry-run \
    --profile batch4 --bin-dir "$DRY_BIN" --artifacts-dir "$DRY_ART"
check_contains "$LAST_OUT" "profile=batch4" "dry-run batch4 profile field"
check_contains "$LAST_OUT" "batches=7 extended_tests=14 prerequisite_tests=4 total_requested=18" "dry-run batch4 counts"
check_contains "$LAST_OUT" "- copy_io: timeout=420" "dry-run batch4 prints copy_io batch"
check_contains "$LAST_OUT" "- psql: timeout=600" "dry-run batch4 prints psql batch"
check_not_contains "$LAST_OUT" "- ddl: timeout=300" "dry-run batch4 excludes batch1"
check_not_contains "$LAST_OUT" "- dml: timeout=300" "dry-run batch4 excludes batch2"
check_not_contains "$LAST_OUT" "- numeric_window: timeout=420" "dry-run batch4 excludes batch3"
if [ -s "$FAKE_DOCKER_LOG" ]; then fail "dry-run batch4 invoked docker"; else pass; fi
if [ -e "$DRY_ART" ]; then fail "dry-run batch4 created artifacts dir"; else pass; fi

# --- live mode with fake docker: report parser/JSON generation -------------
BIN_DIR="$TMP_DIR/bin"
ART_PASS="$TMP_DIR/art-pass"
make_fake_bin "$BIN_DIR"

expect_rc 0 "live synthetic pass" env DOCKER="$FAKE_DOCKER" FAKE_MODE=pass \
    bash "$SCRIPT" --bin-dir "$BIN_DIR" --artifacts-dir "$ART_PASS"
check_contains "$LAST_OUT" "harness=ok overall=clean extended=101/0/0 prerequisite=20/0/0 total=121/0/0" "live pass summary"
if python3 - "$ART_PASS" "$BIN_DIR" <<'PY'
import hashlib, json, os, sys
art, bin_dir = sys.argv[1], sys.argv[2]
j = json.load(open(os.path.join(art, "reports", "extended-sql-report.json"), encoding="utf-8"))
assert j["schema"] == "pgrust-sql-extended-report/v1", j["schema"]
assert j["gating"] is False
assert j["policy_baseline_tests"] == 112
assert j["policy_baseline_unchanged"] is True
assert j["selection"]["profile"] == "all"
assert j["selection"]["batches"] == 23
assert j["selection"]["extended_tests"] == 101
assert j["selection"]["prerequisite_tests"] == 20
assert j["selection"]["total_requested_tests"] == 121
assert j["summary"]["harness_status"] == "ok"
assert j["summary"]["overall"] == "clean"
assert j["summary"]["extended_passed"] == 101
assert j["summary"]["prerequisite_passed"] == 20
assert j["summary"]["total_passed"] == 121
assert j["summary"]["total_failed"] == 0
assert j["summary"]["total_skipped"] == 0
assert len(j["batches"]) == 23
brin = [b for b in j["batches"] if b["name"] == "brin"][0]
assert brin["prerequisites"] == ["create_index"]
assert brin["requested_tests"][0] == "create_index"
assert brin["tests"][0]["kind"] == "prerequisite"
assert brin["tests"][1]["kind"] == "extended"
catalog_xml = [b for b in j["batches"] if b["name"] == "catalog_xml"][0]
assert catalog_xml["prerequisites"] == ["create_index", "line", "lseg", "box", "path", "polygon", "circle", "geometry", "hash_index", "create_index_spgist", "brin"]
assert [t["name"] for t in catalog_xml["tests"][:11]] == catalog_xml["prerequisites"]
assert all(t["kind"] == "prerequisite" for t in catalog_xml["tests"][:11])
assert catalog_xml["tests"][11]["name"] == "stats_ext"
assert catalog_xml["tests"][11]["kind"] == "extended"
assert catalog_xml["tests"][12]["name"] == "stats"
assert catalog_xml["tests"][12]["kind"] == "extended"
assert catalog_xml["tests"][-1]["name"] == "sanity_check"
numeric_window = [b for b in j["batches"] if b["name"] == "numeric_window"][0]
assert numeric_window["prerequisites"] == ["numeric"]
assert numeric_window["requested_tests"][:5] == ["numeric", "numeric_big", "window", "temp", "matview"]
assert numeric_window["tests"][0]["kind"] == "prerequisite"
assert numeric_window["tests"][1]["kind"] == "extended"
assert [b["name"] for b in j["batches"][10:]] == ["numeric_window", "queries_cte", "security", "alter_table", "parallel", "catalog_ts", "copy_io", "copy2_lobj", "plpgsql", "psql", "event_triggers", "pubsub", "numa_tablespace"]
psql_batch = [b for b in j["batches"] if b["name"] == "psql"][0]
assert psql_batch["prerequisites"] == ["create_index", "create_am"]
event_batch = [b for b in j["batches"] if b["name"] == "event_triggers"][0]
assert event_batch["prerequisites"] == ["create_index", "create_am"]
expect_pg = hashlib.sha256(open(os.path.join(bin_dir, "postgres"), "rb").read()).hexdigest()
assert j["environment"]["artifact_sha256"]["postgres"] == expect_pg
assert j["environment"]["share_manifest_sha256"]
assert "sql/ddl/pg_regress.log" in j["hashes"]
assert "reports/ddl.md" in j["hashes"]
assert "env/plan.txt" in j["hashes"]
assert "env/excluded-tests.tsv" in j["hashes"]
md = open(os.path.join(art, "reports", "extended-sql-report.md"), encoding="utf-8").read()
assert "Overall: **CLEAN**" in md
assert "Selection profile: `all`" in md
assert "## Batch summary" in md
assert "## File hashes (SHA-256)" in md
PY
then pass; else fail "pass report JSON/Markdown assertions"; fi

# live synthetic batch2 profile runs only the W216 batches/tests.
ART_B2="$TMP_DIR/art-b2"
expect_rc 0 "live synthetic batch2 pass" env DOCKER="$FAKE_DOCKER" FAKE_MODE=pass \
    bash "$SCRIPT" --profile batch2 --bin-dir "$BIN_DIR" --artifacts-dir "$ART_B2"
check_contains "$LAST_OUT" "harness=ok overall=clean extended=32/0/0 prerequisite=11/0/0 total=43/0/0" "batch2 live pass summary"
if python3 - "$ART_B2" <<'PY'
import json, os, sys
j = json.load(open(os.path.join(sys.argv[1], "reports", "extended-sql-report.json"), encoding="utf-8"))
assert j["selection"]["profile"] == "batch2"
assert j["selection"]["batches"] == 5
assert j["selection"]["extended_tests"] == 32
assert j["selection"]["prerequisite_tests"] == 11
assert j["selection"]["total_requested_tests"] == 43
assert [b["name"] for b in j["batches"]] == ["dml", "query_rules", "partition", "planner", "catalog_xml"]
assert j["summary"]["extended_passed"] == 32
assert j["summary"]["prerequisite_passed"] == 11
assert j["summary"]["total_passed"] == 43
PY
then pass; else fail "batch2 pass report JSON assertions"; fi

# live synthetic batch3 profile runs only the W221 batches/tests.
ART_B3="$TMP_DIR/art-b3"
expect_rc 0 "live synthetic batch3 pass" env DOCKER="$FAKE_DOCKER" FAKE_MODE=pass \
    bash "$SCRIPT" --profile batch3 --bin-dir "$BIN_DIR" --artifacts-dir "$ART_B3"
check_contains "$LAST_OUT" "harness=ok overall=clean extended=20/0/0 prerequisite=4/0/0 total=24/0/0" "batch3 live pass summary"
if python3 - "$ART_B3" <<'PY3'
import json, os, sys
j = json.load(open(os.path.join(sys.argv[1], "reports", "extended-sql-report.json"), encoding="utf-8"))
assert j["selection"]["profile"] == "batch3"
assert j["selection"]["batches"] == 6
assert j["selection"]["extended_tests"] == 20
assert j["selection"]["prerequisite_tests"] == 4
assert j["selection"]["total_requested_tests"] == 24
assert [b["name"] for b in j["batches"]] == ["numeric_window", "queries_cte", "security", "alter_table", "parallel", "catalog_ts"]
assert j["summary"]["extended_passed"] == 20
assert j["summary"]["prerequisite_passed"] == 4
assert j["summary"]["total_passed"] == 24
PY3
then pass; else fail "batch3 pass report JSON assertions"; fi

# live synthetic batch4 profile runs only the W225 batches/tests.
ART_B4="$TMP_DIR/art-b4"
expect_rc 0 "live synthetic batch4 pass" env DOCKER="$FAKE_DOCKER" FAKE_MODE=pass \
    bash "$SCRIPT" --profile batch4 --bin-dir "$BIN_DIR" --artifacts-dir "$ART_B4"
check_contains "$LAST_OUT" "harness=ok overall=clean extended=14/0/0 prerequisite=4/0/0 total=18/0/0" "batch4 live pass summary"
if python3 - "$ART_B4" <<'PY4'
import json, os, sys
j = json.load(open(os.path.join(sys.argv[1], "reports", "extended-sql-report.json"), encoding="utf-8"))
assert j["selection"]["profile"] == "batch4"
assert j["selection"]["batches"] == 7
assert j["selection"]["extended_tests"] == 14
assert j["selection"]["prerequisite_tests"] == 4
assert j["selection"]["total_requested_tests"] == 18
assert [b["name"] for b in j["batches"]] == ["copy_io", "copy2_lobj", "plpgsql", "psql", "event_triggers", "pubsub", "numa_tablespace"]
assert j["summary"]["extended_passed"] == 14
assert j["summary"]["prerequisite_passed"] == 4
assert j["summary"]["total_passed"] == 18
PY4
then pass; else fail "batch4 pass report JSON assertions"; fi

# mixed failures are non-gating by default, fail with --strict.
ART_FAIL="$TMP_DIR/art-fail"
expect_rc 0 "live synthetic failures non-gating" env DOCKER="$FAKE_DOCKER" FAKE_MODE=pass \
    FAKE_FAIL_TESTS="sequence create_index brin_bloom" \
    bash "$SCRIPT" --bin-dir "$BIN_DIR" --artifacts-dir "$ART_FAIL"
check_contains "$LAST_OUT" "harness=ok overall=completed-with-failures extended=99/2/0 prerequisite=15/5/0 total=114/7/0" "failure summary"
if python3 - "$ART_FAIL" <<'PY'
import json, os, sys
art = sys.argv[1]
j = json.load(open(os.path.join(art, "reports", "extended-sql-report.json"), encoding="utf-8"))
assert j["summary"]["harness_status"] == "ok"
assert j["summary"]["overall"] == "completed-with-failures"
assert j["summary"]["extended_failed"] == 2
assert j["summary"]["prerequisite_failed"] == 5
assert j["summary"]["total_failed"] == 7
assert j["summary"]["prerequisite_passed"] == 15
assert j["summary"]["total_passed"] == 114
failed = {}
for b in j["batches"]:
    for t in b["tests"]:
        if t["status"] == "fail":
            failed[t["name"]] = t
assert set(failed) == {"sequence", "create_index", "brin_bloom"}
assert failed["sequence"]["diff_file"] == "sql/ddl/regression.diffs"
assert failed["create_index"]["kind"] == "prerequisite"
assert failed["brin_bloom"]["kind"] == "extended"
md = open(os.path.join(art, "reports", "extended-sql-report.md"), encoding="utf-8").read()
assert "Overall: **COMPLETED-WITH-FAILURES**" in md
assert "**ddl** (failed: `sequence`)" in md
assert "**catalog_xml** (failed: `create_index`)" in md
PY
then pass; else fail "failure report JSON/Markdown assertions"; fi

ART_STRICT="$TMP_DIR/art-strict"
expect_rc 1 "live synthetic failures --strict" env DOCKER="$FAKE_DOCKER" FAKE_MODE=pass \
    FAKE_FAIL_TESTS="sequence" bash "$SCRIPT" --bin-dir "$BIN_DIR" \
    --artifacts-dir "$ART_STRICT" --strict
check_contains "$LAST_OUT" "--strict requested" "strict diagnostic"

# skipped test parsed and reported per batch.
ART_SKIP="$TMP_DIR/art-skip"
expect_rc 0 "live synthetic skip" env DOCKER="$FAKE_DOCKER" FAKE_MODE=skip \
    bash "$SCRIPT" --bin-dir "$BIN_DIR" --artifacts-dir "$ART_SKIP"
check_contains "$LAST_OUT" "harness=ok overall=completed-with-failures extended=100/0/1 prerequisite=20/0/0 total=120/0/1" "skip summary"
if python3 - "$ART_SKIP" <<'PY'
import json, os, sys
art = sys.argv[1]
j = json.load(open(os.path.join(art, "reports", "extended-sql-report.json"), encoding="utf-8"))
assert j["summary"]["harness_status"] == "ok"
assert j["summary"]["total_skipped"] == 1
t0 = j["batches"][0]["tests"][0]
assert t0["name"] == "sequence" and t0["status"] == "skip"
PY
then pass; else fail "skip report assertions"; fi

# fail-closed harness errors: missing TAP result, timeout, missing report,
# nonzero container exit, missing artifact.
ART_MISSING="$TMP_DIR/art-missing"
expect_rc 1 "missing TAP result fails closed" env DOCKER="$FAKE_DOCKER" FAKE_MODE=missing \
    bash "$SCRIPT" --bin-dir "$BIN_DIR" --artifacts-dir "$ART_MISSING"
check_contains "$LAST_OUT" "harness errors detected" "missing result diagnostic"
if python3 - "$ART_MISSING" <<'PY'
import json, os, sys
j = json.load(open(os.path.join(sys.argv[1], "reports", "extended-sql-report.json"), encoding="utf-8"))
assert j["summary"]["harness_status"] == "failed"
errs = " ".join(j["summary"]["harness_errors"])
assert "missing TAP result for requested test sequence" in errs, errs
assert j["batches"][0]["status"] == "harness_error"
PY
then pass; else fail "missing result report assertions"; fi

ART_TIMEOUT="$TMP_DIR/art-timeout"
expect_rc 1 "pg_regress timeout fails closed" env DOCKER="$FAKE_DOCKER" FAKE_MODE=timeout \
    bash "$SCRIPT" --bin-dir "$BIN_DIR" --artifacts-dir "$ART_TIMEOUT"
check_contains "$LAST_OUT" "harness errors detected" "timeout diagnostic"
if python3 - "$ART_TIMEOUT" <<'PY'
import json, os, sys
j = json.load(open(os.path.join(sys.argv[1], "reports", "extended-sql-report.json"), encoding="utf-8"))
errs = " ".join(j["summary"]["harness_errors"])
assert "timeout" in errs.lower(), errs
PY
then pass; else fail "timeout report assertions"; fi

ART_MISSREP="$TMP_DIR/art-missrep"
expect_rc 1 "missing batch report fails closed" env DOCKER="$FAKE_DOCKER" FAKE_MODE=harness_missing_report \
    bash "$SCRIPT" --bin-dir "$BIN_DIR" --artifacts-dir "$ART_MISSREP"
check_contains "$LAST_OUT" "harness errors detected" "missing report diagnostic"
check_contains "$(cat "$ART_MISSREP/reports/extended-sql-report.json" 2>/dev/null || true)" \
    "missing reports/ddl.md" "missing report error recorded"

ART_EXIT="$TMP_DIR/art-exit"
expect_rc 1 "nonzero container exit fails closed" env DOCKER="$FAKE_DOCKER" FAKE_MODE=pass \
    FAKE_DOCKER_RUN_EXIT=137 bash "$SCRIPT" --bin-dir "$BIN_DIR" --artifacts-dir "$ART_EXIT"
check_contains "$LAST_OUT" "harness errors detected" "container exit diagnostic"
check_contains "$(cat "$ART_EXIT/reports/extended-sql-report.json" 2>/dev/null || true)" \
    "container exited with rc=137" "container rc recorded"

: > "$FAKE_DOCKER_LOG"
expect_rc 1 "live missing artifact fails before docker" env DOCKER="$FAKE_DOCKER" \
    bash "$SCRIPT" --bin-dir "$TMP_DIR/missing-bin" --artifacts-dir "$TMP_DIR/art-missing-bin"
check_contains "$LAST_OUT" "bin-dir not found" "missing artifact diagnostic"
if [ -s "$FAKE_DOCKER_LOG" ]; then fail "missing artifact invoked docker"; else pass; fi

printf '%s: %s passed, %s failed\n' "$SCRIPT_NAME" "$PASSED" "$FAILED"
if [ "$FAILED" -ne 0 ]; then
    exit 1
fi
exit 0
