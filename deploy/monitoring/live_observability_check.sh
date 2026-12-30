#!/usr/bin/env bash
# Live observability assertions run inside the disposable pgrust runtime
# container by deploy/monitoring/live_observability_drill.sh.
#
# Not a production tool: it expects the drill's throwaway mTLS PKI in /certs,
# pgrust on 127.0.0.1:9432 (aux), postgres_exporter on 127.0.0.1:19187, and
# Prometheus on 127.0.0.1:19090. It only reads endpoints; POST /metrics is
# used to verify the endpoint refuses mutations (HTTP 405). Secrets (private
# key material, passwords) are never printed.

set -euo pipefail

EVIDENCE="${EVIDENCE:-/out/evidence}"
LOGS="${LOGS:-/out/logs}"
CERTS="${CERTS:-/certs}"
AUX_URL="${AUX_URL:-https://127.0.0.1:9432}"
PROM_URL="${PROM_URL:-http://127.0.0.1:19090}"
EXPORTER_URL="${EXPORTER_URL:-http://127.0.0.1:19187}"
NODE_URL="${NODE_URL:-http://127.0.0.1:19100}"
ALERTMGR_URL="${ALERTMGR_URL:-http://127.0.0.1:19093}"
STANDBY_SOCKET_DIR="${STANDBY_SOCKET_DIR:-/tmp/pgrust-standby-run}"
STANDBY_PORT="${STANDBY_PORT:-55434}"
PSQL_BIN="${PSQL_BIN:-/opt/pgrust/bin/psql}"
DRILL_CLUSTER="${DRILL_CLUSTER:-w178-main}"
DRILL_INSTANCE="${DRILL_INSTANCE:-w178-main-1}"
DRILL_INCARNATION="${DRILL_INCARNATION:-1}"
OBSERVE_SECONDS="${OBSERVE_SECONDS:-10}"

usage() {
  cat <<'EOF'
Usage: live_observability_check.sh <phase>

Phases (invoked by live_observability_drill.sh):
  native              curl mTLS /metrics and /v1/status, validate body/JSON,
                      reject no-cert/foreign-cert/wrong-CA/plain-HTTP, verify
                      POST /metrics returns 405 JSON.
  native-down         verify /metrics fails after the server is stopped.
  exporter            validate postgres_exporter custom-query metrics.
  node-exporter       curl real node_exporter; watcher textfile exit_code 0.
  node-exporter-down  curl real node_exporter; watcher textfile exit_code 2.
  standby             validate physical standby: primary replication metrics
                      via postgres_exporter + standby WAL receiver streaming.
  prometheus-healthy  wait for all targets up, capture queries/rules/alerts.
  prometheus-observe  wait OBSERVE_SECONDS and re-check scrape stability.
  prometheus-down     verify up==0, PgrustInstanceDown pending/firing.
  alertmanager-firing poll webhook receiver file for firing PgrustInstanceDown.
  alertmanager-resolved poll webhook receiver file for resolved payload.

Environment overrides: EVIDENCE, LOGS, CERTS, AUX_URL, PROM_URL, EXPORTER_URL,
NODE_URL, ALERTMGR_URL, STANDBY_SOCKET_DIR, STANDBY_PORT, PSQL_BIN,
DRILL_CLUSTER, DRILL_INSTANCE, DRILL_INCARNATION, OBSERVE_SECONDS.
EOF
}

if [[ $# -ne 1 ]]; then
  usage >&2
  exit 2
fi
PHASE="$1"
case "$PHASE" in
  -h|--help) usage; exit 0 ;;
  native|native-down|exporter|node-exporter|node-exporter-down|standby|prometheus-healthy|prometheus-observe|prometheus-down|alertmanager-firing|alertmanager-resolved) ;;
  *) echo "live_observability_check.sh: unknown phase '$PHASE'" >&2; usage >&2; exit 2 ;;
esac

mkdir -p "$EVIDENCE" "$LOGS"
AUX="${AUX_URL%/}"

phase_native() {
  curl -sS --fail-with-body --max-time 5 \
    --cacert "$CERTS/ca.crt" --cert "$CERTS/client.crt" --key "$CERTS/client.key" \
    -D "$EVIDENCE/native-metrics.headers" \
    -o "$EVIDENCE/native-metrics.prom" \
    "$AUX/metrics"

  curl -sS --fail-with-body --max-time 5 \
    --cacert "$CERTS/ca.crt" --cert "$CERTS/client.crt" --key "$CERTS/client.key" \
    -o "$EVIDENCE/native-status.json" \
    "$AUX/v1/status"

  python3 - "$EVIDENCE" "$DRILL_CLUSTER" "$DRILL_INSTANCE" "$DRILL_INCARNATION" <<'PY'
import json
import re
import sys
import time
from pathlib import Path

evidence = Path(sys.argv[1])
cluster, instance, incarnation = sys.argv[2:5]
headers = (evidence / "native-metrics.headers").read_text(encoding="utf-8")
body = (evidence / "native-metrics.prom").read_text(encoding="utf-8")
status = json.loads((evidence / "native-status.json").read_text(encoding="utf-8"))

lines = headers.splitlines()
assert lines and lines[0].startswith("HTTP/1.1 200 "), lines[:1]
lower = headers.lower()
assert "content-type: text/plain; version=0.0.4; charset=utf-8" in lower, headers
assert "cache-control: no-store" in lower, headers
assert body.endswith("\n"), "metrics body must end with newline"

sample_re = re.compile(
    r"^([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\{([^}]*)\})?\s+"
    r"([-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?|NaN|[+-]?Inf)$"
)
label_re = re.compile(r'([A-Za-z_][A-Za-z0-9_]*)="((?:\\.|[^"\\])*)"')
samples = []
families = []
for line in body.splitlines():
    if line.startswith("# HELP "):
        families.append(line.split()[2])
        continue
    if line.startswith("# TYPE "):
        parts = line.split()
        assert len(parts) == 4 and parts[3] == "gauge", line
        continue
    if not line:
        raise AssertionError("blank line inside metrics body")
    match = sample_re.match(line)
    assert match, "unparseable metric line: %r" % line
    name, raw_labels, raw_value = match.groups()
    labels = dict(label_re.findall(raw_labels or ""))
    samples.append((name, labels, float(raw_value)))
assert len(families) == 26 and len(set(families)) == 26, families
assert len(samples) == 26, len(samples)

def sample(name, **labels):
    found = [float(v) for n, l, v in samples if n == name and l == labels]
    assert len(found) == 1, "expected one %s %r, got %r" % (name, labels, found)
    return found[0]

def name_set():
    return {n for n, _l, _v in samples}

expected_names = {
    "pgrust_instance_aux_up", "pgrust_instance_aux_ready",
    "pgrust_instance_aux_probe_startup_ok", "pgrust_instance_aux_probe_live_ok",
    "pgrust_instance_aux_fenced", "pgrust_instance_aux_crash_restart",
    "pgrust_instance_aux_role_info", "pgrust_instance_aux_server_state_info",
    "pgrust_instance_aux_epoch", "pgrust_instance_aux_identity_info",
    "pgrust_instance_aux_timeline", "pgrust_instance_aux_sample_age_ms",
    "pgrust_instance_aux_liveness_seq", "pgrust_instance_aux_liveness_source_info",
    "pgrust_instance_aux_write_wedged", "pgrust_instance_aux_liveness_commit_age_ms",
    "pgrust_instance_aux_wal_budget_bytes", "pgrust_instance_aux_connections_current",
    "pgrust_instance_aux_connections_max", "pgrust_instance_aux_disk_data_total_bytes",
    "pgrust_instance_aux_disk_data_avail_bytes", "pgrust_instance_aux_disk_data_used_bytes",
    "pgrust_instance_aux_disk_wal_total_bytes", "pgrust_instance_aux_disk_wal_avail_bytes",
    "pgrust_instance_aux_disk_wal_used_bytes",
    "pgrust_instance_aux_tls_not_after_timestamp_seconds",
}
assert name_set() == expected_names, sorted(name_set() ^ expected_names)
assert all(name.startswith("pgrust_instance_aux_") for name in name_set())
assert sample("pgrust_instance_aux_up") == 1
assert sample("pgrust_instance_aux_ready") == 1
assert sample("pgrust_instance_aux_probe_startup_ok") == 1
assert sample("pgrust_instance_aux_probe_live_ok") == 1
assert sample("pgrust_instance_aux_fenced") == 0
assert sample("pgrust_instance_aux_crash_restart") == 0
assert sample("pgrust_instance_aux_write_wedged") == 0
assert sample("pgrust_instance_aux_role_info", role="primary") == 1
assert sample("pgrust_instance_aux_server_state_info", server_state="run") == 1
assert sample(
    "pgrust_instance_aux_identity_info",
    cluster=cluster, instance=instance, incarnation=incarnation,
) == 1
assert sample("pgrust_instance_aux_timeline") == 1
assert sample("pgrust_instance_aux_liveness_source_info", source="local") == 1
assert sample("pgrust_instance_aux_connections_max") == 100
assert 0 <= sample("pgrust_instance_aux_connections_current") <= 100
assert sample("pgrust_instance_aux_wal_budget_bytes") > 0
assert 0 <= sample("pgrust_instance_aux_sample_age_ms") <= 60000
assert sample("pgrust_instance_aux_liveness_commit_age_ms") >= 0
assert sample("pgrust_instance_aux_liveness_seq") > 0
for disk in ("data", "wal"):
    total = sample("pgrust_instance_aux_disk_%s_total_bytes" % disk)
    avail = sample("pgrust_instance_aux_disk_%s_avail_bytes" % disk)
    used = sample("pgrust_instance_aux_disk_%s_used_bytes" % disk)
    assert total > 0 and avail >= 0 and used == total - avail, (disk, total, avail, used)
assert sample("pgrust_instance_aux_tls_not_after_timestamp_seconds", cert="aux") > time.time()
assert not any(
    l == {"cert": "server"} for n, l, _v in samples
    if n == "pgrust_instance_aux_tls_not_after_timestamp_seconds"
), "ssl=off must omit cert=server"

assert status["schema"] == "pgrust.instance_aux.status/v1", status.get("schema")
assert status["identity"]["cluster"] == cluster
assert status["identity"]["instance"] == instance
assert status["identity"]["incarnation"] == incarnation
assert status["role"] == "primary"
assert status["server_state"] == "run"
assert status["fenced"] is False and status["crash_restart"] is False
for probe in ("startup", "ready", "live"):
    assert status["probes"][probe]["ok"] is True, (probe, status["probes"][probe])
assert status["connections"]["max"] == 100
assert isinstance(status["connections"]["current"], int)
assert status["tls"]["aux"]["not_after"] > time.time()
assert status["tls"]["server"] is None
for disk in ("data", "wal"):
    assert status["disk"][disk]["total_bytes"] > 0
    assert status["disk"][disk]["avail_bytes"] >= 0

summary = (
    "native mTLS HTTP PASS: 200 text/plain; version=0.0.4; charset=utf-8; "
    "26 families/samples; up=1 ready=1 fenced=0 crash_restart=0; identity=%s/%s/%s; "
    "connections_max=100; status schema=pgrust.instance_aux.status/v1; "
    "server cert omitted (ssl=off)\n" % (cluster, instance, incarnation)
)
(evidence / "native-metrics-validation.txt").write_text(summary, encoding="utf-8")
print(summary, end="")
PY

  # Negative authentication/transport checks: each must fail before HTTP 200.
  local tmpdir
  tmpdir="$(mktemp -d /tmp/obs-reject.XXXXXX)"
  : > "$tmpdir/body"
  : > "$tmpdir/err"
  # no client certificate
  : > "$tmpdir/body"; : > "$tmpdir/err"
  set +e
  code=$(curl -sS --max-time 5 --cacert "$CERTS/ca.crt" \
    -o "$tmpdir/body" -w '%{http_code}' "$AUX/metrics" 2>"$tmpdir/err")
  rc=$?
  set -e
  {
    echo "case=no_client_cert rc=$rc http_code=$code body_bytes=$(wc -c < "$tmpdir/body" | tr -d ' ')"
    echo "stderr:"
    sed -E 's/(password|PGPASSWORD)=[^ ]+/\1=***/Ig' "$tmpdir/err"
  } > "$EVIDENCE/reject-no-client-cert.txt"
  if [[ "$rc" -eq 0 || "$code" != "000" ]]; then
    echo "FAIL: /metrics without client cert returned rc=$rc http_code=$code" >&2
    exit 1
  fi

  # client cert signed by a foreign CA
  : > "$tmpdir/body"; : > "$tmpdir/err"
  set +e
  code=$(curl -sS --max-time 5 --cacert "$CERTS/ca.crt" \
    --cert "$CERTS/foreign.crt" --key "$CERTS/foreign.key" \
    -o "$tmpdir/body" -w '%{http_code}' "$AUX/metrics" 2>"$tmpdir/err")
  rc=$?
  set -e
  {
    echo "case=foreign_client_cert rc=$rc http_code=$code body_bytes=$(wc -c < "$tmpdir/body" | tr -d ' ')"
    echo "stderr:"
    sed -E 's/(password|PGPASSWORD)=[^ ]+/\1=***/Ig' "$tmpdir/err"
  } > "$EVIDENCE/reject-foreign-client-cert.txt"
  if [[ "$rc" -eq 0 || "$code" != "000" ]]; then
    echo "FAIL: /metrics with foreign client cert returned rc=$rc http_code=$code" >&2
    exit 1
  fi

  # wrong CA trust store for server verification
  : > "$tmpdir/body"; : > "$tmpdir/err"
  set +e
  code=$(curl -sS --max-time 5 --cacert "$CERTS/foreign-ca.crt" \
    --cert "$CERTS/client.crt" --key "$CERTS/client.key" \
    -o "$tmpdir/body" -w '%{http_code}' "$AUX/metrics" 2>"$tmpdir/err")
  rc=$?
  set -e
  {
    echo "case=wrong_ca rc=$rc http_code=$code body_bytes=$(wc -c < "$tmpdir/body" | tr -d ' ')"
    echo "stderr:"
    sed -E 's/(password|PGPASSWORD)=[^ ]+/\1=***/Ig' "$tmpdir/err"
  } > "$EVIDENCE/reject-wrong-ca.txt"
  if [[ "$rc" -eq 0 || "$code" != "000" ]]; then
    echo "FAIL: /metrics with wrong CA trust returned rc=$rc http_code=$code" >&2
    exit 1
  fi

  # plaintext HTTP is not supported
  local plain="${AUX/https:/http:}"
  : > "$tmpdir/body"; : > "$tmpdir/err"
  set +e
  code=$(curl -sS --max-time 5 -o "$tmpdir/body" -w '%{http_code}' \
    "$plain/metrics" 2>"$tmpdir/err")
  rc=$?
  set -e
  {
    echo "case=plain_http rc=$rc http_code=$code body_bytes=$(wc -c < "$tmpdir/body" | tr -d ' ')"
    echo "stderr:"
    sed -E 's/(password|PGPASSWORD)=[^ ]+/\1=***/Ig' "$tmpdir/err"
  } > "$EVIDENCE/reject-plain-http.txt"
  if [[ "$rc" -eq 0 || "$code" != "000" ]]; then
    echo "FAIL: plaintext HTTP /metrics returned rc=$rc http_code=$code" >&2
    exit 1
  fi

  # POST /metrics with the admin client certificate is still 405 read-only.
  set +e
  code=$(curl -sS --max-time 5 --cacert "$CERTS/ca.crt" \
    --cert "$CERTS/admin.crt" --key "$CERTS/admin.key" \
    -X POST -H 'Content-Type: application/json' -d '{}' \
    -D "$EVIDENCE/post-metrics-admin.headers" \
    -o "$EVIDENCE/post-metrics-admin.body" \
    -w '%{http_code}' "$AUX/metrics" 2>"$tmpdir/err")
  rc=$?
  set -e
  if [[ "$rc" -ne 0 || "$code" != "405" ]]; then
    echo "FAIL: POST /metrics expected 405, got rc=$rc http_code=$code" >&2
    exit 1
  fi
  python3 - "$EVIDENCE" <<'PY'
import json
import sys
from pathlib import Path

evidence = Path(sys.argv[1])
headers = (evidence / "post-metrics-admin.headers").read_text(encoding="utf-8").lower()
body_text = (evidence / "post-metrics-admin.body").read_text(encoding="utf-8")
assert headers.startswith("http/1.1 405 "), headers
assert "content-type: application/json" in headers, headers
body = json.loads(body_text)
assert body["error"] == "method_not_allowed", body
assert "/metrics expects GET" in body["message"], body
(evidence / "rejections-validation.txt").write_text(
    "negative HTTP PASS: no client cert, foreign client cert, wrong CA and "
    "plaintext HTTP all failed before HTTP 200; POST /metrics with admin cert "
    "returned 405 JSON method_not_allowed\n",
    encoding="utf-8",
)
PY
  echo "native auth/plaintext rejection checks PASS"
  rm -rf "$tmpdir"
}

phase_native_down() {
  set +e
  code=$(curl -sS --max-time 5 --cacert "$CERTS/ca.crt" \
    --cert "$CERTS/client.crt" --key "$CERTS/client.key" \
    -o /dev/null -w '%{http_code}' "$AUX/metrics" 2>/tmp/native-down.err)
  rc=$?
  set -e
  {
    echo "case=after_server_stop rc=$rc http_code=$code"
    echo "stderr:"
    sed -E 's/(password|PGPASSWORD)=[^ ]+/\1=***/Ig' /tmp/native-down.err
  } > "$EVIDENCE/after-stop-aux.txt"
  if [[ "$rc" -eq 0 || "$code" == "200" ]]; then
    echo "FAIL: /metrics still answered after pgrust stop (rc=$rc code=$code)" >&2
    exit 1
  fi
  echo "native endpoint down PASS: rc=$rc http_code=$code"
}

phase_exporter() {
  python3 - "$EVIDENCE" "$LOGS" "$EXPORTER_URL" <<'PY'
import re
import sys
import time
import urllib.request
from pathlib import Path

evidence, logs, base = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3].rstrip("/")
text = None
last_err = ""
deadline = time.time() + 20
while time.time() < deadline:
    try:
        with urllib.request.urlopen(base + "/metrics", timeout=3) as response:
            body = response.read().decode("utf-8")
        if re.search(r"^pg_up\s+1$", body, re.M):
            text = body
            break
        last_err = "pg_up not 1 yet"
    except Exception as exc:  # noqa: BLE001 - report class only
        last_err = exc.__class__.__name__
    time.sleep(0.5)
assert text is not None, "postgres_exporter metrics not ready: %s" % last_err
(evidence / "exporter-metrics.prom").write_text(text, encoding="utf-8")

sample_re = re.compile(
    r"^([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\{([^}]*)\})?\s+"
    r"([-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?|NaN|[+-]?Inf)$"
)
label_re = re.compile(r'([A-Za-z_][A-Za-z0-9_]*)="((?:\\.|[^"\\])*)"')
samples = []
for line in text.splitlines():
    if not line or line.startswith("#"):
        continue
    match = sample_re.match(line)
    assert match, "unparseable exporter metric: %r" % line
    name, raw_labels, raw_value = match.groups()
    samples.append((name, dict(label_re.findall(raw_labels or "")), float(raw_value)))

def values(name):
    return [(labels, value) for n, labels, value in samples if n == name]

assert values("pg_up") == [({}, 1.0)], values("pg_up")
load_err = values("pg_exporter_user_queries_load_error")
assert len(load_err) == 1 and load_err[0][1] == 0.0, load_err
assert load_err[0][0].get("filename", "").endswith("/deploy/monitoring/postgres_exporter.yml"), load_err
assert values("pgrust_connections_max")[0][1] == 100.0
assert values("pgrust_connections_current")[0][1] >= 1.0
assert values("pgrust_admission_gate_waiters")[0][1] == 0.0
assert values("pgrust_active_queries_over_60s")[0][1] == 0.0
assert values("pgrust_replication_streaming_standbys")[0][1] == 0.0
assert values("pgrust_replication_expected_standbys")[0][1] == 0.0
assert values("pgrust_wal_archiver_failing")[0][1] == 0.0
checksum = values("pgrust_checksum_failures_total")
assert {l.get("datname") for l, _v in checksum} == {"postgres", "template0", "template1"}, checksum
assert all(v == 0.0 for _l, v in checksum), checksum
pgrust_names = {n for n, _l, _v in samples if n.startswith("pgrust_")}
assert "pgrust_wal_receiver_connected" not in pgrust_names, "primary must omit wal receiver metric"
assert "pgrust_replication_lag_seconds" not in pgrust_names, "no standbys so lag is absent"
summary = (
    "exporter PASS: pg_up=1; load_error=0; %d pgrust samples/%d names; "
    "connections=%d/%d; checksum=0 for 3 databases; primary omits wal receiver/lag\n"
) % (
    sum(1 for n, _l, _v in samples if n.startswith("pgrust_")),
    len(pgrust_names),
    int(values("pgrust_connections_current")[0][1]),
    int(values("pgrust_connections_max")[0][1]),
)
(evidence / "exporter-validation.txt").write_text(summary, encoding="utf-8")
(logs / "exporter-validation.log").write_text(summary, encoding="utf-8")
print(summary, end="")
PY
}

node_exporter_phase() {
  local expected="$1" suffix="$2"
  python3 - "$EVIDENCE" "$LOGS" "$NODE_URL" "$expected" "$suffix" <<'PY'
import re
import sys
import time
import urllib.request
from pathlib import Path

evidence, logs = Path(sys.argv[1]), Path(sys.argv[2])
base, expected, suffix = sys.argv[3].rstrip("/"), float(sys.argv[4]), sys.argv[5]
text = None
last_err = ""
deadline = time.time() + 20
while time.time() < deadline:
    try:
        with urllib.request.urlopen(base + "/metrics", timeout=3) as response:
            body = response.read().decode("utf-8")
        if re.search(r"^pgrust_healthcheck_exit_code\s+[-0-9]", body, re.M):
            text = body
            break
        last_err = "watcher textfile metric not served yet"
    except Exception as exc:  # noqa: BLE001 - report class only
        last_err = exc.__class__.__name__
    time.sleep(0.5)
assert text is not None, "node_exporter metrics not ready: %s" % last_err
(evidence / ("node-exporter-metrics%s.prom" % suffix)).write_text(text, encoding="utf-8")

sample_re = re.compile(
    r"^([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\{([^}]*)\})?\s+"
    r"([-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?|NaN|[+-]?Inf)$"
)
label_re = re.compile(r'([A-Za-z_][A-Za-z0-9_]*)="((?:\\.|[^"\\])*)"')
samples = []
for line in text.splitlines():
    if not line or line.startswith("#"):
        continue
    m = sample_re.match(line)
    if m:
        name, raw_labels, raw_value = m.groups()
        samples.append((name, dict(label_re.findall(raw_labels or "")), float(raw_value)))

def values(name):
    return [(l, v) for n, l, v in samples if n == name]

assert values("node_exporter_build_info"), "node_exporter build info missing"
assert values("node_textfile_scrape_error") == [({}, 0.0)], values("node_textfile_scrape_error")
hc = values("pgrust_healthcheck_exit_code")
assert len(hc) == 1 and hc[0][1] == expected, hc
assert values("pgrust_connection_queue_depth") == [({}, 0.0)], values("pgrust_connection_queue_depth")
slow = values("pgrust_slow_query_log_events_total")
if expected == 0.0:
    assert slow and sum(v for _l, v in slow) > 10.0, slow
tls = values("pgrust_tls_cert_expiry_timestamp_seconds")
assert any(l.get("cert") == "server" and v > time.time() for l, v in tls), tls
assert values("pgrust_disk_used_percent"), "watcher disk gauge missing via node_exporter"
assert values("pgrust_watcher_last_run_timestamp_seconds")[0][1] > 0.0
summary = (
    "node_exporter textfile PASS%s: real node_exporter scrape serves watcher "
    "metrics; pgrust_healthcheck_exit_code=%g; node_textfile_scrape_error=0; "
    "TLS/disk/watcher gauges present (slow-query counter %s)\n"
) % (suffix, expected, "present" if slow else "absent")
(evidence / ("node-exporter-validation%s.txt" % suffix)).write_text(summary, encoding="utf-8")
(logs / ("node-exporter-validation%s.log" % suffix)).write_text(summary, encoding="utf-8")
print(summary, end="")
PY
}

phase_node_exporter() {
  node_exporter_phase 0 ""
}

phase_node_exporter_down() {
  node_exporter_phase 2 "-down"
}

phase_standby() {
  # Diagnostics first (always recorded, even if the exporter assertions
  # below fail): what does pg_stat_replication show as superuser vs as the
  # least-privilege exporter role on the primary? This distinguishes a
  # standby-streaming failure from an exporter-role visibility failure.
  primary_socket="${PRIMARY_SOCKET_DIR:-/tmp/pgrust-run}"
  primary_port="${PRIMARY_PORT:-55432}"
  {
    echo "--- as postgres (superuser) ---"
    "$PSQL_BIN" -X -q -A -t -h "$primary_socket" -p "$primary_port" \
      -U postgres -d postgres \
      -c "SELECT application_name, state, COALESCE(EXTRACT(EPOCH FROM replay_lag), 0) FROM pg_stat_replication" 2>&1 || true
    echo "--- as pgrust_monitor (exporter role, REPLICATION granted by drill) ---"
    "$PSQL_BIN" -X -q -A -t -h "$primary_socket" -p "$primary_port" \
      -U pgrust_monitor -d postgres \
      -c "SELECT application_name, state, COALESCE(EXTRACT(EPOCH FROM replay_lag), 0) FROM pg_stat_replication" 2>&1 || true
    echo "--- exporter streaming/lag samples ---"
    curl -sS --max-time 3 "$EXPORTER_URL/metrics" 2>/dev/null \
      | grep -E '^pgrust_replication_(streaming_standbys|lag_seconds)' || true
  } > "$EVIDENCE/standby-primary-replication.txt" 2>&1 || true

  python3 - "$EVIDENCE" "$LOGS" "$EXPORTER_URL" <<'PY'
import re
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

evidence, logs, base = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3].rstrip("/")
text = None
last_body = ""
deadline = time.time() + 30
while time.time() < deadline:
    try:
        with urllib.request.urlopen(base + "/metrics", timeout=3) as response:
            body = response.read().decode("utf-8")
        last_body = body
        if re.search(r"^pgrust_replication_streaming_standbys(\{[^}]*\})?\s+1(\s|$)", body, re.M):
            text = body
            break
    except Exception:  # noqa: BLE001 - poll until standby streams
        pass
    time.sleep(0.5)
if text is None and last_body:
    (evidence / "exporter-metrics-standby.prom").write_text(last_body, encoding="utf-8")
assert text is not None, "exporter never reported 1 streaming standby"
(evidence / "exporter-metrics-standby.prom").write_text(text, encoding="utf-8")

sample_re = re.compile(
    r"^([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\{([^}]*)\})?\s+"
    r"([-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?|NaN|[+-]?Inf)$"
)
label_re = re.compile(r'([A-Za-z_][A-Za-z0-9_]*)="((?:\\.|[^"\\])*)"')
samples = []
for line in text.splitlines():
    if not line or line.startswith("#"):
        continue
    m = sample_re.match(line)
    assert m, "unparseable exporter metric: %r" % line
    name, raw_labels, raw_value = m.groups()
    samples.append((name, dict(label_re.findall(raw_labels or "")), float(raw_value)))

def values(name):
    return [(l, v) for n, l, v in samples if n == name]

assert values("pgrust_replication_streaming_standbys")[0][1] == 1.0, values("pgrust_replication_streaming_standbys")
lag = values("pgrust_replication_lag_seconds")
assert lag and all(v >= 0.0 for _l, v in lag), lag
assert any(l.get("application_name") == "w195_standby" for l, _v in lag), lag
summary = (
    "standby PASS: primary exporter reports streaming_standbys=1; "
    "replication_lag_seconds present for w195_standby (value=%s)\n" % lag[0][1]
)
(evidence / "standby-validation.txt").write_text(summary, encoding="utf-8")
(logs / "standby-validation.log").write_text(summary, encoding="utf-8")
print(summary, end="")
PY
  # Standby-side SQL checks: in recovery, WAL receiver streaming, and the
  # exact pgrust_wal_receiver exporter query returns connected=1. conninfo
  # is never selected.
  "$PSQL_BIN" -X -q -A -t -h "$STANDBY_SOCKET_DIR" -p "$STANDBY_PORT" \
    -U postgres -d postgres \
    -c "SELECT pg_is_in_recovery(), (SELECT status FROM pg_stat_wal_receiver LIMIT 1), (SELECT CASE WHEN EXISTS (SELECT 1 FROM pg_stat_wal_receiver WHERE status = 'streaming') THEN 1 ELSE 0 END FROM (SELECT 1 AS probe) AS probe_row WHERE pg_is_in_recovery())" \
    > "$EVIDENCE/standby-sql.txt" 2> "$LOGS/standby-sql.stderr"
  python3 - "$EVIDENCE" <<'PY'
import sys
from pathlib import Path

evidence = Path(sys.argv[1])
row = (evidence / "standby-sql.txt").read_text(encoding="utf-8").strip()
parts = [p.strip() for p in row.split("|")]
assert parts == ["t", "streaming", "1"], parts
PY
}

alertmanager_phase() {
  local wanted="$1" suffix="$2"
  python3 - "$EVIDENCE" "$LOGS" "$ALERTMGR_URL" "$wanted" "$suffix" <<'PY'
import json
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

evidence, logs = Path(sys.argv[1]), Path(sys.argv[2])
am, wanted, suffix = sys.argv[3].rstrip("/"), sys.argv[4], sys.argv[5]
payloads_path = evidence / "alertmanager-webhook-payloads.jsonl"

def find_payload():
    try:
        lines = payloads_path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return None
    found = None
    for line in lines:
        if not line.strip():
            continue
        try:
            record = json.loads(line)
        except ValueError:
            continue
        payload = record.get("payload") or {}
        for alert in payload.get("alerts", []):
            labels = alert.get("labels", {})
            if labels.get("alertname") != "PgrustInstanceDown":
                continue
            if alert.get("status") == wanted:
                found = payload
    return found

deadline = time.time() + 60
payload = None
while time.time() < deadline:
    payload = find_payload()
    if payload is not None:
        break
    time.sleep(0.5)
assert payload is not None, "no %s PgrustInstanceDown webhook payload received" % wanted

# Evidence copy: the webhook payload only (no secrets are sent to it).
out = evidence / ("alertmanager-webhook-%s.json" % suffix)
out.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
blob = out.read_text(encoding="utf-8").lower()
assert "password" not in blob and "pgpassword" not in blob and "private key" not in blob

alerts = [a for a in payload.get("alerts", []) if a.get("labels", {}).get("alertname") == "PgrustInstanceDown"]
assert alerts, payload
alert = alerts[0]
labels = alert.get("labels", {})
assert labels.get("severity") == "critical", labels
assert labels.get("service") == "pgrust", labels
assert labels.get("instance") or labels.get("job"), labels
annotations = alert.get("annotations", {})
assert "pgrust scrape target is down" in annotations.get("summary", ""), annotations
assert payload.get("receiver") == "webhook", payload.get("receiver")
# Per-alert status is authoritative: a notification group may also contain
# alerts in the other state (top-level payload status then differs).
assert alert.get("status") == wanted, alert.get("status")

# Cross-check Alertmanager API (firing payloads only; resolved alerts may
# have aged out of the API view while the webhook evidence remains).
api_note = "API cross-check skipped"
if wanted == "firing":
    query = urllib.parse.urlencode({"filter": 'alertname="PgrustInstanceDown"'})
    with urllib.request.urlopen(am + "/api/v2/alerts?" + query, timeout=3) as response:
        api_alerts = json.loads(response.read().decode("utf-8"))
    (evidence / "alertmanager-alerts-firing.json").write_text(
        json.dumps(api_alerts, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    assert any(
        a.get("labels", {}).get("alertname") == "PgrustInstanceDown"
        and a.get("labels", {}).get("severity") == "critical"
        and a.get("status", {}).get("state") == "active"
        for a in api_alerts
    ), api_alerts
    api_note = "Alertmanager API shows active PgrustInstanceDown"
summary = (
    "Alertmanager %s PASS: webhook payload alert status=%s receiver=webhook "
    "alertname=PgrustInstanceDown severity=critical service=pgrust "
    "summary='pgrust scrape target is down'; %s; payload redaction scan clean\n"
) % (wanted, wanted, api_note)
(evidence / ("alertmanager-%s-validation.txt" % suffix)).write_text(summary, encoding="utf-8")
(logs / ("alertmanager-%s-validation.log" % suffix)).write_text(summary, encoding="utf-8")
print(summary, end="")
PY
}

phase_alertmanager_firing() {
  alertmanager_phase firing firing
}

phase_alertmanager_resolved() {
  alertmanager_phase resolved resolved
}

phase_prometheus_healthy() {
  python3 - "$EVIDENCE" "$LOGS" "$PROM_URL" "$DRILL_CLUSTER" "$DRILL_INSTANCE" "$DRILL_INCARNATION" <<'PY'
import json
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

evidence, logs = Path(sys.argv[1]), Path(sys.argv[2])
prom, cluster, instance, incarnation = sys.argv[3:7]
prom = prom.rstrip("/")

def fetch(path, params=None):
    url = prom + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    with urllib.request.urlopen(url, timeout=3) as response:
        return response.read().decode("utf-8")

def save(name, text):
    (evidence / name).write_text(text, encoding="utf-8")

def query(name, expr):
    raw = fetch("/api/v1/query", {"query": expr})
    data = json.loads(raw)
    assert data["status"] == "success", (expr, data)
    save(name, raw)
    return data["data"]["result"]

deadline = time.time() + 30
targets_raw = ""
while time.time() < deadline:
    targets_raw = fetch("/api/v1/targets")
    targets = json.loads(targets_raw)
    active = {t["labels"].get("job"): t for t in targets["data"]["activeTargets"]}
    if (
        "pgrust" in active and "pgrust-aux" in active and "node" in active
        and active["pgrust"]["health"] == "up"
        and active["pgrust-aux"]["health"] == "up"
        and active["node"]["health"] == "up"
    ):
        break
    time.sleep(0.5)
else:
    save("prometheus-targets.json", targets_raw)
    raise SystemExit("Prometheus targets did not become up within 30s")
save("prometheus-targets.json", targets_raw)
active = {t["labels"].get("job"): t for t in json.loads(targets_raw)["data"]["activeTargets"]}
assert active["pgrust"]["lastError"] == "", active["pgrust"]
assert active["pgrust-aux"]["lastError"] == "", active["pgrust-aux"]
assert active["node"]["lastError"] == "", active["node"]
assert active["pgrust-aux"]["scrapeUrl"] == "https://127.0.0.1:9432/metrics", active["pgrust-aux"]

up = query("prometheus-query-up.json", "up")
up_by_job = {r["metric"].get("job"): r["value"][1] for r in up}
assert up_by_job.get("pgrust") == "1" and up_by_job.get("pgrust-aux") == "1", up_by_job
assert up_by_job.get("node") == "1", up_by_job

# Watcher textfile metrics arrive through the real node_exporter scrape.
watcher = query("prometheus-query-node-watcher.json", 'pgrust_healthcheck_exit_code{job="node"}')
assert len(watcher) == 1 and float(watcher[0]["value"][1]) == 0.0, watcher
queue = query("prometheus-query-node-queue.json", 'pgrust_connection_queue_depth{job="node"}')
assert len(queue) == 1 and float(queue[0]["value"][1]) == 0.0, queue

native_raw = fetch("/api/v1/query", {"query": '{job="pgrust-aux"}'})
save("prometheus-query-native.json", native_raw)
native_results = json.loads(native_raw)["data"]["result"]
assert native_results, "no native aux series in Prometheus"
native = {}
for r in native_results:
    name = r["metric"].get("__name__", "")
    if name.startswith("pgrust_instance_aux_"):
        native[name] = (r["metric"], float(r["value"][1]))
expected_native = {
    "pgrust_instance_aux_up", "pgrust_instance_aux_ready",
    "pgrust_instance_aux_probe_startup_ok", "pgrust_instance_aux_probe_live_ok",
    "pgrust_instance_aux_fenced", "pgrust_instance_aux_crash_restart",
    "pgrust_instance_aux_role_info", "pgrust_instance_aux_server_state_info",
    "pgrust_instance_aux_epoch", "pgrust_instance_aux_identity_info",
    "pgrust_instance_aux_timeline", "pgrust_instance_aux_sample_age_ms",
    "pgrust_instance_aux_liveness_seq", "pgrust_instance_aux_liveness_source_info",
    "pgrust_instance_aux_write_wedged", "pgrust_instance_aux_liveness_commit_age_ms",
    "pgrust_instance_aux_wal_budget_bytes", "pgrust_instance_aux_connections_current",
    "pgrust_instance_aux_connections_max", "pgrust_instance_aux_disk_data_total_bytes",
    "pgrust_instance_aux_disk_data_avail_bytes", "pgrust_instance_aux_disk_data_used_bytes",
    "pgrust_instance_aux_disk_wal_total_bytes", "pgrust_instance_aux_disk_wal_avail_bytes",
    "pgrust_instance_aux_disk_wal_used_bytes",
    "pgrust_instance_aux_tls_not_after_timestamp_seconds",
}
assert set(native) == expected_native, sorted(set(native) ^ expected_native)
assert native["pgrust_instance_aux_up"][1] == 1.0
assert native["pgrust_instance_aux_ready"][1] == 1.0
assert native["pgrust_instance_aux_fenced"][1] == 0.0
assert native["pgrust_instance_aux_crash_restart"][1] == 0.0
assert native["pgrust_instance_aux_probe_startup_ok"][1] == 1.0
assert native["pgrust_instance_aux_probe_live_ok"][1] == 1.0
assert native["pgrust_instance_aux_connections_max"][1] == 100.0
assert native["pgrust_instance_aux_role_info"][0].get("role") == "primary"
assert native["pgrust_instance_aux_server_state_info"][0].get("server_state") == "run"
identity_labels = native["pgrust_instance_aux_identity_info"][0]
assert identity_labels.get("cluster") == cluster, identity_labels
assert identity_labels.get("instance") == instance, identity_labels
assert identity_labels.get("incarnation") == incarnation, identity_labels
assert "exported_instance" not in identity_labels, identity_labels
assert native["pgrust_instance_aux_sample_age_ms"][1] >= 0.0
assert native["pgrust_instance_aux_liveness_seq"][1] > 0.0
assert native["pgrust_instance_aux_tls_not_after_timestamp_seconds"][0].get("cert") == "aux"
assert native["pgrust_instance_aux_tls_not_after_timestamp_seconds"][1] > time.time()

sql_raw = fetch(
    "/api/v1/query",
    {"query": '{job="pgrust",__name__=~"pgrust_.*|pg_up|pg_exporter_user_queries_load_error"}'},
)
save("prometheus-query-sql.json", sql_raw)
sql_results = json.loads(sql_raw)["data"]["result"]
sql = {}
for r in sql_results:
    name = r["metric"].get("__name__", "")
    sql.setdefault(name, []).append((r["metric"], float(r["value"][1])))
expected_sql = {
    "pgrust_active_queries_over_60s", "pgrust_admission_gate_waiters",
    "pgrust_checksum_failures_total", "pgrust_connections_current",
    "pgrust_connections_max", "pgrust_replication_expected_standbys",
    "pgrust_replication_streaming_standbys", "pgrust_wal_archiver_failing",
    "pg_up", "pg_exporter_user_queries_load_error",
}
assert expected_sql <= set(sql), sorted(expected_sql - set(sql))
assert sql["pg_up"][0][1] == 1.0
assert sql["pgrust_connections_max"][0][1] == 100.0
assert sql["pgrust_connections_current"][0][1] >= 1.0
assert sql["pgrust_admission_gate_waiters"][0][1] == 0.0
assert sql["pgrust_active_queries_over_60s"][0][1] == 0.0
assert sql["pgrust_wal_archiver_failing"][0][1] == 0.0
assert sql["pg_exporter_user_queries_load_error"][0][1] == 0.0
assert {m.get("datname") for m, _v in sql["pgrust_checksum_failures_total"]} == {
    "postgres", "template0", "template1"
}
assert "pgrust_wal_receiver_connected" not in sql
assert "pgrust_replication_lag_seconds" not in sql

rules_raw = fetch("/api/v1/rules")
save("prometheus-rules.json", rules_raw)
groups = json.loads(rules_raw)["data"]["groups"]
all_rules = [rule for group in groups for rule in group.get("rules", [])]
assert len(groups) == 7, len(groups)
assert len(all_rules) == 41, len(all_rules)
assert all(rule.get("type") == "alerting" for rule in all_rules), [r.get("type") for r in all_rules]
assert all(rule.get("health") != "err" for rule in all_rules), [r["name"] for r in all_rules if r.get("health") == "err"]

alerts_raw = fetch("/api/v1/alerts")
save("prometheus-alerts-healthy.json", alerts_raw)
alerts = json.loads(alerts_raw)["data"]["alerts"]
assert not alerts, alerts

save("prometheus-query-liveness.json", fetch("/api/v1/query", {"query": "pgrust_instance_aux_liveness_seq"}))
summary = (
    "Prometheus healthy PASS: targets pgrust+pgrust-aux+node up; native 26 series; "
    "SQL exporter 10 metric names present; watcher healthcheck=0/queue=0 via "
    "node job; 41 alert rules in 7 groups; 0 alerts; "
    "identity_info keeps instance label (honor_labels=true)\n"
)
(evidence / "prometheus-healthy-validation.txt").write_text(summary, encoding="utf-8")
(logs / "prometheus-healthy-validation.log").write_text(summary, encoding="utf-8")
print(summary, end="")
PY
}

phase_prometheus_observe() {
  sleep "$OBSERVE_SECONDS"
  python3 - "$EVIDENCE" "$LOGS" "$PROM_URL" <<'PY'
import json
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

evidence, logs, prom = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3].rstrip("/")

def fetch(path, params=None):
    url = prom + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    with urllib.request.urlopen(url, timeout=3) as response:
        return response.read().decode("utf-8")

def save(name, text):
    (evidence / name).write_text(text, encoding="utf-8")

def query(name, expr):
    raw = fetch("/api/v1/query", {"query": expr})
    data = json.loads(raw)
    assert data["status"] == "success", (expr, data)
    save(name, raw)
    return data["data"]["result"]

targets_raw = fetch("/api/v1/targets")
save("prometheus-targets-after.json", targets_raw)
active = {t["labels"].get("job"): t for t in json.loads(targets_raw)["data"]["activeTargets"]}
assert active["pgrust"]["health"] == "up", active["pgrust"]
assert active["pgrust-aux"]["health"] == "up", active["pgrust-aux"]
assert active["node"]["health"] == "up", active["node"]

up = query("prometheus-query-up-after.json", "up")
up_by_job = {r["metric"].get("job"): r["value"][1] for r in up}
assert up_by_job == {"pgrust": "1", "pgrust-aux": "1", "node": "1"}, up_by_job

count_aux = query(
    "prometheus-query-scrape-count-aux.json",
    'count_over_time(up{job="pgrust-aux"}[2m])',
)
count_sql = query(
    "prometheus-query-scrape-count-sql.json",
    'count_over_time(up{job="pgrust"}[2m])',
)
count_node = query(
    "prometheus-query-scrape-count-node.json",
    'count_over_time(up{job="node"}[2m])',
)
aux_scrapes = float(count_aux[0]["value"][1])
sql_scrapes = float(count_sql[0]["value"][1])
node_scrapes = float(count_node[0]["value"][1])
assert aux_scrapes >= 2, "aux scrapes over observation window: %r" % aux_scrapes
assert sql_scrapes >= 2, "exporter scrapes over observation window: %r" % sql_scrapes
assert node_scrapes >= 2, "node scrapes over observation window: %r" % node_scrapes

prev = json.loads((evidence / "prometheus-query-liveness.json").read_text(encoding="utf-8"))
prev_seq = float(prev["data"]["result"][0]["value"][1])
cur = query("prometheus-query-liveness-after.json", "pgrust_instance_aux_liveness_seq")
cur_seq = float(cur[0]["value"][1])
assert cur_seq > prev_seq, (prev_seq, cur_seq)
assert cur_seq > 0

alerts_raw = fetch("/api/v1/alerts")
save("prometheus-alerts-after.json", alerts_raw)
alerts = json.loads(alerts_raw)["data"]["alerts"]
assert not alerts, alerts

summary = (
    "Prometheus stability PASS: %d aux scrapes / %d exporter scrapes / %d node scrapes in 2m window; "
    "all targets still up; liveness_seq advanced %.0f -> %.0f; 0 alerts\n"
) % (aux_scrapes, sql_scrapes, node_scrapes, prev_seq, cur_seq)
(evidence / "prometheus-observe-validation.txt").write_text(summary, encoding="utf-8")
(logs / "prometheus-observe-validation.log").write_text(summary, encoding="utf-8")
print(summary, end="")
PY
}

phase_prometheus_down() {
  python3 - "$EVIDENCE" "$LOGS" "$PROM_URL" <<'PY'
import json
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

evidence, logs, prom = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3].rstrip("/")

def fetch(path, params=None):
    url = prom + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    with urllib.request.urlopen(url, timeout=3) as response:
        return response.read().decode("utf-8")

def save(name, text):
    (evidence / name).write_text(text, encoding="utf-8")

def query(name, expr):
    raw = fetch("/api/v1/query", {"query": expr})
    data = json.loads(raw)
    assert data["status"] == "success", (expr, data)
    save(name, raw)
    return data["data"]["result"]

deadline = time.time() + 20
while time.time() < deadline:
    up = query("prometheus-query-up-down.json", "up")
    up_by_job = {r["metric"].get("job"): r["value"][1] for r in up}
    if up_by_job.get("pgrust") == "0" and up_by_job.get("pgrust-aux") == "0":
        break
    time.sleep(0.5)
else:
    raise SystemExit("targets did not transition to up==0 within 20s")

targets_raw = fetch("/api/v1/targets")
save("prometheus-targets-down.json", targets_raw)
active = {t["labels"].get("job"): t for t in json.loads(targets_raw)["data"]["activeTargets"]}
assert active["pgrust"]["health"] == "down", active["pgrust"]
assert active["pgrust-aux"]["health"] == "down", active["pgrust-aux"]
# node_exporter itself is still running: it keeps serving the (now stale,
# exit_code=2) watcher textfile, which is exactly the production failure mode.
assert active["node"]["health"] == "up", active["node"]
# Poll: the instant query may still return the pre-stop sample (lookback)
# until Prometheus scrapes the rewritten textfile (2s interval).
watcher_down = []
deadline = time.time() + 20
while time.time() < deadline:
    watcher_down = query("prometheus-query-node-watcher-down.json", 'pgrust_healthcheck_exit_code{job="node"}')
    if len(watcher_down) == 1 and float(watcher_down[0]["value"][1]) == 2.0:
        break
    time.sleep(0.5)
assert len(watcher_down) == 1 and float(watcher_down[0]["value"][1]) == 2.0, watcher_down

expr = query("prometheus-query-instance-down-expr.json", 'up{job="pgrust"} == 0')
# PromQL comparison without bool returns the left-hand sample (value "0")
# when the predicate matches; the rule expression therefore matches one series.
assert len(expr) == 1 and expr[0]["value"][1] == "0", expr

deadline = time.time() + 10
alerts_raw = ""
matching = []
while time.time() < deadline:
    alerts_raw = fetch("/api/v1/alerts")
    alerts = json.loads(alerts_raw)["data"]["alerts"]
    matching = [
        a for a in alerts
        if a["labels"].get("alertname") == "PgrustInstanceDown"
        and a["labels"].get("severity") == "critical"
        and a["labels"].get("service") == "pgrust"
    ]
    if matching:
        break
    time.sleep(0.5)
save("prometheus-alerts-down.json", alerts_raw)
assert len(matching) == 1, alerts_raw
state = matching[0]["state"]
assert state in ("pending", "firing"), matching[0]
# The live drill loads a TEST COPY of alerts.yml with PgrustInstanceDown
# for: 0s (production alerts.yml keeps for: 2m and is promtool-checked
# separately), so the live state is normally `firing`; `pending` is also
# accepted here for timing slack. Firing notification delivery to
# Alertmanager is asserted by the alertmanager-firing phase.
summary = (
    "Prometheus down-state PASS: up{job=\"pgrust\"}==0 and "
    "up{job=\"pgrust-aux\"}==0, node up with watcher exit_code=2; "
    "PgrustInstanceDown state=%s (live test-copy for: 0s; production for: 2m "
    "covered by promtool rules test)\n" % state
)
(evidence / "prometheus-down-validation.txt").write_text(summary, encoding="utf-8")
(logs / "prometheus-down-validation.log").write_text(summary, encoding="utf-8")
print(summary, end="")
PY
}

"phase_${PHASE//-/_}"
