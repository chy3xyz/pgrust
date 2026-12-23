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
  prometheus-healthy  wait for both targets up, capture queries/rules/alerts.
  prometheus-observe  wait OBSERVE_SECONDS and re-check scrape stability.
  prometheus-down     verify up==0, PgrustInstanceDown pending/firing.

Environment overrides: EVIDENCE, LOGS, CERTS, AUX_URL, PROM_URL, EXPORTER_URL,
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
  native|native-down|exporter|prometheus-healthy|prometheus-observe|prometheus-down) ;;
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
        "pgrust" in active and "pgrust-aux" in active
        and active["pgrust"]["health"] == "up"
        and active["pgrust-aux"]["health"] == "up"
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
assert active["pgrust-aux"]["scrapeUrl"] == "https://127.0.0.1:9432/metrics", active["pgrust-aux"]

up = query("prometheus-query-up.json", "up")
up_by_job = {r["metric"].get("job"): r["value"][1] for r in up}
assert up_by_job.get("pgrust") == "1" and up_by_job.get("pgrust-aux") == "1", up_by_job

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
assert len(all_rules) == 39, len(all_rules)
assert all(rule.get("type") == "alerting" for rule in all_rules), [r.get("type") for r in all_rules]
assert all(rule.get("health") != "err" for rule in all_rules), [r["name"] for r in all_rules if r.get("health") == "err"]

alerts_raw = fetch("/api/v1/alerts")
save("prometheus-alerts-healthy.json", alerts_raw)
alerts = json.loads(alerts_raw)["data"]["alerts"]
assert not alerts, alerts

save("prometheus-query-liveness.json", fetch("/api/v1/query", {"query": "pgrust_instance_aux_liveness_seq"}))
summary = (
    "Prometheus healthy PASS: targets pgrust+pgrust-aux up; native 26 series; "
    "SQL exporter 10 metric names present; 39 alert rules in 7 groups; 0 alerts; "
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

up = query("prometheus-query-up-after.json", "up")
up_by_job = {r["metric"].get("job"): r["value"][1] for r in up}
assert up_by_job == {"pgrust": "1", "pgrust-aux": "1"}, up_by_job

count_aux = query(
    "prometheus-query-scrape-count-aux.json",
    'count_over_time(up{job="pgrust-aux"}[2m])',
)
count_sql = query(
    "prometheus-query-scrape-count-sql.json",
    'count_over_time(up{job="pgrust"}[2m])',
)
aux_scrapes = float(count_aux[0]["value"][1])
sql_scrapes = float(count_sql[0]["value"][1])
assert aux_scrapes >= 2, "aux scrapes over observation window: %r" % aux_scrapes
assert sql_scrapes >= 2, "exporter scrapes over observation window: %r" % sql_scrapes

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
    "Prometheus stability PASS: %d aux scrapes / %d exporter scrapes in 2m window; "
    "both targets still up; liveness_seq advanced %.0f -> %.0f; 0 alerts\n"
) % (aux_scrapes, sql_scrapes, prev_seq, cur_seq)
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
# The shipped rule has `for: 2m`; a short live drill observes `pending`,
# while promtool unit tests cover the firing transition after 2m.
summary = (
    "Prometheus down-state PASS: up{job=\"pgrust\"}==0 and "
    "up{job=\"pgrust-aux\"}==0; PgrustInstanceDown state=%s "
    "(for: 2m firing transition covered by promtool rules test)\n" % state
)
(evidence / "prometheus-down-validation.txt").write_text(summary, encoding="utf-8")
(logs / "prometheus-down-validation.log").write_text(summary, encoding="utf-8")
print(summary, end="")
PY
}

"phase_${PHASE//-/_}"
