#!/usr/bin/env bash
# test_bench_gate.sh — offline self-tests for scripts/bench/bench_gate.sh.
#
# Uses synthetic raw-run fixtures (no Docker, no PostgreSQL server) to test
# help/dry-run/check modes, report schema/correctness, raw/timed checksum
# tamper rejection, baseline validation/comparison, report-only vs enforced
# regression, noise and absolute-floor handling, incomparable hardware,
# history append-only, and fail-closed errors.
#
# Bash 3.2 compatible; shellcheck-clean. Exit 0 iff all cases pass.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
GATE="$SCRIPT_DIR/bench_gate.sh"
REPORT_PY="$SCRIPT_DIR/bench_gate_report.py"
FIXTURE_PY="$SCRIPT_DIR/test_bench_gate_fixtures.py"
EXPECTED="$ROOT/benchmarks/queries/expected-checksums.json"
EXPECTED_DIR="$ROOT/benchmarks/queries/expected-results"

PASS=0
FAIL=0
FAILED_NAMES=""
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-bench-gate-test.XXXXXX" 2>/dev/null || mktemp -d /tmp/pgrust-bench-gate-test.XXXXXX)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

pass() {
    PASS=$((PASS + 1))
    echo "ok $PASS - $1"
}

fail() {
    FAIL=$((FAIL + 1))
    FAILED_NAMES="$FAILED_NAMES $1"
    echo "not ok - $1" >&2
    if [ -f "$TMP/last.out" ]; then
        sed 's/^/  | /' "$TMP/last.out" | tail -n 25 >&2 || true
    fi
}

LAST_OUT="$TMP/last.out"
LAST_RC=0
run_capture() {
    : > "$LAST_OUT"
    set +e
    "$@" >"$LAST_OUT" 2>&1
    LAST_RC=$?
    set -e
}

check_rc() {
    local name="$1" expected="$2"
    if [ "$LAST_RC" -eq "$expected" ]; then
        pass "$name"
    else
        fail "$name (rc=$LAST_RC expected=$expected)"
    fi
}

out_contains() {
    local name="$1" needle="$2"
    if grep -Fq -- "$needle" "$LAST_OUT"; then
        pass "$name"
    else
        fail "$name (output missing: $needle)"
    fi
}

py_assert() {
    local name="$1"
    shift
    if python3 - "$@" >/dev/null 2>&1; then
        pass "$name"
    else
        fail "$name"
        python3 - "$@" >&2 2>&1 || true
    fi
}

# ---- stub artifact fixture ------------------------------------------------
ART="$TMP/artifact"
mkdir -p "$ART/bin/share"
for b in postgres initdb psql; do
    printf '#!/bin/sh\necho stub-%s\n' "$b" > "$ART/bin/$b"
    chmod +x "$ART/bin/$b"
done
printf 'stub bki\n' > "$ART/bin/share/postgres.bki"
cat > "$ART/BUILD_INFO.json" <<'EOF'
{"name":"pgrust","version":"0.4-beta","commit":"test-commit-0001","target":"aarch64-unknown-linux-gnu","profile":"fast-profile","features":"default","dirty":false}
EOF
chmod -R a+rX "$ART"

make_raw() {
    local name="$1" mode="$2"
    python3 "$FIXTURE_PY" \
        --raw-dir "$TMP/raw-$name" \
        --artifact-dir "$ART" \
        --expected-checksums "$EXPECTED" \
        --expected-results-dir "$EXPECTED_DIR" \
        --iterations 3 --warmup 1 --transactions 500 --mode "$mode"
}

run_fixture() {
    local raw="$1" ev="$2"
    shift 2
    run_capture bash "$GATE" --from-raw "$raw" --artifact-dir "$ART" \
        --evidence-dir "$ev" --iterations 3 --warmup 1 --transactions 500 "$@"
}

# ---- 1. help / check / dry-run --------------------------------------------
run_capture bash "$GATE" --help
check_rc "help exits 0" 0
out_contains "help documents --artifact-dir" "--artifact-dir"
out_contains "help documents --dry-run" "--dry-run"
out_contains "help documents --from-raw" "--from-raw"
out_contains "help documents --require-baseline" "--require-baseline"
out_contains "help states baseline limits" "NOT a universal"

run_capture bash "$GATE" --check
check_rc "check offline without artifact exits 0" 0
out_contains "check prints OK" "check OK"

run_capture bash "$GATE" --check --artifact-dir "$ART"
check_rc "check with valid artifact exits 0" 0
out_contains "check validates artifact" "artifact check OK"

run_capture bash "$GATE" --check --artifact-dir "$TMP/no-such-artifact"
if [ "$LAST_RC" -ne 0 ]; then pass "check rejects missing artifact"; else fail "check rejects missing artifact"; fi

run_capture bash "$GATE" --check --docker-image postgres:18
check_rc "unpinned docker image is usage error" 2
out_contains "unpinned image message" "digest-pinned"

run_capture bash "$GATE" --dry-run --artifact-dir "$ART" --evidence-dir "$TMP/dry-evidence"
check_rc "dry-run exits 0" 0
out_contains "dry-run lists --network none" "--network none"
out_contains "dry-run lists --user postgres" "--user postgres"
out_contains "dry-run lists digest-pinned image" "postgres@sha256:5bf055c7"
out_contains "dry-run says no files written" "no files written"
if [ ! -e "$TMP/dry-evidence" ]; then pass "dry-run writes no evidence dir"; else fail "dry-run writes no evidence dir"; fi

# ---- 2. normal report / deterministic schema ------------------------------
make_raw normal normal
run_fixture "$TMP/raw-normal" "$TMP/ev-normal"
check_rc "from-raw normal run passes" 0
if [ -f "$TMP/ev-normal/report.json" ] && [ -f "$TMP/ev-normal/report.md" ]; then
    pass "report.json and report.md written"
else
    fail "report.json and report.md written"
fi
py_assert "report schema/correctness/metrics complete" "$TMP/ev-normal/report.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
assert r["report_type"] == "pgrust-bench-gate-report-v1"
assert r["schema_version"] == 1
assert r["run"]["status"] == "pass", r["run"]
assert r["run"]["reasons"] == []
assert r["correctness"]["ok"] is True
assert r["correctness"]["failed_transactions"] == 0
assert r["environment"]["container"]["arch"] == "aarch64"
assert r["artifact"]["primary_sha256"]
assert r["config"]["docker_network"] == "none"
for w in ("analytics_columnar", "analytics_heap", "oltp"):
    assert r["workloads"][w]["status"] == "ok", w
for w in ("analytics_columnar", "analytics_heap"):
    q = r["workloads"][w]["queries"]["q01_scan_window"]
    for k in ("min", "avg", "p50", "p95", "p99", "max", "stdev", "cv_pct", "samples"):
        assert k in q, (w, k)
    c = r["correctness"]["queries"][w]["q01_scan_window"]
    assert c["digest_ok"] and c["raw_ok"] and c["rows_ok"] and c["timed_output_ok"] and c["times_ok"], c
o = r["workloads"]["oltp"]
for k in ("throughput_tps", "latency_avg_ms", "latency_p50_ms", "latency_p95_ms", "latency_p99_ms"):
    assert k in o, k
    assert "p99" in o[k]
# Top-level keys are sorted for deterministic output.
raw_text = open(sys.argv[1], encoding="utf-8").read()
assert raw_text.endswith("\n")
assert list(r.keys()) == sorted(r.keys())
PY

make_raw normal2 normal
run_fixture "$TMP/raw-normal2" "$TMP/ev-normal2"
check_rc "second identical from-raw run passes" 0
py_assert "report deterministic sections match across repeats" "$TMP/ev-normal/report.json" "$TMP/ev-normal2/report.json" <<'PY'
import json, sys
a = json.load(open(sys.argv[1]))
b = json.load(open(sys.argv[2]))
for k in ("workloads", "correctness", "artifact", "config", "source", "environment"):
    assert a[k] == b[k], k
PY

# ---- 3. baseline emit / compare -------------------------------------------
run_capture python3 "$REPORT_PY" emit-baseline --report "$TMP/ev-normal/report.json" \
    --out "$TMP/baseline.json" --name test-smoke --notes "local test fixture"
check_rc "emit-baseline from passing report exits 0" 0
py_assert "emitted baseline schema and checksums" "$TMP/baseline.json" "$EXPECTED" <<'PY'
import json, sys
b = json.load(open(sys.argv[1]))
exp = json.load(open(sys.argv[2]))
assert b["kind"] == "pgrust-bench-gate-baseline-v1"
assert b["status"] == "local-observed-reference"
assert b["workload"]["queries"]["q01_scan_window"]["result_sha256"] == exp["queries"]["q01_scan_window"]["result_sha256"]
assert b["environment"]["artifact_primary_sha256"]
PY

run_fixture "$TMP/raw-normal" "$TMP/ev-base-match" --baseline "$TMP/baseline.json" --require-baseline
check_rc "matching baseline passes" 0
py_assert "matching baseline comparison report fields" "$TMP/ev-base-match/report.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
c = r["comparison"]
assert c["baseline"]["provided"] is True
assert c["baseline"]["comparable"] is True
assert c["baseline"]["checksums_ok"] is True
assert c["regressions"] == []
assert c["enforced_failures"] == []
assert c["ok"] is True
PY

# ---- 4. regression report-only / enforced / floors / noise / hardware -----
make_raw slow slow
run_fixture "$TMP/raw-slow" "$TMP/ev-slow-report" --baseline "$TMP/baseline.json"
check_rc "slow candidate with default report-only passes" 0
py_assert "slow report-only records regression warning" "$TMP/ev-slow-report/report.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
assert r["run"]["status"] == "pass"
assert r["comparison"]["regressions"], r["comparison"]
assert r["comparison"]["enforced_failures"] == []
assert any(e["verdict"] == "regression-report-only" for e in r["comparison"]["regressions"])
assert any("report-only" in w for w in r["run"]["warnings"])
PY

run_fixture "$TMP/raw-slow" "$TMP/ev-slow-enforce" --baseline "$TMP/baseline.json" --enforce-regression
check_rc "slow candidate with --enforce-regression fails" 1
py_assert "enforced regression report fails closed" "$TMP/ev-slow-enforce/report.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
assert r["run"]["status"] == "fail"
assert r["comparison"]["enforced_failures"]
assert r["comparison"]["ok"] is False
assert any("performance regression" in m for m in r["run"]["reasons"])
PY

run_fixture "$TMP/raw-slow" "$TMP/ev-slow-floor" --baseline "$TMP/baseline.json" --enforce-regression \
    --latency-floor-ms 1000 --p95-floor-ms 1000
check_rc "absolute floor avoids sub-floor regression fail" 0
py_assert "floor suppresses regression flags" "$TMP/ev-slow-floor/report.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
assert r["run"]["status"] == "pass"
assert r["comparison"]["regressions"] == []
assert r["comparison"]["enforced_failures"] == []
PY

make_raw noisy noisy
run_fixture "$TMP/raw-noisy" "$TMP/ev-noisy" --baseline "$TMP/baseline.json" --enforce-regression
check_rc "noisy candidate is skipped (not failed)" 0
py_assert "noisy verdicts and warnings recorded" "$TMP/ev-noisy/report.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
assert r["run"]["status"] == "pass"
assert any(e["verdict"] == "inconclusive-noisy" for e in r["comparison"]["results"])
assert any("noisy comparison skipped" in w for w in r["run"]["warnings"])
assert r["comparison"]["enforced_failures"] == []
PY

cp "$TMP/baseline.json" "$TMP/baseline-x86.json"
python3 - "$TMP/baseline-x86.json" <<'PY'
import json, sys
p = sys.argv[1]
b = json.load(open(p))
b["environment"]["container_arch"] = "x86_64"
json.dump(b, open(p, "w"), indent=2, sort_keys=True)
PY
run_fixture "$TMP/raw-slow" "$TMP/ev-incomparable" --baseline "$TMP/baseline-x86.json" --enforce-regression
check_rc "incomparable hardware skips performance fail" 0
py_assert "incomparable hardware reported" "$TMP/ev-incomparable/report.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
assert r["run"]["status"] == "pass"
assert r["comparison"]["baseline"]["comparable"] is False
assert r["comparison"]["baseline"]["incomparable_reasons"]
assert any(e["verdict"] == "skipped-incomparable" for e in r["comparison"]["results"])
assert any("incomparable" in w for w in r["run"]["warnings"])
PY

# ---- 5. tamper / failure rejection ----------------------------------------
for mode in tamper_result_file tamper_results_digest tamper_rows tamper_times tamper_timed_output tamper_fixture missing_query_result missing_workload runner_fail timeout_failure failed_tx; do
    make_raw "$mode" "$mode"
    run_fixture "$TMP/raw-$mode" "$TMP/ev-$mode"
    if [ "$LAST_RC" -eq 1 ]; then
        pass "fail-closed on $mode"
    else
        fail "fail-closed on $mode (rc=$LAST_RC expected=1)"
    fi
    py_assert "$mode writes failed report" "$TMP/ev-$mode/report.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
assert r["run"]["status"] == "fail"
assert r["run"]["reasons"], r["run"]
PY
done

# ---- 6. baseline validation / require-baseline / artifact errors ----------
printf '{not json\n' > "$TMP/bad-baseline.json"
run_capture bash "$GATE" --check --baseline "$TMP/bad-baseline.json"
if [ "$LAST_RC" -ne 0 ]; then pass "check rejects malformed baseline"; else fail "check rejects malformed baseline"; fi
out_contains "malformed baseline error" "invalid JSON"

run_fixture "$TMP/raw-normal" "$TMP/ev-bad-baseline" --baseline "$TMP/bad-baseline.json" --require-baseline
if [ "$LAST_RC" -ne 0 ]; then pass "run rejects malformed required baseline before Docker"; else fail "run rejects malformed required baseline before Docker"; fi

run_fixture "$TMP/raw-normal" "$TMP/ev-missing-baseline" --baseline "$TMP/no-baseline.json" --require-baseline
if [ "$LAST_RC" -ne 0 ]; then pass "require-baseline fails on missing file"; else fail "require-baseline fails on missing file"; fi

cp "$TMP/baseline.json" "$TMP/baseline-bad-checksum.json"
python3 - "$TMP/baseline-bad-checksum.json" <<'PY'
import json, sys
p = sys.argv[1]
b = json.load(open(p))
b["workload"]["queries"]["q01_scan_window"]["result_sha256"] = "0" * 64
json.dump(b, open(p, "w"), indent=2, sort_keys=True)
PY
run_fixture "$TMP/raw-normal" "$TMP/ev-bad-checksum" --baseline "$TMP/baseline-bad-checksum.json"
if [ "$LAST_RC" -ne 0 ]; then pass "baseline checksum mismatch fails closed"; else fail "baseline checksum mismatch fails closed"; fi

cp "$TMP/baseline.json" "$TMP/baseline-bad-scale.json"
python3 - "$TMP/baseline-bad-scale.json" <<'PY'
import json, sys
p = sys.argv[1]
b = json.load(open(p))
b["workload"]["scale"] = 2
json.dump(b, open(p, "w"), indent=2, sort_keys=True)
PY
run_fixture "$TMP/raw-normal" "$TMP/ev-bad-scale" --baseline "$TMP/baseline-bad-scale.json"
if [ "$LAST_RC" -ne 0 ]; then pass "baseline workload mismatch fails closed"; else fail "baseline workload mismatch fails closed"; fi

cp "$TMP/baseline.json" "$TMP/baseline-bad-kind.json"
python3 - "$TMP/baseline-bad-kind.json" <<'PY'
import json, sys
p = sys.argv[1]
b = json.load(open(p))
b["kind"] = "wrong-kind"
json.dump(b, open(p, "w"), indent=2, sort_keys=True)
PY
run_fixture "$TMP/raw-normal" "$TMP/ev-bad-kind" --baseline "$TMP/baseline-bad-kind.json"
if [ "$LAST_RC" -ne 0 ]; then pass "baseline wrong kind fails closed"; else fail "baseline wrong kind fails closed"; fi

# Artifact hash cross-check (container-reported hash must match host artifact).
make_raw hash-mismatch normal
python3 - "$TMP/raw-hash-mismatch/runner.env" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
lines = []
for line in s.splitlines():
    if line.startswith("ARTIFACT_POSTGRES_SHA256="):
        line = "ARTIFACT_POSTGRES_SHA256=" + "0" * 64
    lines.append(line)
open(p, "w", encoding="utf-8").write("\n".join(lines) + "\n")
PY
run_fixture "$TMP/raw-hash-mismatch" "$TMP/ev-hash-mismatch"
check_rc "artifact hash mismatch fails" 1
py_assert "artifact hash mismatch reason" "$TMP/ev-hash-mismatch/report.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
assert r["run"]["status"] == "fail"
assert any("artifact hash mismatch" in m for m in r["run"]["reasons"]), r["run"]["reasons"]
PY

# ---- 7. history append-only / evidence guard / asset tamper --------------
: > "$TMP/history.jsonl"
run_fixture "$TMP/raw-normal" "$TMP/ev-hist1" --history "$TMP/history.jsonl"
check_rc "history run 1 passes" 0
FIRST_LINE="$(head -n 1 "$TMP/history.jsonl")"
run_fixture "$TMP/raw-normal" "$TMP/ev-hist2" --history "$TMP/history.jsonl"
check_rc "history run 2 passes" 0
if [ "$(wc -l < "$TMP/history.jsonl" | tr -d ' ')" = "2" ] && [ "$(head -n 1 "$TMP/history.jsonl")" = "$FIRST_LINE" ]; then
    pass "history is append-only (2 lines, first unchanged)"
else
    fail "history is append-only"
fi
py_assert "history records valid JSON and hashes" "$TMP/history.jsonl" "$TMP/ev-hist1/report.json" <<'PY'
import hashlib, json, sys
lines = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert len(lines) == 2
for rec in lines:
    for k in ("run_id", "generated_at_utc", "status", "source_commit", "artifact_primary_sha256", "report_sha256"):
        assert k in rec, k
assert lines[0]["status"] == "pass"
assert hashlib.sha256(open(sys.argv[2], "rb").read()).hexdigest() == lines[0]["report_sha256"]
PY

mkdir -p "$TMP/ev-nonempty"
printf 'existing\n' > "$TMP/ev-nonempty/file.txt"
run_fixture "$TMP/raw-normal" "$TMP/ev-nonempty"
if [ "$LAST_RC" -ne 0 ]; then pass "non-empty evidence dir rejected"; else fail "non-empty evidence dir rejected"; fi

run_capture bash "$GATE" --from-raw "$TMP/raw-normal" --evidence-dir "$TMP/ev-noartifact"
if [ "$LAST_RC" -eq 2 ]; then pass "from-raw requires --artifact-dir"; else fail "from-raw requires --artifact-dir (rc=$LAST_RC)"; fi

cp -R "$EXPECTED_DIR" "$TMP/expected-tampered"
printf 'tampered\n' >> "$TMP/expected-tampered/q01_scan_window.result"
run_capture python3 "$REPORT_PY" check-assets --expected-checksums "$EXPECTED" --expected-dir "$TMP/expected-tampered"
if [ "$LAST_RC" -ne 0 ]; then pass "golden expected result tamper detected"; else fail "golden expected result tamper detected"; fi

# ---- summary --------------------------------------------------------------
echo "test_bench_gate.sh: $PASS passed, $FAIL failed"
if [ "$FAIL" -ne 0 ]; then
    echo "failed:${FAILED_NAMES}" >&2
    exit 1
fi
