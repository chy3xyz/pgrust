#!/usr/bin/env bash
# Offline self-tests for the W178 live observability drill and alert-rule
# contract. No Docker, server, network, or writes outside a temp dir.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
DRILL="$ROOT_DIR/deploy/monitoring/live_observability_drill.sh"
HELPER="$ROOT_DIR/deploy/monitoring/live_observability_check.sh"
ALERTS="$ROOT_DIR/deploy/monitoring/alerts.yml"
TESTS="$ROOT_DIR/deploy/monitoring/tests/alerts_unit_tests.yml"

passed=0
failed=0

pass() {
  passed=$((passed + 1))
  printf 'ok %d - %s\n' "$passed" "$1"
}

fail() {
  failed=$((failed + 1))
  printf 'not ok %d - %s\n' "$failed" "$1" >&2
}

TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-obs-offline.XXXXXX")"
cleanup() {
  rm -rf "$TMP"
}
trap cleanup EXIT

# 1. Help output for both scripts.
if out="$(bash "$DRILL" --help 2>&1)" &&
   grep -q -- '--artifact-dir' <<<"$out" &&
   grep -q -- '--evidence-dir' <<<"$out" &&
   grep -q -- '--check' <<<"$out" &&
   grep -q -- '--dry-run' <<<"$out" &&
   grep -q -- '--keep' <<<"$out"; then
  pass "drill --help documents options"
else
  fail "drill --help documents options"
fi

if out="$(bash "$HELPER" --help 2>&1)" &&
   grep -q 'native' <<<"$out" &&
   grep -q 'prometheus-healthy' <<<"$out" &&
   grep -q 'prometheus-down' <<<"$out"; then
  pass "helper --help documents live phases"
else
  fail "helper --help documents live phases"
fi

# 2. Dry-run prints the plan without creating files or requiring an artifact.
ev="$TMP/should-not-exist"
if out="$(bash "$DRILL" --dry-run --evidence-dir "$ev" \
  --artifact-dir "$TMP/no-such-artifact" 2>&1)" &&
   grep -q 'dry-run plan' <<<"$out" &&
   grep -q 'no containers started, no files written' <<<"$out" &&
   [[ ! -e "$ev" ]]; then
  pass "drill --dry-run prints plan and writes nothing"
else
  fail "drill --dry-run prints plan and writes nothing"
fi

# 3. Usage errors exit 2.
set +e
bash "$DRILL" --no-such-option >/dev/null 2>&1
rc=$?
set -e
if [[ "$rc" -eq 2 ]]; then
  pass "unknown option exits 2"
else
  fail "unknown option exits 2 (got $rc)"
fi

set +e
bash "$DRILL" --observe-seconds 1 >/dev/null 2>&1
rc=$?
set -e
if [[ "$rc" -eq 2 ]]; then
  pass "observe-seconds < 2 exits 2"
else
  fail "observe-seconds < 2 exits 2 (got $rc)"
fi

# 4. Both shell scripts pass bash -n.
if bash -n "$DRILL" && bash -n "$HELPER"; then
  pass "bash -n drill/helper"
else
  fail "bash -n drill/helper"
fi

# 5. Alert contract: all alerts in alerts.yml have firing tests with matching
# severity; no test references an unknown alert; critical alerts are covered;
# healthy baseline includes empty-alert expectations.
if python3 - "$ALERTS" "$TESTS" <<'PY'
import re
import sys
from pathlib import Path

alerts_text = Path(sys.argv[1]).read_text(encoding="utf-8")
tests_text = Path(sys.argv[2]).read_text(encoding="utf-8")

alert_re = re.compile(r"^\s*-\s+alert:\s+([A-Za-z0-9_]+)\s*$", re.M)
alerts = alert_re.findall(alerts_text)
assert len(alerts) == 39, "expected 39 alerts, got %d" % len(alerts)
assert len(set(alerts)) == 39, "duplicate alert names"
severity = {}
for match in alert_re.finditer(alerts_text):
    name = match.group(1)
    tail = alerts_text[match.end():]
    labels_match = re.search(r"^\s+labels:\s*\n((?:\s+\w+:.*\n)+)", tail, re.M)
    assert labels_match, "missing labels for %s" % name
    sev = re.search(r"^\s+severity:\s*(\w+)\s*$", labels_match.group(1), re.M)
    assert sev and sev.group(1) in ("warning", "critical"), name
    severity[name] = sev.group(1)
assert sum(1 for v in severity.values() if v == "critical") > 20

# Parse each alert_rule_test block by alertname. exp_labels appears before
# exp_annotations; annotations must include summary and description.
test_alert_re = re.compile(r"^\s+alertname:\s+([A-Za-z0-9_]+)\s*$", re.M)
matches = list(test_alert_re.finditer(tests_text))
assert matches, "no alert_rule_test alertnames found"
tested = {}
for idx, match in enumerate(matches):
    name = match.group(1)
    end = matches[idx + 1].start() if idx + 1 < len(matches) else len(tests_text)
    block = tests_text[match.end():end]
    if "exp_alerts: []" in block.split("#", 1)[0]:
        continue
    assert name in severity, "test references unknown alert %s" % name
    sev_match = re.search(r"^\s+severity:\s+\"?(\w+)\"?\s*$", block, re.M)
    assert sev_match, "no exp_labels severity for %s" % name
    assert sev_match.group(1) == severity[name], (name, sev_match.group(1), severity[name])
    summary = re.search(r"^\s+summary:\s+\"", block, re.M)
    description = re.search(r"^\s+description:\s+\"", block, re.M)
    assert summary and description, "missing annotation expectation for %s" % name
    tested[name] = tested.get(name, 0) + 1

missing = sorted(set(alerts) - set(tested))
assert not missing, "alerts without firing tests: %s" % missing
critical_missing = sorted(
    name for name, sev in severity.items() if sev == "critical" and not tested.get(name)
)
assert not critical_missing, critical_missing

empty_count = len(re.findall(r"^\s+exp_alerts:\s*\[\]\s*$", tests_text, re.M))
assert empty_count >= 10, "healthy baseline empty expectations: %d" % empty_count
PY
then
  pass "alerts.yml 39 rules all covered by severity-checked unit tests"
else
  fail "alerts.yml 39 rules all covered by severity-checked unit tests"
fi

# 6. Drill references all helper phases and documents no unpinned pulls.
if grep -q 'run_check native' "$DRILL" &&
   grep -q 'run_check exporter' "$DRILL" &&
   grep -q 'run_check prometheus-healthy' "$DRILL" &&
   grep -q 'run_check prometheus-observe' "$DRILL" &&
   grep -q 'run_check native-down' "$DRILL" &&
   grep -q 'run_check prometheus-down' "$DRILL" &&
   grep -q 'refusing unpinned pull' "$DRILL"; then
  pass "drill invokes all live phases and digest-pinned image policy"
else
  fail "drill invokes all live phases and digest-pinned image policy"
fi

printf 'test_observability_live_drill.sh: %d passed, %d failed\n' "$passed" "$failed"
[[ "$failed" -eq 0 ]]
