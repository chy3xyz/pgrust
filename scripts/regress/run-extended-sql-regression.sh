#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2329
# run-extended-sql-regression.sh — deterministic, non-gating extended upstream
# SQL regression coverage lane (W212 + W216 batch2 + W221 batch3 + W225 batch4).
#
# Purpose:
#   Run a curated set of additional upstream PostgreSQL 18.6 SQL regression
#   tests that are NOT part of the 112-test policy baseline in
#   scripts/ci/linux-full-regress.sh. The 112-test policy baseline, its
#   allowlist, and scripts/regress/sql_divergence_register.json are unchanged.
#   This lane is evidence/coverage only and never edits SQL or expected files.
#
# Design:
#   - Selection is a deterministic, bounded (10-110 extended tests) plan of
#     batches across profiles: `batch1` (W212, 35 tests), `batch2` (W216, 32
#     tests), `batch3` (W221, 20 tests), `batch4` (W225, 14 tests), or the
#     default `all` (all four, 101 tests). Each batch lists extended
#     tests plus optional prerequisite tests from the 112-test baseline (for
#     server state such as create_index) and runs them in order in a fresh
#     disposable pgrust cluster. A baseline prerequisite may be reused by
#     multiple batches because each batch gets its own fresh cluster.
#   - Live mode runs the existing scripts/regress/run-sql-regression.sh inside
#     a disposable, digest-pinned postgres:18 container (no host installs).
#     Only containers created by this script are removed on exit; no broad
#     docker kill/prune is ever used.
#   - Raw per-batch results/diffs/logs are preserved under the artifacts dir;
#     JSON + Markdown reports and SHA-256 hashes are generated offline from
#     the raw artifacts. Harness errors, missing TAP results, timeouts, or
#     unexpected rc fail closed (exit 1). Test failures are reported honestly
#     and are non-gating unless --strict is passed.
#
# Bash 3.2+ compatible (macOS and Linux); no associative arrays.
#
# Exit codes: 0 help/plan/check/dry-run OK; live lane completed with harness OK
#               (even when non-gating test failures exist, unless --strict),
#             1 validation/harness/timeout/--strict failure,
#             2 usage error.

set -euo pipefail
umask 022

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
ROOT_DIR=$(cd "$SCRIPT_DIR/../.." && pwd -P)
REGRESS_DIR="$ROOT_DIR/crates/postgres-18.6-reference/src/test/regress"

# Digest-pinned postgres:18 image (same digest used by linux-full-regress.sh).
POSTGRES_IMAGE="${PGRUST_EXTENDED_POSTGRES_IMAGE:-postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579}"
PG_LIBPQ_PIN="${PGRUST_PGDG_LIBPQ_PIN:-18.7-1.pgdg13+5}"
DOCKER_BIN="${DOCKER:-docker}"
CONTAINER_PREFIX="pgrust-w212-sql-extended-$$-${RANDOM:-0}"
CONTAINER_NAME=""
CONTAINER_STARTED=0

BIN_DIR_OPT=""
ARTIFACTS_DIR_OPT=""
PLATFORM=""
CONTAINER_TIMEOUT=1800
ONLY_BATCH=""
PROFILE="all"
STRICT=0
MODE="live"

HOST_UID=$(id -u)
HOST_GID=$(id -g)

# ---------------------------------------------------------------------------
# Curated extended selection (W212 batch1 + W216 batch2 + W221 batch3). Do not add these to
# the 112 policy lane. Fields: batch|timeout_seconds|baseline_prerequisites|extended_tests
# Prerequisite tests must come from the 112-test baseline and are counted
# separately (per batch run; the same baseline prerequisite may be reused by
# different batches because each batch gets a fresh cluster). Extended tests
# must be disjoint from the 112-test baseline and from each other; the 112
# policy baseline itself is unchanged.
# ---------------------------------------------------------------------------
extended_batches_spec() {
    cat <<'EOF'
# W212 batch1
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
numa_tablespace|420||numa tablespace
EOF
}

batch_in_profile() {
    local bname="$1" profile="$2"
    case "$profile" in
        all) return 0 ;;
        batch1)
            case "$bname" in
                ddl|query|planner_json|brin|catalog) return 0 ;;
            esac
            ;;
        batch2)
            case "$bname" in
                dml|query_rules|partition|planner|catalog_xml) return 0 ;;
            esac
            ;;
        batch3)
            case "$bname" in
                numeric_window|queries_cte|security|alter_table|parallel|catalog_ts) return 0 ;;
            esac
            ;;
        batch4)
            case "$bname" in
                copy_io|copy2_lobj|plpgsql|psql|event_triggers|pubsub|numa_tablespace) return 0 ;;
            esac
            ;;
    esac
    return 1
}

# ---------------------------------------------------------------------------
# Static exclusion table for the remaining upstream corpus tests that cannot
# be selected in this lane. Fields: test_name|reason. These are disjoint from
# the 112-test baseline, the selected extended tests, and the 15 built-in
# harness exclusions in scripts/regress/run-sql-regression.sh. Together they
# account for all 233 upstream sql/*.sql files.
# ---------------------------------------------------------------------------
explicit_excluded_spec() {
    cat <<'EOF'
collate.icu.utf8|requires ICU collation provider/locale fixtures (no ICU collations in pgrust or the lane container); test is ICU-provider-specific
collate.linux.utf8|requires Linux/glibc full locale set and OS-specific collation output; non-portable environment-dependent fixture
collate.windows.win1252|Windows-only WIN1252/Visual C++/mingw collation fixture (unconditionally skips on Linux)
opr_sanity|requires C regress.so binary_coercible(oid, oid) helper from test_setup (unsupported; 14 missing-function errors, evaluated W221)
select_views|depends on create_view fixture objects (create_view is harness-excluded because it requires C regress.so interpt_pp)
EOF
}

usage() {
    cat <<'EOF'
Usage: run-extended-sql-regression.sh [options]

Run the curated extended upstream SQL regression coverage lane (W212 batch1
35 tests + W216 batch2 32 tests + W221 batch3 20 tests + W225 batch4 14 tests
= 101 additional upstream 18.6 tests outside the 112-test policy baseline)
using the existing scripts/regress/run-sql-regression.sh harness. Corpus
accounting: 112 baseline + 101 selected extended + 15 built-in harness
exclusions + 5 explicit static exclusions = 233 upstream sql/*.sql files.

Modes:
  --plan                  Validate the curated selection and print the
                          deterministic plan (batches/tests/counts). No
                          Docker, no network, no files written.
  --check                 Offline self-check: corpus files exist, 112-test
                          baseline parsed, extended selection disjoint from
                          baseline, prerequisites from baseline, no excluded
                          C regress.so/test_setup tests, explicit exclusions
                          valid/disjoint, bounded counts, and full 233-file
                          corpus accounting (112+selected+15+explicit).
  --dry-run               Validate paths/options and print the planned Docker
                          command and per-batch plan without starting Docker
                          or writing files.
  (default)               Live run in a disposable digest-pinned postgres:18
                          container. Requires --bin-dir and --artifacts-dir.
  -h, --help              Show this help and exit 0.

Live options:
  --bin-dir DIR           pgrust artifact directory containing executable
                          postgres, initdb, psql and share/postgres.bki.
                          Default: $PGRUST_BIN_DIR if set, else target/release.
  --artifacts-dir DIR     Host output directory (must be outside the repo) for
                          sql/<batch>/ raw results/diffs/logs, reports/, and
                          env/ hashes/commands/package versions.
                          Default: fresh mktemp directory under $TMPDIR.
  --postgres-image IMAGE  Digest-pinned postgres:18 image reference (must
                          include @sha256:<64 hex>). Default:
                          postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579
  --pgdg-libpq-pin VER    Exact libpq5/libpq-dev Debian version installed in
                          the disposable container with postgresql-server-dev-18
                          (default: 18.7-1.pgdg13+5).
  --platform PLATFORM     Docker --platform value (e.g. linux/arm64).
  --timeout SECONDS       Overall container watchdog timeout (default: 1800).
                          Per-batch pg_regress timeouts are fixed by the plan.
  --only-batch NAME       Run only one named planned batch (live/dry-run).
  --profile NAME          Curated selection profile: all (default: batch1 +
                          batch2 + batch3 + batch4, 101 extended tests),
                          batch1 (W212, 35 tests), batch2 (W216, 32 tests),
                          batch3 (W221, 20 tests), or batch4 (W225, 14 tests).
  --strict                Exit 1 when any extended/prerequisite test fails
                          (default: non-gating; test failures are reported but
                          only harness errors/timeouts fail closed).
  --keep                  Accepted for symmetry; artifacts dir is always kept.

Environment:
  DOCKER, PGRUST_BIN_DIR, PGRUST_EXTENDED_POSTGRES_IMAGE, PGRUST_PGDG_LIBPQ_PIN.

Reproducibility / safety:
  Expected outputs and test SQL are never modified. Only this script's own
  container is removed on exit (never broad docker kill/prune). Host packages
  are never installed. JSON/Markdown reports include per-test pass/fail/skip
  lists per batch, harness error diagnostics, raw artifact paths, and SHA-256
  hashes for all collected files.

Exit codes: 0 success/dry-run/plan/check, 1 validation/harness/timeout failure
(or test failure with --strict), 2 usage error.
EOF
}

usage_error() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    printf "Try '%s --help'.\n" "$SCRIPT_NAME" >&2
    exit 2
}

die() {
    printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
    exit 1
}

info() {
    printf '%s: %s\n' "$SCRIPT_NAME" "$*"
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage_error "option $1 requires a value"
    fi
}

is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

resolve_path() {
    local raw="$1"
    if [ -d "$raw" ]; then
        (cd "$raw" && pwd -P)
    else
        case "$raw" in
            /*) printf '%s\n' "$raw" ;;
            *) printf '%s/%s\n' "$(pwd -P)" "$raw" ;;
        esac
    fi
}

path_is_inside() {
    local child="$1" parent="$2"
    case "$child/" in
        "$parent"/*) return 0 ;;
        *) return 1 ;;
    esac
}

in_space_list() {
    local needle="$1" list="$2"
    case " $list " in
        *" $needle "*) return 0 ;;
        *) return 1 ;;
    esac
}

# Convert comma/space separated list to single-space separated.
norm_list() {
    printf '%s' "$1" | tr ',' ' ' | awk '{$1=$1; print}'
}

# ---------------------------------------------------------------------------
# Option parsing
# ---------------------------------------------------------------------------
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --plan)
            [ "$MODE" = "live" ] || usage_error "only one of --plan, --check, --dry-run may be used"
            MODE="plan"
            shift
            ;;
        --check)
            [ "$MODE" = "live" ] || usage_error "only one of --plan, --check, --dry-run may be used"
            MODE="check"
            shift
            ;;
        --dry-run)
            [ "$MODE" = "live" ] || usage_error "only one of --plan, --check, --dry-run may be used"
            MODE="dryrun"
            shift
            ;;
        --bin-dir)
            need_value "$1" "$#"
            BIN_DIR_OPT="$2"
            shift 2
            ;;
        --artifacts-dir)
            need_value "$1" "$#"
            ARTIFACTS_DIR_OPT="$2"
            shift 2
            ;;
        --postgres-image)
            need_value "$1" "$#"
            POSTGRES_IMAGE="$2"
            shift 2
            ;;
        --pgdg-libpq-pin)
            need_value "$1" "$#"
            PG_LIBPQ_PIN="$2"
            shift 2
            ;;
        --platform)
            need_value "$1" "$#"
            PLATFORM="$2"
            shift 2
            ;;
        --timeout)
            need_value "$1" "$#"
            is_uint "$2" || usage_error "--timeout must be a positive integer"
            [ "$2" -gt 0 ] || usage_error "--timeout must be a positive integer"
            CONTAINER_TIMEOUT="$2"
            shift 2
            ;;
        --only-batch)
            need_value "$1" "$#"
            ONLY_BATCH="$2"
            shift 2
            ;;
        --profile)
            need_value "$1" "$#"
            PROFILE="$2"
            shift 2
            ;;
        --strict)
            STRICT=1
            shift
            ;;
        --keep)
            shift
            ;;
        --)
            shift
            if [ "$#" -gt 0 ]; then
                usage_error "unexpected argument: $1"
            fi
            ;;
        *)
            usage_error "unknown argument: $1"
            ;;
    esac
done

# ---------------------------------------------------------------------------
# Selection validation (offline; no Docker, no writes)
# ---------------------------------------------------------------------------
case "$PROFILE" in
    all|batch1|batch2|batch3|batch4) ;;
    *) usage_error "--profile must be one of all, batch1, batch2, batch3, batch4 (got '$PROFILE')" ;;
esac
BASELINE_SPACE=""
BASELINE_COUNT=0
VALIDATION_FAILED=0
VALIDATION_ERRORS=""
EXTENDED_COUNT=0
ALL_EXTENDED_COUNT=0
PREREQ_COUNT=0
TOTAL_REQUESTED=0
BATCH_COUNT=0
PLAN_LINES=""
EXCLUDED_COUNT=0
CORPUS_COUNT=0
ACCOUNTED_COUNT=0
BUILTIN_EXCLUDED_COUNT=15

validation_error() {
    VALIDATION_FAILED=1
    if [ -z "$VALIDATION_ERRORS" ]; then
        VALIDATION_ERRORS="$1"
    else
        VALIDATION_ERRORS="$VALIDATION_ERRORS; $1"
    fi
    printf '%s: validation error: %s\n' "$SCRIPT_NAME" "$1" >&2
}

load_baseline() {
    local regress_ci="$ROOT_DIR/scripts/ci/linux-full-regress.sh"
    [ -f "$regress_ci" ] || {
        validation_error "cannot read 112-test baseline from $regress_ci"
        return 0
    }
    local raw
    raw=$(awk '
        /^sql_batches_spec\(\)/ { infn=1; next }
        infn && /^}/ { infn=0; next }
        infn && /\|/ {
            line=$0
            sub(/^[ \t]+/, "", line)
            n=split(line, f, "|")
            if (n >= 3) {
                m=split(f[3], a, ",")
                for (i = 1; i <= m; i++) {
                    gsub(/[ \t]/, "", a[i])
                    if (a[i] != "") print a[i]
                }
            }
        }
    ' "$regress_ci" | sort -u | awk 'NF { printf "%s ", $0 }')
    BASELINE_SPACE="$raw"
    BASELINE_COUNT=$(printf '%s' "$BASELINE_SPACE" | wc -w | tr -d '[:space:]')
    if [ "$BASELINE_COUNT" -ne 112 ]; then
        validation_error "expected 112 unique baseline tests from scripts/ci/linux-full-regress.sh, parsed $BASELINE_COUNT"
    fi
}

is_builtin_excluded() {
    case "$1" in
        test_setup|alter_generic|compression_pglz|conversion|create_function_c|create_type|create_view|encoding|foreign_data|indirect_toast|lock|misc_functions|misc|triggers|type_sanity)
            return 0
            ;;
    esac
    return 1
}

validate_selection() {
    load_baseline
    if [ ! -d "$REGRESS_DIR/sql" ] || [ ! -d "$REGRESS_DIR/expected" ]; then
        validation_error "vendored regression corpus not found at $REGRESS_DIR"
    fi

    local seen_ext=" " seen_batches=" " selected_batches=" " seen_excluded=" "
    local line bname btimeout bprereq bextrest
    local ext_list prereq_list t name_count prereq_runs
    local seen_batch_prereq
    BATCH_COUNT=0
    EXTENDED_COUNT=0
    ALL_EXTENDED_COUNT=0
    PREREQ_COUNT=0
    EXCLUDED_COUNT=0
    PLAN_LINES=""

    while IFS= read -r line; do
        case "$line" in
            ''|'#'*) continue ;;
        esac
        bname=${line%%|*}
        rest=${line#*|}
        btimeout=${rest%%|*}
        rest=${rest#*|}
        bprereq=${rest%%|*}
        bextrest=${rest#*|}
        if [ "$rest" = "$bprereq" ]; then
            validation_error "malformed batch spec line (expected name|timeout|prereq|tests): $line"
            continue
        fi
        case "$bname" in
            *[!A-Za-z0-9_-]*|'')
                validation_error "invalid batch name '$bname'"
                continue
                ;;
        esac
        if in_space_list "$bname" "$seen_batches"; then
            validation_error "duplicate batch name '$bname'"
        fi
        seen_batches="$seen_batches$bname "
        if ! is_uint "$btimeout" || [ "$btimeout" -le 0 ]; then
            validation_error "batch $bname has invalid timeout '$btimeout'"
        fi
        prereq_list=$(norm_list "$bprereq")
        ext_list=$(norm_list "$bextrest")
        if [ -z "$ext_list" ]; then
            validation_error "batch $bname has no extended tests"
        fi

        prereq_runs=0
        seen_batch_prereq=" "
        for t in $prereq_list; do
            prereq_runs=$((prereq_runs + 1))
            if is_builtin_excluded "$t"; then
                validation_error "batch $bname prerequisite '$t' is excluded by the harness (C regress.so/test_setup)"
            fi
            if ! in_space_list "$t" "$BASELINE_SPACE"; then
                validation_error "batch $bname prerequisite '$t' is not in the 112-test baseline"
            fi
            if in_space_list "$t" "$seen_batch_prereq"; then
                validation_error "duplicate prerequisite test '$t' in batch $bname"
            fi
            seen_batch_prereq="$seen_batch_prereq$t "
            if [ ! -f "$REGRESS_DIR/sql/$t.sql" ] || [ ! -f "$REGRESS_DIR/expected/$t.out" ]; then
                validation_error "unknown prerequisite test '$t' (missing sql/expected files)"
            fi
        done

        name_count=0
        for t in $ext_list; do
            name_count=$((name_count + 1))
            ALL_EXTENDED_COUNT=$((ALL_EXTENDED_COUNT + 1))
            if is_builtin_excluded "$t"; then
                validation_error "batch $bname extended test '$t' is excluded by the harness (C regress.so/test_setup)"
            fi
            if in_space_list "$t" "$BASELINE_SPACE"; then
                validation_error "batch $bname extended test '$t' overlaps the 112-test baseline"
            fi
            if in_space_list "$t" "$seen_ext"; then
                validation_error "duplicate extended test '$t'"
            fi
            if in_space_list "$t" "$prereq_list"; then
                validation_error "batch $bname test '$t' is both prerequisite and extended"
            fi
            seen_ext="$seen_ext$t "
            if [ ! -f "$REGRESS_DIR/sql/$t.sql" ] || [ ! -f "$REGRESS_DIR/expected/$t.out" ]; then
                validation_error "unknown extended test '$t' (missing sql/expected files)"
            fi
        done
        if [ "$name_count" -gt 20 ]; then
            validation_error "batch $bname has $name_count extended tests (max 20)"
        fi
        if batch_in_profile "$bname" "$PROFILE"; then
            BATCH_COUNT=$((BATCH_COUNT + 1))
            EXTENDED_COUNT=$((EXTENDED_COUNT + name_count))
            PREREQ_COUNT=$((PREREQ_COUNT + prereq_runs))
            selected_batches="$selected_batches$bname "
            PLAN_LINES="${PLAN_LINES}batch ${bname} timeout=${btimeout} prerequisites=${prereq_list:-none} extended=${ext_list}
"
        fi
    done <<EOF
$(extended_batches_spec)
EOF

    # Validate the explicit exclusion table and corpus accounting.
    local exline exname exreason
    while IFS= read -r exline; do
        case "$exline" in
            ''|'#'*) continue ;;
        esac
        exname=${exline%%|*}
        exreason=${exline#*|}
        if [ "$exname" = "$exline" ] || [ -z "$exname" ] || [ -z "$exreason" ]; then
            validation_error "malformed explicit exclusion line (expected name|reason): $exline"
            continue
        fi
        if in_space_list "$exname" "$seen_excluded"; then
            validation_error "duplicate explicit excluded test '$exname'"
        fi
        seen_excluded="$seen_excluded$exname "
        if is_builtin_excluded "$exname"; then
            validation_error "explicit excluded test '$exname' overlaps built-in harness exclusions"
        fi
        if in_space_list "$exname" "$BASELINE_SPACE"; then
            validation_error "explicit excluded test '$exname' overlaps the 112-test baseline"
        fi
        if in_space_list "$exname" "$seen_ext"; then
            validation_error "explicit excluded test '$exname' is also an extended test"
        fi
        if [ ! -f "$REGRESS_DIR/sql/$exname.sql" ] || [ ! -f "$REGRESS_DIR/expected/$exname.out" ]; then
            validation_error "unknown explicit excluded test '$exname' (missing sql/expected files)"
        fi
        EXCLUDED_COUNT=$((EXCLUDED_COUNT + 1))
    done <<EOF
$(explicit_excluded_spec)
EOF

    CORPUS_COUNT=0
    if [ -d "$REGRESS_DIR/sql" ]; then
        CORPUS_COUNT=$(find "$REGRESS_DIR/sql" -maxdepth 1 -type f -name '*.sql' | wc -l | tr -d '[:space:]')
    fi
    ACCOUNTED_COUNT=$((BASELINE_COUNT + ALL_EXTENDED_COUNT + BUILTIN_EXCLUDED_COUNT + EXCLUDED_COUNT))
    if [ "$CORPUS_COUNT" -ne 233 ]; then
        validation_error "expected 233 upstream sql/*.sql corpus files, found $CORPUS_COUNT"
    fi
    if [ "$ACCOUNTED_COUNT" -ne "$CORPUS_COUNT" ]; then
        validation_error "corpus accounting mismatch: baseline $BASELINE_COUNT + extended $ALL_EXTENDED_COUNT + builtin-excluded $BUILTIN_EXCLUDED_COUNT + explicit-excluded $EXCLUDED_COUNT = $ACCOUNTED_COUNT, expected $CORPUS_COUNT"
    fi

    TOTAL_REQUESTED=$((EXTENDED_COUNT + PREREQ_COUNT))
    if [ "$BATCH_COUNT" -lt 1 ]; then
        validation_error "profile '$PROFILE' selected no batches"
    fi
    if [ "$EXTENDED_COUNT" -lt 10 ] || [ "$EXTENDED_COUNT" -gt 110 ]; then
        validation_error "extended test count $EXTENDED_COUNT outside bounded range 10..110"
    fi
    if [ "$TOTAL_REQUESTED" -gt 130 ]; then
        validation_error "total requested tests $TOTAL_REQUESTED exceeds bound 130"
    fi
    if [ -n "$ONLY_BATCH" ] && ! in_space_list "$ONLY_BATCH" "$selected_batches"; then
        validation_error "--only-batch '$ONLY_BATCH' is not a planned batch in profile '$PROFILE'"
    fi
}

print_plan() {
    printf 'extended_sql_plan=v2\n'
    printf 'profile=%s\n' "$PROFILE"
    printf 'baseline_tests=%s\n' "$BASELINE_COUNT"
    printf 'batches=%s\n' "$BATCH_COUNT"
    printf 'extended_tests=%s\n' "$EXTENDED_COUNT"
    printf 'prerequisite_tests=%s\n' "$PREREQ_COUNT"
    printf 'total_requested_tests=%s\n' "$TOTAL_REQUESTED"
    printf 'extended_count_bounds=10..110\n'
    printf 'corpus_tests=%s\n' "$CORPUS_COUNT"
    printf 'harness_excluded_tests=%s\n' "$BUILTIN_EXCLUDED_COUNT"
    printf 'explicit_excluded_tests=%s\n' "$EXCLUDED_COUNT"
    printf 'accounted_corpus_tests=%s\n' "$ACCOUNTED_COUNT"
    printf 'corpus=%s\n' "$REGRESS_DIR"
    if [ -n "$ONLY_BATCH" ]; then
        printf 'selected_batch=%s\n' "$ONLY_BATCH"
    fi
    printf '%s' "$PLAN_LINES"
}

validate_selection
if [ "$VALIDATION_FAILED" -ne 0 ]; then
    if [ "$MODE" = "plan" ] || [ "$MODE" = "check" ]; then
        exit 1
    fi
    die "selection validation failed: $VALIDATION_ERRORS"
fi

case "$POSTGRES_IMAGE" in
    *@sha256:????????????????????????????????????????????????????????????????)
        ;;
    *) usage_error "--postgres-image must be digest-pinned with @sha256:<64 hex> (got '$POSTGRES_IMAGE')" ;;
esac
if [ -n "$PLATFORM" ]; then
    case "$PLATFORM" in
        linux/amd64|linux/arm64) ;;
        *) usage_error "--platform must be linux/amd64 or linux/arm64 (got '$PLATFORM')" ;;
    esac
fi

if [ "$MODE" = "plan" ]; then
    print_plan
    exit 0
fi

if [ "$MODE" = "check" ]; then
    # Also confirm the harness script and base corpus exist.
    [ -f "$SCRIPT_DIR/run-sql-regression.sh" ] || validation_error "missing $SCRIPT_DIR/run-sql-regression.sh"
    [ -f "$REGRESS_DIR/pg_regress.c" ] || validation_error "missing $REGRESS_DIR/pg_regress.c"
    if [ "$VALIDATION_FAILED" -ne 0 ]; then
        exit 1
    fi
    printf '%s: check OK: profile %s: %s batches, %s extended tests, %s baseline prerequisite run(s), %s total requested; corpus accounting %s/%s (%s baseline + %s extended-selected + %s harness-excluded + %s explicit-excluded; 112-test policy baseline unchanged)\n' \
        "$SCRIPT_NAME" "$PROFILE" "$BATCH_COUNT" "$EXTENDED_COUNT" "$PREREQ_COUNT" "$TOTAL_REQUESTED" "$ACCOUNTED_COUNT" "$CORPUS_COUNT" "$BASELINE_COUNT" "$ALL_EXTENDED_COUNT" "$BUILTIN_EXCLUDED_COUNT" "$EXCLUDED_COUNT"
    exit 0
fi

# ---------------------------------------------------------------------------
# Path resolution
# ---------------------------------------------------------------------------
BIN_DIR_RAW="$BIN_DIR_OPT"
if [ -z "$BIN_DIR_RAW" ]; then
    BIN_DIR_RAW="${PGRUST_BIN_DIR:-$ROOT_DIR/target/release}"
fi
BIN_DIR=$(resolve_path "$BIN_DIR_RAW")

if [ -n "$ARTIFACTS_DIR_OPT" ]; then
    ARTIFACTS_DIR=$(resolve_path "$ARTIFACTS_DIR_OPT")
    if path_is_inside "$ARTIFACTS_DIR" "$ROOT_DIR"; then
        usage_error "--artifacts-dir must be outside the repository (got $ARTIFACTS_DIR)"
    fi
else
    TMP_BASE="${TMPDIR:-/tmp}"
    TMP_BASE="${TMP_BASE%/}"
    if [ "$MODE" = "dryrun" ]; then
        ARTIFACTS_DIR="$TMP_BASE/pgrust-sql-extended.<mktemp>"
    else
        ARTIFACTS_DIR=$(mktemp -d "$TMP_BASE/pgrust-sql-extended.XXXXXX") || die "cannot create temporary artifacts directory"
        info "using temporary artifacts directory: $ARTIFACTS_DIR"
    fi
fi

ARTIFACT_MISSING=""
if [ ! -d "$BIN_DIR" ]; then
    ARTIFACT_MISSING="bin-dir not found: $BIN_DIR"
elif [ ! -x "$BIN_DIR/postgres" ] || [ ! -x "$BIN_DIR/initdb" ] || [ ! -x "$BIN_DIR/psql" ] || [ ! -f "$BIN_DIR/share/postgres.bki" ]; then
    ARTIFACT_MISSING="pgrust artifact incomplete in $BIN_DIR (need executable postgres/initdb/psql and share/postgres.bki)"
fi

selected_batches_spec() {
    local line bname
    while IFS= read -r line; do
        case "$line" in
            ''|'#'*) continue ;;
        esac
        bname=${line%%|*}
        if ! batch_in_profile "$bname" "$PROFILE"; then
            continue
        fi
        if [ -n "$ONLY_BATCH" ] && [ "$bname" != "$ONLY_BATCH" ]; then
            continue
        fi
        printf '%s\n' "$line"
    done <<EOF
$(extended_batches_spec)
EOF
}

# ---------------------------------------------------------------------------
# Container script (runs in disposable postgres:18 image; uses existing
# scripts/regress/run-sql-regression.sh per batch).
# ---------------------------------------------------------------------------
extended_container_script() {
    cat <<'EOS'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
mkdir -p /out/sql /out/reports /out/env /tmp/pgrust-ext-sql
chmod 0777 /out /out/sql /out/reports /out/env /tmp/pgrust-ext-sql 2>/dev/null || true

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  build-essential postgresql-server-dev-18 python3 procps
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  libselinux1-dev libzstd-dev liblz4-dev libxslt1-dev libxml2-dev \
  libpam0g-dev libkrb5-dev zlib1g-dev libreadline-dev libnuma-dev libssl-dev
# Same PG18 libpq pin as linux-full-regress.sh (postgresql-server-dev-18 can
# otherwise pull a newer libpq from trixie-pgdg).
DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades --no-install-recommends \
  "libpq5=${PG_LIBPQ_PIN}" "libpq-dev=${PG_LIBPQ_PIN}"

{
  printf 'image=%s\n' "${POSTGRES_IMAGE_LABEL:-unknown}"
  printf 'libpq_pin=%s\n' "$PG_LIBPQ_PIN"
  cat /etc/os-release 2>/dev/null || true
  uname -a
  printf 'pg_config='; /usr/lib/postgresql/18/bin/pg_config --version 2>&1 || true
  printf 'psql='; /usr/lib/postgresql/18/bin/psql --version 2>&1 || true
  printf 'gcc='; gcc --version 2>&1 | head -n 1 || true
  printf 'packages:\n'
  dpkg-query -W -f='  ${Package}=${Version}\n' \
    build-essential postgresql-server-dev-18 libpq5 libpq-dev gcc python3 procps \
    libssl-dev libreadline-dev zlib1g-dev 2>/dev/null || true
} > /out/env/container-env.txt

{
  printf 'postgres='; /artifacts/postgres --version 2>&1 || true
  printf 'initdb='; /artifacts/initdb --version 2>&1 || true
  printf 'psql='; /artifacts/psql --version 2>&1 || true
} > /out/env/pgrust-versions.txt

cat > /tmp/pgrust-ext-run.sh <<'RUNB'
set -uo pipefail
cd /repo
while IFS='|' read -r bname btimeout bprereq bext; do
  [ -n "${bname:-}" ] || continue
  case "$bname" in \#*) continue ;; esac
  tests=$(printf '%s %s' "$bprereq" "$bext" | tr ',' ' ' | awk '{$1=$1; print}')
  mkdir -p "/tmp/pgrust-ext-sql/$bname" "/out/sql/$bname" "/out/reports"
  bash scripts/regress/run-sql-regression.sh \
    --bin-dir /artifacts \
    --pg-bin /usr/lib/postgresql/18/bin \
    --tests "$tests" \
    --timeout "$btimeout" \
    --work-dir "/tmp/pgrust-ext-sql/$bname" \
    --report "/out/reports/$bname.md" \
    >"/out/sql/$bname/run.out" 2>&1
  rc=$?
  printf '%s\n' "$rc" > "/out/sql/$bname/exit_code"
  cp -f "/tmp/pgrust-ext-sql/$bname/out/regression.diffs" "/out/sql/$bname/regression.diffs" 2>/dev/null || true
  cp -f "/tmp/pgrust-ext-sql/$bname/out/regression.out" "/out/sql/$bname/regression.out" 2>/dev/null || true
  cp -R "/tmp/pgrust-ext-sql/$bname/out/results" "/out/sql/$bname/results" 2>/dev/null || true
  for f in pg_regress.log server.log setup.log initdb.log pg_regress-build.log; do
    cp -f "/tmp/pgrust-ext-sql/$bname/logs/$f" "/out/sql/$bname/$f" 2>/dev/null || true
  done
  printf 'batch %s rc=%s\n' "$bname" "$rc"
done < /out/env/batches.tsv
exit 0
RUNB
chmod 0755 /tmp/pgrust-ext-run.sh
set +e
su -s /bin/bash postgres -c 'bash /tmp/pgrust-ext-run.sh'
rc=$?
set -e
chown -R "${HOST_UID:-0}:${HOST_GID:-0}" /out 2>/dev/null || true
exit "$rc"
EOS
}

print_docker_command() {
    local args_desc
    args_desc="run --rm --name ${CONTAINER_PREFIX}-run"
    if [ -n "$PLATFORM" ]; then
        args_desc="$args_desc --platform $PLATFORM"
    fi
    args_desc="$args_desc -v $ROOT_DIR:/repo:ro -v $BIN_DIR:/artifacts:ro -v $ARTIFACTS_DIR:/out:rw"
    args_desc="$args_desc -e HOST_UID=$HOST_UID -e HOST_GID=$HOST_GID -e PG_LIBPQ_PIN=$PG_LIBPQ_PIN"
    args_desc="$args_desc -e POSTGRES_IMAGE_LABEL=$POSTGRES_IMAGE"
    printf 'planned docker command (dry-run):\n'
    printf '  %s %s %s bash -c <inline extended container script>\n' "$DOCKER_BIN" "$args_desc" "$POSTGRES_IMAGE"
    printf 'planned batches (from curated selection):\n'
    selected_batches_spec | while IFS='|' read -r bname btimeout bprereq bext; do
        [ -n "$bname" ] || continue
        prereq_disp=$(norm_list "$bprereq")
        ext_disp=$(norm_list "$bext")
        printf '  - %s: timeout=%ss prerequisites=%s extended=%s\n' \
            "$bname" "$btimeout" "${prereq_disp:-none}" "$ext_disp"
    done
    printf 'planned steps (no Docker started, no files written):\n'
    printf '  1. install build-essential postgresql-server-dev-18 and pinned libpq %s in disposable container\n' "$PG_LIBPQ_PIN"
    printf '  2. for each batch invoke existing scripts/regress/run-sql-regression.sh with fresh cluster\n'
    printf '  3. collect raw results/diffs/logs under %s/sql/<batch>/ and reports under %s/reports/\n' "$ARTIFACTS_DIR" "$ARTIFACTS_DIR"
    printf '  4. generate JSON+Markdown report with per-test status and SHA-256 hashes\n'
}

if [ "$MODE" = "dryrun" ]; then
    printf '%s resolved configuration:\n' "$SCRIPT_NAME"
    printf '  repo_dir=%s\n' "$ROOT_DIR"
    printf '  bin_dir=%s\n' "$BIN_DIR"
    printf '  artifacts_dir=%s\n' "$ARTIFACTS_DIR"
    printf '  postgres_image=%s\n' "$POSTGRES_IMAGE"
    printf '  pgdg_libpq_pin=%s\n' "$PG_LIBPQ_PIN"
    printf '  platform=%s\n' "${PLATFORM:-<host default>}"
    printf '  container_timeout=%ss\n' "$CONTAINER_TIMEOUT"
    printf '  profile=%s\n' "$PROFILE"
    printf '  batches=%s extended_tests=%s prerequisite_tests=%s total_requested=%s\n' \
        "$BATCH_COUNT" "$EXTENDED_COUNT" "$PREREQ_COUNT" "$TOTAL_REQUESTED"
    printf '  strict=%s\n' "$STRICT"
    if [ -n "$ONLY_BATCH" ]; then
        printf '  only_batch=%s\n' "$ONLY_BATCH"
    fi
    if [ -n "$ARTIFACT_MISSING" ]; then
        printf '  artifact_prerequisite_warning=%s\n' "$ARTIFACT_MISSING"
    else
        printf '  artifact_prerequisites=OK\n'
    fi
    print_docker_command
    exit 0
fi

# ---------------------------------------------------------------------------
# Live mode preflight
# ---------------------------------------------------------------------------
if [ -n "$ARTIFACT_MISSING" ]; then
    die "$ARTIFACT_MISSING"
fi
if ! command -v "$DOCKER_BIN" >/dev/null 2>&1 && [ ! -x "$DOCKER_BIN" ]; then
    die "docker executable not found: $DOCKER_BIN"
fi
if ! "$DOCKER_BIN" version >/dev/null 2>&1; then
    die "docker daemon is not usable via '$DOCKER_BIN version'"
fi

sha256_file() {
    local f="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$f" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$f" | awk '{print $1}'
    else
        python3 - "$f" <<'PY'
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], 'rb') as fh:
    for chunk in iter(lambda: fh.read(1024 * 1024), b''):
        h.update(chunk)
print(h.hexdigest())
PY
    fi
}

# ---------------------------------------------------------------------------
# Prepare artifacts dir and metadata
# ---------------------------------------------------------------------------
mkdir -p "$ARTIFACTS_DIR"
ARTIFACTS_DIR=$(cd "$ARTIFACTS_DIR" && pwd -P)
rm -rf "$ARTIFACTS_DIR/sql" "$ARTIFACTS_DIR/reports" "$ARTIFACTS_DIR/env"
mkdir -p "$ARTIFACTS_DIR/sql" "$ARTIFACTS_DIR/reports" "$ARTIFACTS_DIR/env" "$ARTIFACTS_DIR/logs"
chmod 0777 "$ARTIFACTS_DIR/sql" "$ARTIFACTS_DIR/reports" "$ARTIFACTS_DIR/env" 2>/dev/null || true

selected_batches_spec > "$ARTIFACTS_DIR/env/batches.tsv"
chmod 0644 "$ARTIFACTS_DIR/env/batches.tsv"
explicit_excluded_spec > "$ARTIFACTS_DIR/env/excluded-tests.tsv"
chmod 0644 "$ARTIFACTS_DIR/env/excluded-tests.tsv"
print_plan > "$ARTIFACTS_DIR/env/plan.txt"

{
    printf 'generated_utc=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf 'script=%s\n' "$0"
    printf 'repo_dir=%s\n' "$ROOT_DIR"
    printf 'bin_dir=%s\n' "$BIN_DIR"
    printf 'artifacts_dir=%s\n' "$ARTIFACTS_DIR"
    printf 'postgres_image=%s\n' "$POSTGRES_IMAGE"
    printf 'pgdg_libpq_pin=%s\n' "$PG_LIBPQ_PIN"
    printf 'platform=%s\n' "${PLATFORM:-<host default>}"
    printf 'container_timeout=%ss\n' "$CONTAINER_TIMEOUT"
    printf 'profile=%s\n' "$PROFILE"
    printf 'host_uname=%s\n' "$(uname -a)"
    printf 'host_uid=%s\n' "$HOST_UID"
    printf 'host_gid=%s\n' "$HOST_GID"
    printf 'docker_version=%s\n' "$("$DOCKER_BIN" version --format '{{.Server.Version}} {{.Server.Arch}}' 2>&1 | head -n 1 || true)"
    printf 'batches=%s\n' "$BATCH_COUNT"
    printf 'extended_tests=%s\n' "$EXTENDED_COUNT"
    printf 'prerequisite_tests=%s\n' "$PREREQ_COUNT"
    printf 'total_requested_tests=%s\n' "$TOTAL_REQUESTED"
    printf 'corpus_tests=%s\n' "$CORPUS_COUNT"
    printf 'harness_excluded_tests=%s\n' "$BUILTIN_EXCLUDED_COUNT"
    printf 'explicit_excluded_tests=%s\n' "$EXCLUDED_COUNT"
    printf 'accounted_corpus_tests=%s\n' "$ACCOUNTED_COUNT"
    printf 'strict=%s\n' "$STRICT"
    printf 'only_batch=%s\n' "${ONLY_BATCH:-<all>}"
} > "$ARTIFACTS_DIR/env/env.txt"

# Artifact hashes (binaries + share manifest).
{
    printf '%s  %s\n' "$(sha256_file "$BIN_DIR/postgres")" "postgres"
    printf '%s  %s\n' "$(sha256_file "$BIN_DIR/initdb")" "initdb"
    printf '%s  %s\n' "$(sha256_file "$BIN_DIR/psql")" "psql"
    printf '%s  %s\n' "$(sha256_file "$BIN_DIR/share/postgres.bki")" "share/postgres.bki"
} > "$ARTIFACTS_DIR/env/artifact-sha256.txt"

if command -v find >/dev/null 2>&1; then
    (
        cd "$BIN_DIR"
        find share -type f -print | LC_ALL=C sort | while IFS= read -r rel; do
            printf '%s  %s\n' "$(sha256_file "$BIN_DIR/$rel")" "$rel"
        done
    ) > "$ARTIFACTS_DIR/env/share-sha256.txt"
    sha256_file "$ARTIFACTS_DIR/env/share-sha256.txt" > "$ARTIFACTS_DIR/env/share-manifest-sha256.txt"
    printf 'share_files=%s\n' "$(wc -l < "$ARTIFACTS_DIR/env/share-sha256.txt" | tr -d '[:space:]')" >> "$ARTIFACTS_DIR/env/env.txt"
fi

extended_container_script > "$ARTIFACTS_DIR/env/container-script.sh"
chmod 0644 "$ARTIFACTS_DIR/env/container-script.sh"

{
    printf 'cd %s\n' "$ROOT_DIR"
    printf 'DOCKER=%s bash scripts/regress/run-extended-sql-regression.sh \\\n' "$DOCKER_BIN"
    printf '  --bin-dir %s \\\n' "$BIN_DIR"
    printf '  --artifacts-dir %s \\\n' "$ARTIFACTS_DIR"
    printf '  --postgres-image %s \\\n' "$POSTGRES_IMAGE"
    printf '  --pgdg-libpq-pin %s \\\n' "$PG_LIBPQ_PIN"
    printf '  --profile %s \\\n' "$PROFILE"
    if [ -n "$PLATFORM" ]; then
        printf '  --platform %s \\\n' "$PLATFORM"
    fi
    printf '  --timeout %s \\\n' "$CONTAINER_TIMEOUT"
    if [ -n "$ONLY_BATCH" ]; then
        printf '  --only-batch %s \\\n' "$ONLY_BATCH"
    fi
    if [ "$STRICT" -eq 1 ]; then
        printf '  --strict \\\n'
    fi
    printf '  # plan: %s batches, %s extended + %s baseline prerequisite tests\n' \
        "$BATCH_COUNT" "$EXTENDED_COUNT" "$PREREQ_COUNT"
} > "$ARTIFACTS_DIR/env/commands.txt"

# ---------------------------------------------------------------------------
# Run disposable container with host-side watchdog
# ---------------------------------------------------------------------------
cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    set +e
    if [ "${CONTAINER_STARTED:-0}" -eq 1 ] && [ -n "${CONTAINER_NAME:-}" ]; then
        "$DOCKER_BIN" rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

run_container_with_timeout() {
    local secs="$1" logfile="$2"
    shift 2
    "$@" >"$logfile" 2>&1 &
    local pid=$!
    local start now
    start=$(date +%s)
    while kill -0 "$pid" 2>/dev/null; do
        now=$(date +%s)
        if [ $((now - start)) -ge "$secs" ]; then
            printf '%s: error: container watchdog timed out after %ss; removing only %s\n' \
                "$SCRIPT_NAME" "$secs" "$CONTAINER_NAME" >&2
            "$DOCKER_BIN" rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
            sleep 1
            kill -TERM "$pid" 2>/dev/null || true
            sleep 1
            kill -KILL "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 124
        fi
        sleep 1
    done
    wait "$pid"
}

CONTAINER_NAME="${CONTAINER_PREFIX}-run"
ARGS=(
    run --rm --name "$CONTAINER_NAME"
    --label pgrust.w212.sql-extended=1
    -v "$ROOT_DIR:/repo:ro"
    -v "$BIN_DIR:/artifacts:ro"
    -v "$ARTIFACTS_DIR:/out:rw"
    -e "HOST_UID=$HOST_UID"
    -e "HOST_GID=$HOST_GID"
    -e "PG_LIBPQ_PIN=$PG_LIBPQ_PIN"
    -e "POSTGRES_IMAGE_LABEL=$POSTGRES_IMAGE"
)
if [ -n "$PLATFORM" ]; then
    ARGS=(--platform "$PLATFORM" "${ARGS[@]}")
fi

info "running extended SQL regression batches in $POSTGRES_IMAGE against $BIN_DIR"
CONTAINER_STARTED=1
set +e
run_container_with_timeout "$CONTAINER_TIMEOUT" "$ARTIFACTS_DIR/logs/docker-run.log" \
    "$DOCKER_BIN" "${ARGS[@]}" "$POSTGRES_IMAGE" bash -c "$(extended_container_script)"
DOCKER_RC=$?
set -e
CONTAINER_STARTED=0
printf '%s\n' "$DOCKER_RC" > "$ARTIFACTS_DIR/env/docker-exit-code.txt"
if [ "$DOCKER_RC" -eq 124 ]; then
    info "container watchdog timed out (rc=124); generating fail-closed report"
elif [ "$DOCKER_RC" -ne 0 ]; then
    info "container exited rc=$DOCKER_RC; generating report from preserved raw artifacts"
else
    info "container completed rc=0; generating report from raw artifacts"
fi

# ---------------------------------------------------------------------------
# Offline report generation/parsing (JSON + Markdown + hashes). Fails closed
# on missing TAP results, unexpected tests/results, timeouts, or harness errors.
# ---------------------------------------------------------------------------
set +e
python3 - "$ARTIFACTS_DIR" "$STRICT" "$DOCKER_RC" "$ONLY_BATCH" <<'PY'
import datetime
import hashlib
import json
import os
import re
import sys

artifacts_dir = os.path.abspath(sys.argv[1])
strict = sys.argv[2] == "1"
docker_rc = int(sys.argv[3])
only_batch = sys.argv[4]

batches_tsv = os.path.join(artifacts_dir, "env", "batches.tsv")
env_txt = os.path.join(artifacts_dir, "env", "env.txt")
specs = []
harness_errors = []
with open(batches_tsv, "r", encoding="utf-8") as fh:
    for raw in fh:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split("|")
        if len(parts) != 4:
            harness_errors.append("malformed batches.tsv line: %r" % raw.rstrip("\n"))
            continue
        name, timeout_s, prereq, ext = parts
        prereq_list = prereq.replace(",", " ").split()
        ext_list = ext.replace(",", " ").split()
        specs.append({
            "name": name,
            "timeout": int(timeout_s),
            "prerequisites": prereq_list,
            "extended_tests": ext_list,
            "requested_tests": prereq_list + ext_list,
        })

env = {}
if os.path.exists(env_txt):
    with open(env_txt, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            if "=" in line:
                k, v = line.rstrip("\n").split("=", 1)
                env[k] = v

artifact_hashes = {}
artifact_sha_path = os.path.join(artifacts_dir, "env", "artifact-sha256.txt")
if os.path.exists(artifact_sha_path):
    with open(artifact_sha_path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            m = re.match(r"^([0-9a-f]{64})\s+(.+)$", line.strip())
            if m:
                artifact_hashes[m.group(2)] = m.group(1)

tap_re = re.compile(r"^(ok|not ok)\s+(\d+)\s+-\s+([A-Za-z0-9_.-]+)(.*)$")
plan_re = re.compile(r"^1\.\.(\d+)\s*$")
summary_re = re.compile(r":\s*(PASS|FAIL):\s*(\d+)\s+passed,\s*(\d+)\s+failed,\s*(\d+)\s+skipped")

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

batches_report = []
total_pass = total_fail = total_skip = 0
ext_pass = ext_fail = ext_skip = 0
pre_pass = pre_fail = pre_skip = 0

if docker_rc == 124:
    harness_errors.append("container watchdog timeout (rc=124)")
elif docker_rc != 0:
    harness_errors.append("container exited with rc=%s" % docker_rc)

for spec in specs:
    name = spec["name"]
    bdir = os.path.join(artifacts_dir, "sql", name)
    report_md = os.path.join(artifacts_dir, "reports", name + ".md")
    berrors = []
    exit_code = None
    exit_path = os.path.join(bdir, "exit_code")
    if os.path.exists(exit_path):
        try:
            exit_code = int(open(exit_path, "r", encoding="utf-8").read().strip())
        except Exception:
            berrors.append("unparseable exit_code file")
    else:
        berrors.append("missing sql/%s/exit_code" % name)

    run_out_path = os.path.join(bdir, "run.out")
    run_out = ""
    if os.path.exists(run_out_path):
        run_out = open(run_out_path, "r", encoding="utf-8", errors="replace").read()
    else:
        berrors.append("missing sql/%s/run.out" % name)

    if not os.path.exists(report_md):
        berrors.append("missing reports/%s.md from run-sql-regression.sh" % name)

    if exit_code not in (0, 1):
        if exit_code == 124:
            berrors.append("pg_regress timeout (exit_code=124)")
        elif exit_code is not None:
            berrors.append("unexpected run-sql-regression exit_code=%s" % exit_code)

    for pat in [
        r"failed to compile pg_regress",
        r"prerequisites failed",
        r"test_setup\.sql did not create",
        r"server exited during startup",
        r"server not ready within",
        r"pg_regress timed out after",
        r"no runnable tests remain",
        r"did not produce",
        r"failed to write report",
    ]:
        if re.search(pat, run_out):
            berrors.append("run.out contains harness error: %s" % pat)

    if "pg_regress exit code: `124`" in (open(report_md, "r", encoding="utf-8", errors="replace").read() if os.path.exists(report_md) else ""):
        berrors.append("report records pg_regress exit code 124 (timeout)")

    requested = spec["requested_tests"]
    tap = {}
    plan_count = None
    log_path = os.path.join(bdir, "pg_regress.log")
    if os.path.exists(log_path):
        with open(log_path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.rstrip("\r\n")
                pm = plan_re.match(line)
                if pm:
                    plan_count = int(pm.group(1))
                    continue
                tm = tap_re.match(line)
                if tm:
                    status = "pass" if tm.group(1) == "ok" else "fail"
                    if re.search(r"#\s*SKIP", tm.group(4) or "", re.IGNORECASE):
                        status = "skip"
                    tname = tm.group(3)
                    if tname in tap:
                        berrors.append("duplicate TAP result for %s" % tname)
                    tap[tname] = status
    else:
        berrors.append("missing sql/%s/pg_regress.log" % name)

    if plan_count is None:
        berrors.append("missing pg_regress TAP plan line (1..N)")
    elif plan_count != len(requested):
        berrors.append("pg_regress TAP plan count %s != requested %s" % (plan_count, len(requested)))

    for t in requested:
        if t not in tap:
            berrors.append("missing TAP result for requested test %s" % t)
    for t in tap:
        if t not in requested:
            berrors.append("unexpected TAP result for unrequested test %s" % t)

    skipped_from_harness = []
    if os.path.exists(report_md):
        mdtext = open(report_md, "r", encoding="utf-8", errors="replace").read()
        in_skip = False
        for line in mdtext.splitlines():
            if line.strip().startswith("## Excluded / skipped tests"):
                in_skip = True
                continue
            if in_skip:
                if line.startswith("## "):
                    in_skip = False
                    continue
                m = re.match(r"^- `([^`]+)`:\s*(.*)$", line.strip())
                if m:
                    skipped_from_harness.append((m.group(1), m.group(2)))
    for sname, _reason in skipped_from_harness:
        if sname in tap:
            tap[sname] = "skip"
        else:
            berrors.append("harness skipped requested test %s" % sname)

    # Cross-check run.out summary counts (the summary is not always the last
    # line: run-sql-regression.sh prints diffs/artifacts-retained lines after).
    if run_out:
        sm = None
        for ln in reversed(run_out.splitlines()):
            sm = summary_re.search(ln)
            if sm:
                break
        if sm:
            rp, rf, rs = int(sm.group(2)), int(sm.group(3)), int(sm.group(4))
            tap_pass = sum(1 for v in tap.values() if v == "pass")
            tap_fail = sum(1 for v in tap.values() if v == "fail")
            if rp != tap_pass or rf != tap_fail:
                berrors.append("run.out summary (%s/%s) disagrees with TAP results (%s/%s)" % (rp, rf, tap_pass, tap_fail))
            if rs > 0 and not skipped_from_harness:
                berrors.append("run.out reports %s skipped test(s) not accounted for" % rs)
        else:
            berrors.append("run.out final summary line missing or unparseable")

    results_dir = os.path.join(bdir, "results")
    if not os.path.isdir(results_dir):
        berrors.append("missing sql/%s/results directory" % name)
    else:
        for t in requested:
            if not os.path.isfile(os.path.join(results_dir, t + ".out")):
                berrors.append("missing raw result file results/%s.out" % t)

    diffs_path = os.path.join(bdir, "regression.diffs")
    any_fail = any(v == "fail" for v in tap.values())
    if any_fail:
        if not os.path.exists(diffs_path) or os.path.getsize(diffs_path) == 0:
            berrors.append("test failures present but regression.diffs missing/empty")

    tests_report = []
    bp = bf = bs = 0
    ext_set = set(spec["extended_tests"])
    for t in requested:
        kin = "extended" if t in ext_set else "prerequisite"
        st = tap.get(t, "harness_error")
        if st == "pass":
            bp += 1
        elif st == "fail":
            bf += 1
        elif st == "skip":
            bs += 1
        tests_report.append({
            "name": t,
            "kind": kin,
            "status": st,
            "result_file": "sql/%s/results/%s.out" % (name, t) if os.path.exists(os.path.join(results_dir, t + ".out")) else None,
            "diff_file": "sql/%s/regression.diffs" % name if st == "fail" and os.path.exists(diffs_path) else None,
        })
    for t in spec["requested_tests"]:
        kind = "extended" if t in ext_set else "prerequisite"
        if t in tap:
            if kind == "extended":
                if tap[t] == "pass": ext_pass += 1
                elif tap[t] == "fail": ext_fail += 1
                else: ext_skip += 1
            else:
                if tap[t] == "pass": pre_pass += 1
                elif tap[t] == "fail": pre_fail += 1
                else: pre_skip += 1
    total_pass += bp
    total_fail += bf
    total_skip += bs
    batch_status = "ok" if not berrors else "harness_error"
    batches_report.append({
        "name": name,
        "timeout": spec["timeout"],
        "prerequisites": spec["prerequisites"],
        "extended_tests": spec["extended_tests"],
        "requested_tests": requested,
        "status": batch_status,
        "exit_code": exit_code,
        "pass_count": bp,
        "fail_count": bf,
        "skip_count": bs,
        "tests": tests_report,
        "files": {
            "run_out": "sql/%s/run.out" % name,
            "pg_regress_log": "sql/%s/pg_regress.log" % name,
            "regression_diffs": "sql/%s/regression.diffs" % name if os.path.exists(diffs_path) else None,
            "results_dir": "sql/%s/results" % name if os.path.isdir(results_dir) else None,
            "report": "reports/%s.md" % name if os.path.exists(report_md) else None,
        },
        "harness_errors": berrors,
    })
    for e in berrors:
        harness_errors.append("%s: %s" % (name, e))

all_hashes = {}
for sub in ("env", "reports", "sql"):
    root = os.path.join(artifacts_dir, sub)
    if not os.path.isdir(root):
        continue
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for fn in sorted(filenames):
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, artifacts_dir)
            try:
                all_hashes[rel] = sha256_file(full)
            except OSError as exc:
                harness_errors.append("cannot hash %s: %s" % (rel, exc))

generated_at = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
harness_ok = len(harness_errors) == 0
overall = "harness-failed" if not harness_ok else ("clean" if total_fail == 0 and total_skip == 0 else "completed-with-failures")
report = {
    "schema": "pgrust-sql-extended-report/v1",
    "generated_at": generated_at,
    "lane": "extended-sql-regression",
    "gating": False,
    "policy_baseline_tests": 112,
    "policy_baseline_unchanged": True,
    "selection": {
        "profile": env.get("profile", "all"),
        "batches": len(specs),
        "extended_tests": sum(len(s["extended_tests"]) for s in specs),
        "prerequisite_tests": sum(len(s["prerequisites"]) for s in specs),
        "total_requested_tests": sum(len(s["requested_tests"]) for s in specs),
    },
    "environment": {
        "image": env.get("postgres_image", ""),
        "pgdg_libpq_pin": env.get("pgdg_libpq_pin", ""),
        "platform": env.get("platform", ""),
        "bin_dir": env.get("bin_dir", ""),
        "repo_dir": env.get("repo_dir", ""),
        "host_uname": env.get("host_uname", ""),
        "docker_version": env.get("docker_version", ""),
        "artifact_sha256": artifact_hashes,
        "share_manifest_sha256": (
            open(os.path.join(artifacts_dir, "env", "share-manifest-sha256.txt"), "r", encoding="utf-8").read().strip()
            if os.path.exists(os.path.join(artifacts_dir, "env", "share-manifest-sha256.txt")) else ""
        ),
    },
    "summary": {
        "harness_status": "ok" if harness_ok else "failed",
        "overall": overall,
        "extended_passed": ext_pass,
        "extended_failed": ext_fail,
        "extended_skipped": ext_skip,
        "prerequisite_passed": pre_pass,
        "prerequisite_failed": pre_fail,
        "prerequisite_skipped": pre_skip,
        "total_passed": total_pass,
        "total_failed": total_fail,
        "total_skipped": total_skip,
        "harness_errors": harness_errors,
    },
    "batches": batches_report,
    "hashes": dict(sorted(all_hashes.items())),
}

reports_dir = os.path.join(artifacts_dir, "reports")
os.makedirs(reports_dir, exist_ok=True)
json_path = os.path.join(reports_dir, "extended-sql-report.json")
md_path = os.path.join(reports_dir, "extended-sql-report.md")
with open(json_path, "w", encoding="utf-8") as fh:
    json.dump(report, fh, indent=2, sort_keys=False)
    fh.write("\n")

md = []
md.append("# Extended upstream SQL regression results (pgrust, non-gating)")
md.append("")
md.append("- Overall: **%s**" % overall.upper())
md.append("- Harness status: **%s**" % report["summary"]["harness_status"].upper())
md.append("- Generated (UTC): %s" % generated_at)
md.append("- Lane: `extended-sql-regression` (non-gating, W212/W216/W221/W225); 112-test policy baseline/repository register unchanged")
md.append("- Selection profile: `%s`" % env.get("profile", "all"))
md.append("- Image: `%s` (pgrust artifact: `%s`)" % (env.get("postgres_image", "?"), env.get("bin_dir", "?")))
md.append("- Selection: %s batches, %s extended tests + %s baseline prerequisite tests = %s requested" % (
    len(specs),
    report["selection"]["extended_tests"],
    report["selection"]["prerequisite_tests"],
    report["selection"]["total_requested_tests"],
))
md.append("- Totals: extended %s pass / %s fail / %s skip; prerequisite %s pass / %s fail / %s skip; all %s pass / %s fail / %s skip" % (
    ext_pass, ext_fail, ext_skip, pre_pass, pre_fail, pre_skip, total_pass, total_fail, total_skip))
md.append("- Artifact SHA-256: %s" % ", ".join("%s=%s" % (k, v) for k, v in sorted(artifact_hashes.items())))
md.append("- Reports: `reports/extended-sql-report.json`, `reports/extended-sql-report.md`; raw batch data under `sql/<batch>/`")
md.append("")
md.append("## Batch summary")
md.append("")
md.append("| Batch | Extended | Prereq | Requested | Pass | Fail | Skip | Status | Report |")
md.append("|---|---:|---:|---:|---:|---:|---:|---|---|")
for b in batches_report:
    md.append("| %s | %s | %s | %s | %s | %s | %s | %s | %s |" % (
        b["name"], len(b["extended_tests"]), len(b["prerequisites"]), len(b["requested_tests"]),
        b["pass_count"], b["fail_count"], b["skip_count"], b["status"],
        ("`%s`" % b["files"]["report"]) if b["files"]["report"] else "missing"))
md.append("")
md.append("## Per-batch results")
for b in batches_report:
    md.append("")
    md.append("### Batch `%s` (timeout %ss, status %s)" % (b["name"], b["timeout"], b["status"]))
    md.append("")
    md.append("- Prerequisites: %s" % (", ".join("`%s`" % x for x in b["prerequisites"]) or "none"))
    md.append("- Extended tests: %s" % (", ".join("`%s`" % x for x in b["extended_tests"]) or "none"))
    md.append("- Files: `sql/%s/` (run.out, exit_code, pg_regress.log, regression.diffs, results/, server/setup logs), report `reports/%s.md`" % (b["name"], b["name"]))
    if b["harness_errors"]:
        md.append("- Harness errors: %s" % "; ".join(b["harness_errors"]))
    md.append("")
    md.append("| Test | Kind | Status | Result file | Diff |")
    md.append("|---|---|---|---|---|")
    for t in b["tests"]:
        md.append("| `%s` | %s | %s | %s | %s |" % (
            t["name"], t["kind"], t["status"],
            ("`%s`" % t["result_file"]) if t["result_file"] else "-",
            ("`%s`" % t["diff_file"]) if t["diff_file"] else "-"))
md.append("")
md.append("## Failures (raw diff locations)")
md.append("")
any_failure_row = False
for b in batches_report:
    failed = [t for t in b["tests"] if t["status"] == "fail"]
    if not failed:
        continue
    any_failure_row = True
    md.append("- **%s** (failed: %s): `sql/%s/regression.diffs`, results under `sql/%s/results/`" % (
        b["name"], ", ".join("`%s`" % t["name"] for t in failed), b["name"], b["name"]))
if not any_failure_row:
    md.append("- none")
md.append("")
md.append("## Harness errors")
md.append("")
if harness_errors:
    for e in harness_errors:
        md.append("- %s" % e)
else:
    md.append("- none")
md.append("")
md.append("## File hashes (SHA-256)")
md.append("")
md.append("| Path | SHA-256 |")
md.append("|---|---|")
for rel, digest in sorted(all_hashes.items()):
    md.append("| `%s` | `%s` |" % (rel, digest))
md.append("")
with open(md_path, "w", encoding="utf-8") as fh:
    fh.write("\n".join(md))

print("extended-sql-report: harness=%s overall=%s extended=%s/%s/%s prerequisite=%s/%s/%s total=%s/%s/%s" % (
    report["summary"]["harness_status"], overall,
    ext_pass, ext_fail, ext_skip, pre_pass, pre_fail, pre_skip,
    total_pass, total_fail, total_skip))

if not harness_ok:
    sys.exit(10)
if strict and total_fail > 0:
    sys.exit(11)
sys.exit(0)
PY
REPORT_RC=$?
set -e

if [ "$REPORT_RC" -eq 10 ]; then
    printf '%s: FAIL: harness errors detected; see %s/reports/extended-sql-report.md\n' \
        "$SCRIPT_NAME" "$ARTIFACTS_DIR" >&2
    exit 1
elif [ "$REPORT_RC" -eq 11 ]; then
    printf '%s: FAIL: --strict requested and extended/prerequisite test failures exist; see %s/reports/extended-sql-report.md\n' \
        "$SCRIPT_NAME" "$ARTIFACTS_DIR" >&2
    exit 1
elif [ "$REPORT_RC" -ne 0 ]; then
    die "report generation failed (rc=$REPORT_RC)"
fi

info "reports written: $ARTIFACTS_DIR/reports/extended-sql-report.md and .json"
info "raw batch results/diffs: $ARTIFACTS_DIR/sql/"
exit 0
