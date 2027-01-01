#!/usr/bin/env bash
# Offline self-tests for the W178/W195 live observability drill and
# alert-rule contract. No Docker, server, external network, or writes
# outside a temp dir (the webhook receiver test uses loopback only).

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
DRILL="$ROOT_DIR/deploy/monitoring/live_observability_drill.sh"
HELPER="$ROOT_DIR/deploy/monitoring/live_observability_check.sh"
ALERTS="$ROOT_DIR/deploy/monitoring/alerts.yml"
TESTS="$ROOT_DIR/deploy/monitoring/tests/alerts_unit_tests.yml"
RECEIVER="$ROOT_DIR/deploy/monitoring/alertmanager_webhook_receiver.py"
WATCHER_PY="$ROOT_DIR/deploy/monitoring/pgrust_metrics_watcher.py"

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
   grep -q -- '--keep' <<<"$out" &&
   ! grep -q '/Users/' <<<"$out"; then
  pass "drill --help documents options without host-specific paths"
else
  fail "drill --help documents options without host-specific paths"
fi

if out="$(bash "$HELPER" --help 2>&1)" &&
   grep -q 'native' <<<"$out" &&
   grep -q 'node-exporter' <<<"$out" &&
   grep -q 'alertmanager-firing' <<<"$out" &&
   grep -q 'alertmanager-resolved' <<<"$out" &&
   grep -q 'standby' <<<"$out" &&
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
   grep -q 'node_exporter' <<<"$out" &&
   grep -q 'alertmanager' <<<"$out" &&
   grep -q 'TEST COPY' <<<"$out" &&
   grep -q 'standby' <<<"$out" &&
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
assert len(alerts) == 41, "expected 41 alerts, got %d" % len(alerts)
assert len(set(alerts)) == 41, "duplicate alert names"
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
  pass "alerts.yml 41 rules all covered by severity-checked unit tests"
else
  fail "alerts.yml 41 rules all covered by severity-checked unit tests"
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

# 7. W195: digest-pinned node_exporter/Alertmanager/pgtools images, real
# phases wired in the drill, test-copy generation, standby best-effort.
if grep -q 'prom/node-exporter@sha256:' "$DRILL" &&
   grep -q 'prom/alertmanager@sha256:' "$DRILL" &&
   grep -q 'postgres@sha256:' "$DRILL" &&
   grep -q 'run_check node-exporter' "$DRILL" &&
   grep -q 'run_check node-exporter-down' "$DRILL" &&
   grep -q 'run_check standby' "$DRILL" &&
   grep -q 'run_check alertmanager-firing' "$DRILL" &&
   grep -q 'run_check alertmanager-resolved' "$DRILL" &&
   grep -q 'alerts-live-test.yml' "$DRILL" &&
   grep -q 'LIVE TEST COPY' "$DRILL" &&
   grep -q 'collector.textfile.directory=/textfile' "$DRILL" &&
   grep -q 'send_resolved: true' "$DRILL" &&
   grep -q 'pg_basebackup' "$DRILL" &&
   grep -q 'STANDBY_STATUS="SKIP' "$DRILL"; then
  pass "W195 drill wires node_exporter/Alertmanager/webhook/standby with pinned digests"
else
  fail "W195 drill wires node_exporter/Alertmanager/webhook/standby with pinned digests"
fi

# 8. Production PgrustInstanceDown stays for: 2m (only the generated live
# test copy may use for: 0s).
if python3 - "$ALERTS" <<'PY'
import re
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"- alert: PgrustInstanceDown\n\s+expr:.*\n\s+for: (\S+)\n", text)
assert m and m.group(1) == "2m", m.group(1) if m else "PgrustInstanceDown not found"
assert "LIVE TEST COPY" not in text
PY
then
  pass "production alerts.yml keeps PgrustInstanceDown for: 2m"
else
  fail "production alerts.yml keeps PgrustInstanceDown for: 2m"
fi

# 9. Watcher textfile atomic-write contract: output 0644 (readable by the
# node_exporter user), state 0600, temp+rename via write_atomic.
if grep -q 'write_atomic(self.output, text, mode=0o644)' "$WATCHER_PY" &&
   grep -q 'write_atomic(self.state_file, state_text, mode=0o600)' "$WATCHER_PY" &&
   grep -q 'os.replace(tmp_path, path)' "$WATCHER_PY" &&
   grep -q 'mkstemp(prefix=".pgrust-watcher."' "$WATCHER_PY"; then
  pass "watcher writes textfile atomically 0644 (state 0600)"
else
  fail "watcher writes textfile atomically 0644 (state 0600)"
fi

# 10. Webhook receiver: py_compile + live loopback POST appends one JSONL
# record with the payload intact; /healthz answers; bad paths 404.
if python3 - "$RECEIVER" "$TMP/webhook-payloads.jsonl" <<'PY'
import json
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

receiver, output = sys.argv[1], Path(sys.argv[2])
proc = subprocess.Popen(
    [sys.executable, receiver, "--host", "127.0.0.1", "--port", "0",
     "--output", str(output)],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
)
try:
    ready = proc.stdout.readline()
    info = json.loads(ready)
    assert info["ready"] is True and info["port"] > 0, info
    base = "http://127.0.0.1:%d" % info["port"]
    with urllib.request.urlopen(base + "/healthz", timeout=3) as resp:
        assert resp.status == 200
    payload = {
        "receiver": "webhook", "status": "firing",
        "alerts": [{"status": "firing",
                    "labels": {"alertname": "PgrustInstanceDown",
                               "severity": "critical", "service": "pgrust"},
                    "annotations": {"summary": "pgrust scrape target is down"}}],
    }
    req = urllib.request.Request(
        base + "/hook", data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"}, method="POST",
    )
    with urllib.request.urlopen(req, timeout=3) as resp:
        assert resp.status == 200
    try:
        urllib.request.urlopen(base + "/nope", timeout=3)
        raise AssertionError("unknown path should 404")
    except urllib.error.HTTPError as exc:
        assert exc.code == 404, exc.code
    req = urllib.request.Request(base + "/hook", data=b"not-json", method="POST")
    try:
        urllib.request.urlopen(req, timeout=3)
        raise AssertionError("invalid json should 400")
    except urllib.error.HTTPError as exc:
        assert exc.code == 400, exc.code
    lines = output.read_text(encoding="utf-8").splitlines()
    assert len(lines) == 1, lines
    record = json.loads(lines[0])
    assert record["payload"] == payload, record
    assert isinstance(record["received_at"], int)
finally:
    proc.terminate()
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=5)
print("receiver ok")
PY
then
  pass "webhook receiver appends Alertmanager payloads to JSONL (loopback)"
else
  fail "webhook receiver appends Alertmanager payloads to JSONL (loopback)"
fi

# 11. Helper implements the W195 phases.
if grep -q 'phase_node_exporter()' "$HELPER" &&
   grep -q 'phase_node_exporter_down()' "$HELPER" &&
   grep -q 'phase_standby()' "$HELPER" &&
   grep -q 'phase_alertmanager_firing()' "$HELPER" &&
   grep -q 'phase_alertmanager_resolved()' "$HELPER" &&
   grep -q 'pgrust_replication_streaming_standbys' "$HELPER" &&
   grep -q 'node_textfile_scrape_error' "$HELPER"; then
  pass "helper implements node-exporter/standby/alertmanager phases"
else
  fail "helper implements node-exporter/standby/alertmanager phases"
fi

printf 'test_observability_live_drill.sh: %d passed, %d failed\n' "$passed" "$failed"
[[ "$failed" -eq 0 ]]
