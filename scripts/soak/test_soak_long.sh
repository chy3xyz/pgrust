#!/usr/bin/env bash
# Offline tests for scripts/soak/soak_long.sh and
# scripts/soak/linux_container_soak.sh.
#
# Covers --help/--dry-run side-effect freedom, --status cadence/delta
# reporting, offline --collect (PASS, honest FAIL, refusal while running,
# --force, missing samples), long-soak-meta fallback, and linux_container_soak
# --status/--collect delegation. Uses temporary directories and synthetic CSV
# rows only; no server, connection, or Docker image is required.
#
# Bash 3.2 compatible. Requires python3 (used by soak_long/soak_report and to
# assert summary JSON fields).
set -euo pipefail

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd -P)
SOAK_LONG="$SCRIPT_DIR/soak_long.sh"
CONTAINER_SOAK="$SCRIPT_DIR/linux_container_soak.sh"
REPORT="$SCRIPT_DIR/soak_report.py"

usage() {
    cat <<'EOF'
Usage: test_soak_long.sh [--help]

Run offline tests for scripts/soak/soak_long.sh and
scripts/soak/linux_container_soak.sh (synthetic CSV/metadata in temp dirs;
no server, connection, or Docker needed).
Exit codes: 0 all tests passed, 1 failure, 2 usage error.
EOF
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    usage
    exit 0
fi
if [ "$#" -gt 0 ]; then
    printf '%s: error: unexpected argument: %s\n' "$SCRIPT_NAME" "$1" >&2
    usage >&2
    exit 2
fi

if ! command -v python3 >/dev/null 2>&1; then
    printf '%s: error: python3 is required for offline soak tests\n' "$SCRIPT_NAME" >&2
    exit 1
fi

for f in "$SOAK_LONG" "$CONTAINER_SOAK" "$REPORT"; do
    if [ ! -f "$f" ]; then
        printf '%s: error: missing script: %s\n' "$SCRIPT_NAME" "$f" >&2
        exit 1
    fi
done

unset PG_BIN PGHOST PGPORT PGUSER PGDATABASE PGPASSWORD PGPASSFILE
unset SOAK_COMMIT PGRUST_POOL_IDLE_TAIL PGRUST_ALLOCATOR

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-soak-long-test.XXXXXX")
TMPROOT=$(cd "$TMPROOT" && pwd -P)
trap 'rm -rf "$TMPROOT"' EXIT HUP INT TERM

OUT="$TMPROOT/stdout"
ERR="$TMPROOT/stderr"
PASS=0
FAIL=0

ok() {
    PASS=$((PASS + 1))
    printf 'ok %d - %s\n' "$PASS" "$1"
}

not_ok() {
    FAIL=$((FAIL + 1))
    printf 'not ok - %s\n' "$1" >&2
    if [ -n "${2:-}" ]; then
        printf '%s\n' "$2" >&2
    fi
}

run_capture() {
    set +e
    "$@" >"$OUT" 2>"$ERR"
    RC=$?
    set -e
}

check_rc() {
    local expected="$1" label="$2"
    if [ "$RC" -eq "$expected" ]; then
        ok "$label (rc=$RC)"
    else
        not_ok "$label: expected rc=$expected got rc=$RC" "stdout: $(cat "$OUT" 2>/dev/null) stderr: $(cat "$ERR" 2>/dev/null)"
    fi
}

check_contains() {
    local file="$1" needle="$2" label="$3"
    if grep -qF -- "$needle" "$file"; then
        ok "$label"
    else
        not_ok "$label: missing '$needle' in $file" "$(cat "$file" 2>/dev/null)"
    fi
}

check_not_contains() {
    local file="$1" needle="$2" label="$3"
    if grep -qF -- "$needle" "$file"; then
        not_ok "$label: unexpected '$needle' in $file" "$(cat "$file" 2>/dev/null)"
    else
        ok "$label"
    fi
}

CSV_HEADER='timestamp,epoch,elapsed_s,phase,target_idle,target_active,target_conns,server_alive,rss_kb,pss_kb,threads,conns_total,conns_active,conns_idle,errors_total,timeouts_total,sampler_errors_total,server_errors_total,query_cancels_total'

csv_row() {
    # timestamp epoch elapsed phase rss_kb pss_kb errors timeouts sampler server cancels
    printf '%s,%s,%s,%s,100,0,100,1,%s,%s,149,100,0,100,%s,%s,%s,%s,%s\n' \
        "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" "${11}"
}

make_meta() {
    local dir="$1" status="$2" long_only="$3"
    mkdir -p "$dir"
    if [ "$long_only" != "1" ]; then
        cat > "$dir/run-meta.json" <<'EOF'
{
  "schema": "pgrust-soak-run-meta/1",
  "target_conns": 100,
  "idle_conns": 100,
  "active_conns": 0,
  "sample_interval_s": 30,
  "max_mb_per_conn": 1.0,
  "max_slope_mb_per_hour": 1.0,
  "max_errors": 0,
  "max_timeouts": 0
}
EOF
    fi
    cat > "$dir/long-soak-meta.json" <<EOF
{
  "schema": "pgrust-long-soak-meta/1",
  "status": "$status",
  "started_at": "2026-12-22T00:00:00Z",
  "duration_requested_s": 86400,
  "target_conns": 100,
  "idle_conns": 100,
  "active_conns": 0,
  "sample_interval_s": 30,
  "checkpoint_interval_s": 300,
  "max_mb_per_conn": 1.0,
  "max_slope_mb_per_hour": 1.0,
  "max_errors": 0,
  "max_timeouts": 0,
  "driver_pid": 999999
}
EOF
}

make_samples_stable() {
    local dir="$1" gap="$2"
    mkdir -p "$dir"
    {
        printf '%s\n' "$CSV_HEADER"
        csv_row "2026-12-22T00:00:00Z" 1000 0 baseline 102400 100000 0 0 0 0 0
        csv_row "2026-12-22T00:00:30Z" 1030 30 hold 153600 150000 0 0 0 0 0
        csv_row "2026-12-22T00:01:00Z" 1060 60 hold 153600 150000 0 0 0 0 0
        csv_row "2026-12-22T00:01:30Z" 1090 90 hold 153600 150000 0 0 0 0 0
        if [ "$gap" = "1" ]; then
            csv_row "2026-12-22T00:03:30Z" 1210 210 hold 153600 150000 0 0 0 0 0
        fi
    } > "$dir/samples.csv"
}

make_samples_fail() {
    local dir="$1"
    mkdir -p "$dir"
    {
        printf '%s\n' "$CSV_HEADER"
        csv_row "2026-12-22T00:00:00Z" 1000 0 baseline 102400 100000 0 0 0 0 0
        csv_row "2026-12-22T00:00:30Z" 1030 30 hold 307200 300000 0 0 0 0 0
        csv_row "2026-12-22T00:01:00Z" 1060 60 hold 307200 300000 0 0 0 0 0
        csv_row "2026-12-22T00:01:30Z" 1090 90 hold 307200 300000 0 0 0 0 0
    } > "$dir/samples.csv"
}

# --- 1. Help output -------------------------------------------------------
run_capture bash "$SOAK_LONG" --help
check_rc 0 "soak_long.sh --help"
check_contains "$OUT" "scripts/soak/soak_long.sh --status --output-dir DIR" "soak_long help documents --status"
check_contains "$OUT" "scripts/soak/soak_long.sh --collect --output-dir DIR" "soak_long help documents --collect"

run_capture bash "$CONTAINER_SOAK" --help
check_rc 0 "linux_container_soak.sh --help"
check_contains "$OUT" "--dry-run" "linux_container help documents --dry-run"
check_contains "$OUT" "--status" "linux_container help documents --status"
check_contains "$OUT" "--collect" "linux_container help documents --collect"

# --- 2. Dry-run writes nothing and prints stable plans --------------------
CWD1="$TMPROOT/dryrun-cwd"
mkdir -p "$CWD1"
PLANNED="$TMPROOT/planned-out"
set +e
(
    cd "$CWD1" && bash "$SOAK_LONG" --dry-run \
        --duration 24h --idle-conns 5000 --active-conns 0 \
        --ramp-steps 5 --ramp-interval 15 --sample-interval 30 \
        --checkpoint-interval 300 --output-dir "$PLANNED"
) >"$OUT" 2>"$ERR"
RC=$?
set -e
check_rc 0 "soak_long.sh --dry-run"
check_contains "$OUT" "soak_long.sh plan (dry-run: no files written, no server contacted)" "soak_long dry-run plan header"
check_contains "$OUT" "connection_soak.sh plan (dry-run: no server connection, no clients started)" "soak_long dry-run delegates to connection_soak"
check_contains "$OUT" "duration: 24h (86400s); ramp=5x15s (60s); total~86460s" "soak_long dry-run resolves 24h plan"
check_contains "$OUT" "--output-dir $PLANNED" "soak_long dry-run forwards explicit output dir"
if [ ! -e "$PLANNED" ]; then
    ok "soak_long dry-run does not create output dir"
else
    not_ok "soak_long dry-run created output dir: $PLANNED"
fi
if [ -z "$(ls -A "$CWD1" 2>/dev/null)" ]; then
    ok "soak_long dry-run leaves cwd empty"
else
    not_ok "soak_long dry-run wrote into cwd" "$(ls -A "$CWD1")"
fi

CWD2="$TMPROOT/dryrun-auto-cwd"
mkdir -p "$CWD2"
set +e
(
    cd "$CWD2" && bash "$SOAK_LONG" --dry-run --duration 24h --idle-conns 5000
) >"$OUT" 2>"$ERR"
RC=$?
set -e
check_rc 0 "soak_long.sh --dry-run without --output-dir"
check_contains "$OUT" "output_dir=<auto:" "soak_long dry-run reports auto output dir"
check_not_contains "$OUT" "--output-dir ''" "soak_long dry-run does not pass an empty --output-dir"
if [ -z "$(ls -A "$CWD2" 2>/dev/null)" ]; then
    ok "soak_long auto dry-run leaves cwd empty"
else
    not_ok "soak_long auto dry-run wrote into cwd" "$(ls -A "$CWD2")"
fi

# --- 3. Invalid mode combinations -----------------------------------------
run_capture bash "$SOAK_LONG" --dry-run --status --output-dir "$TMPROOT/x"
check_rc 2 "soak_long rejects --dry-run with --status"
check_contains "$ERR" "--dry-run cannot be combined with --status/--collect" "soak_long explains dry-run/status conflict"

run_capture bash "$SOAK_LONG" --force --dry-run --duration 24h
check_rc 2 "soak_long rejects --force without --collect"
check_contains "$ERR" "--force is only valid with --collect" "soak_long explains --force conflict"

run_capture bash "$SOAK_LONG" --duration 0 --dry-run
check_rc 2 "soak_long rejects --duration 0"

run_capture bash "$SOAK_LONG" --status --output-dir "$TMPROOT/does-not-exist"
check_rc 3 "soak_long --status rejects missing output dir"
check_contains "$ERR" "output directory not found" "soak_long explains missing output dir"

NONEMPTY="$TMPROOT/nonempty-run"
mkdir -p "$NONEMPTY"
: > "$NONEMPTY/keep.txt"
run_capture bash "$SOAK_LONG" --output-dir "$NONEMPTY" --duration 1s --idle-conns 1
check_rc 3 "soak_long run mode refuses non-empty output dir before client start"
check_contains "$ERR" "refusing to reuse non-empty output directory" "soak_long explains non-empty output dir refusal"

# --- 4. linux_container_soak dry-run and delegation errors -----------------
FAKE_REPO="$TMPROOT/fake-repo"
mkdir -p "$FAKE_REPO/scripts/soak"
for f in soak_long.sh connection_soak.sh soak_report.py; do
    cp "$SCRIPT_DIR/$f" "$FAKE_REPO/scripts/soak/$f"
done
chmod +x "$FAKE_REPO/scripts/soak/soak_long.sh" "$FAKE_REPO/scripts/soak/connection_soak.sh"

DRY_RUN_DIR="$TMPROOT/container-run"
DRY_ART="$TMPROOT/missing-artifacts"
run_capture bash "$CONTAINER_SOAK" --dry-run \
    --repo-dir "$FAKE_REPO" --run-dir "$DRY_RUN_DIR" --artifact-dir "$DRY_ART" \
    --duration 24h --idle-conns 5000 --active-conns 0 \
    --ramp-steps 5 --ramp-interval 15 --sample-interval 30 \
    --checkpoint-interval 300
check_rc 0 "linux_container_soak.sh --dry-run"
check_contains "$OUT" "linux_container_soak.sh plan (dry-run: no initdb, no server started, no files written)" "linux_container dry-run header"
check_contains "$OUT" "soak_long.sh plan (dry-run: no files written, no server contacted)" "linux_container dry-run delegates to soak_long"
check_contains "$OUT" "WARNING: artifact dir missing" "linux_container dry-run warns on missing artifact dir"
if [ ! -e "$DRY_RUN_DIR" ] && [ ! -e "$DRY_ART" ]; then
    ok "linux_container dry-run creates neither run nor artifact dir"
else
    not_ok "linux_container dry-run created run/artifact dir"
fi

EMPTY_REPO="$TMPROOT/empty-repo"
mkdir -p "$EMPTY_REPO"
run_capture bash "$CONTAINER_SOAK" --dry-run --repo-dir "$EMPTY_REPO" \
    --run-dir "$TMPROOT/nope" --artifact-dir "$TMPROOT/nope-art"
check_rc 3 "linux_container_soak dry-run reports missing repo script"

run_capture bash "$CONTAINER_SOAK" --dry-run --status --repo-dir "$FAKE_REPO"
check_rc 2 "linux_container_soak rejects --dry-run with --status"
run_capture bash "$CONTAINER_SOAK" --force --dry-run --repo-dir "$FAKE_REPO"
check_rc 2 "linux_container_soak rejects --force without --collect"

# --- 5. Synthetic completed run: status + collect + honest FAIL -----------
STABLE="$TMPROOT/stable/run/soak"
make_meta "$STABLE" completed 0
make_samples_stable "$STABLE" 0

run_capture bash "$SOAK_LONG" --status --output-dir "$STABLE"
check_rc 0 "soak_long --status on completed synthetic run"
check_contains "$OUT" "meta.status=completed" "status reports meta.status"
check_contains "$OUT" "samples complete_rows=4" "status reports complete row count"
check_contains "$OUT" "cadence: expected_interval_s=30 max_gap_s=30 missed_intervals~0" "status reports clean cadence"
check_not_contains "$OUT" "WARNING: sample gap detected" "status does not warn on clean cadence"
check_contains "$OUT" "latest_delta: rss_mb_per_conn=0.5000 target=100" "status reports latest RSS delta"
check_contains "$OUT" "latest_delta: pss_mb_per_conn=0.4883 target=100" "status reports latest PSS delta"
if [ ! -e "$STABLE/summary.json" ]; then
    ok "status is read-only (no summary.json written)"
else
    not_ok "status unexpectedly wrote summary.json"
fi

run_capture bash "$SOAK_LONG" --collect --output-dir "$STABLE"
check_rc 0 "soak_long --collect PASS run"
check_contains "$OUT" "SOAK RESULT: PASS" "collect prints PASS"
if [ -f "$STABLE/summary.json" ] && [ -f "$STABLE/checkpoints/collect-snapshot.csv" ]; then
    ok "collect writes summary.json and snapshot"
else
    not_ok "collect did not write summary.json/snapshot"
fi
if python3 - "$STABLE/summary.json" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as handle:
    s = json.load(handle)
assert s["pass"] is True, s
assert s["row_count"] == 4, s
assert s["rss"]["target_conns"] == 100, s
assert abs(s["rss"]["mb_per_conn"] - 0.5) < 1e-6, s
assert s["thresholds"]["max_mb_per_conn"] == 1.0, s
PY
then
    ok "collect summary JSON uses metadata thresholds and reports expected values"
else
    not_ok "collect summary JSON assertions failed"
fi

GAP_RUN="$TMPROOT/gap/run/soak"
make_meta "$GAP_RUN" completed 0
make_samples_stable "$GAP_RUN" 1
run_capture bash "$SOAK_LONG" --status --output-dir "$GAP_RUN"
check_rc 0 "soak_long --status on gapped synthetic run"
check_contains "$OUT" "max_gap_s=120 missed_intervals~3" "status detects gap cadence"
check_contains "$OUT" "WARNING: sample gap detected" "status warns on sample gap"

FAIL_RUN="$TMPROOT/fail/run/soak"
make_meta "$FAIL_RUN" completed 0
make_samples_fail "$FAIL_RUN"
run_capture bash "$SOAK_LONG" --collect --output-dir "$FAIL_RUN"
check_rc 1 "soak_long --collect propagates honest threshold FAIL"
check_contains "$OUT" "SOAK RESULT: FAIL" "collect prints FAIL"
if python3 - "$FAIL_RUN/summary.json" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as handle:
    s = json.load(handle)
assert s["pass"] is False, s
checks = {c["name"]: c for c in s["checks"]}
assert checks["per_connection_memory"]["passed"] is False, checks
PY
then
    ok "failed summary records failed per_connection_memory check"
else
    not_ok "failed summary assertions failed"
fi

# --- 6. Running refusal, --force, missing samples -------------------------
RUNNING="$TMPROOT/running/run/soak"
make_meta "$RUNNING" running 0
make_samples_stable "$RUNNING" 0
run_capture bash "$SOAK_LONG" --collect --output-dir "$RUNNING"
check_rc 3 "collect refuses meta.status=running without --force"
check_contains "$ERR" "driver appears to be running" "collect refusal explains running state"
if [ ! -e "$RUNNING/summary.json" ]; then
    ok "refused collect did not write summary.json"
else
    not_ok "refused collect wrote summary.json"
fi
run_capture bash "$SOAK_LONG" --collect --force --output-dir "$RUNNING"
check_rc 0 "collect --force snapshots interrupted/running run"
if [ -f "$RUNNING/summary.json" ]; then
    ok "forced collect wrote summary.json"
else
    not_ok "forced collect missing summary.json"
fi

EMPTY_RUN="$TMPROOT/empty-run"
mkdir -p "$EMPTY_RUN"
run_capture bash "$SOAK_LONG" --collect --output-dir "$EMPTY_RUN"
check_rc 3 "collect rejects run dir without samples.csv"
check_contains "$ERR" "samples.csv not found" "collect explains missing samples.csv"

# --- 7. long-soak-meta fallback when run-meta.json is absent --------------
FALLBACK="$TMPROOT/fallback/run/soak"
make_meta "$FALLBACK" completed 1
make_samples_stable "$FALLBACK" 0
run_capture bash "$SOAK_LONG" --status --output-dir "$FALLBACK"
check_rc 0 "status works with long-soak-meta only"
check_contains "$OUT" "cadence: expected_interval_s=30 max_gap_s=30 missed_intervals~0" "fallback metadata supplies sample interval"
check_contains "$OUT" "latest_delta: rss_mb_per_conn=0.5000 target=100" "fallback metadata supplies target conns"
run_capture bash "$SOAK_LONG" --collect --output-dir "$FALLBACK"
check_rc 0 "collect works with long-soak-meta only"
if python3 - "$FALLBACK/summary.json" <<'PY'
import json
import sys
with open(sys.argv[1], "r", encoding="utf-8") as handle:
    s = json.load(handle)
assert s["pass"] is True, s
assert s["rss"]["target_conns"] == 100, s
assert s["thresholds"]["max_mb_per_conn"] == 1.0, s
PY
then
    ok "fallback summary uses long-soak-meta thresholds"
else
    not_ok "fallback summary assertions failed"
fi

# --- 8. linux_container_soak --status/--collect delegation ----------------
FWD_ROOT="$TMPROOT/forward-run"
FWD_RUN="$FWD_ROOT/soak"
make_meta "$FWD_RUN" completed 1
make_samples_stable "$FWD_RUN" 0
run_capture bash "$CONTAINER_SOAK" --status --repo-dir "$REPO_ROOT" --run-dir "$FWD_ROOT"
check_rc 0 "linux_container_soak --status delegates"
check_contains "$OUT" "long soak status: $FWD_RUN" "delegated status reports run path"
check_contains "$OUT" "samples complete_rows=4" "delegated status reports rows"
run_capture bash "$CONTAINER_SOAK" --collect --repo-dir "$REPO_ROOT" --run-dir "$FWD_ROOT"
check_rc 0 "linux_container_soak --collect delegates"
if [ -f "$FWD_RUN/summary.json" ]; then
    ok "delegated collect wrote summary.json"
else
    not_ok "delegated collect missing summary.json"
fi

FAIL_ROOT="$TMPROOT/fail-forward-run"
FAIL_FWD="$FAIL_ROOT/soak"
make_meta "$FAIL_FWD" completed 0
make_samples_fail "$FAIL_FWD"
run_capture bash "$CONTAINER_SOAK" --collect --repo-dir "$REPO_ROOT" --run-dir "$FAIL_ROOT"
check_rc 1 "linux_container_soak --collect propagates honest FAIL rc"

printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
exit 0
