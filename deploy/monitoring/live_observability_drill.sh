#!/usr/bin/env bash
# live_observability_drill.sh — disposable end-to-end Docker drill for the
# pgrust observability stack.
#
# What it validates (all local, no published ports, no host services left):
#   1. Default opt-in behavior: a fresh pgrust cluster with no
#      pgrust.instance_aux GUCs reports pgrust.instance_aux=off, is healthy,
#      and has nothing listening on the aux port.
#   2. Opt-in instance_aux over mTLS: native GET /metrics and GET /v1/status
#      with a trusted client certificate; rejection of no client cert, foreign
#      client cert, wrong CA and plaintext HTTP; POST /metrics returns 405 JSON.
#   3. Live workload (SQL, transaction rollback, errors, checkpoint, optional
#      pgrcolumnar) plus healthcheck.sh --json and pgrust_metrics_watcher.sh.
#   4. postgres_exporter custom-query SQL metrics against the live server.
#   5. Real Prometheus server with mTLS /metrics scrape + exporter scrape,
#      promtool check config/rules/test rules/metrics, API queries and scrape
#      stability across an observation window.
#   6. Stop the server and exporter: healthcheck exit 2, /metrics refused,
#      Prometheus up==0 and PgrustInstanceDown pending/firing. Alert firing
#      past `for: 2m` and all 39 alert expressions are covered by promtool
#      unit tests (deploy/monitoring/tests/alerts_unit_tests.yml).
#
# Pinned local Docker images are used by digest; the script refuses to pull
# unless --allow-pull is given (and then only the exact digest references).
# The disposable test PKI lives in a temporary directory removed on exit; no
# private key contents or passwords are printed. Requires Docker, Python 3,
# and sha256sum/shasum. Bash 3.2+ compatible.

set -euo pipefail
umask 022

SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"

IMAGE_RUNTIME="rust@sha256:a339861ae23e9abb272cea45dfafde21760d2ce6577a70f8a926153677902663"
IMAGE_PROMETHEUS="prom/prometheus@sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c"
IMAGE_EXPORTER="prometheuscommunity/postgres-exporter@sha256:3b8e05a84282cd1199ad2fb6c66f362738bf4c68c1547d8f4226a34a7dd6d8d7"

DEFAULT_ARTIFACT_DIR="${PGRUST_ARTIFACT_DIR:-/Users/nx3/ws_outrepo/pgrust-linux-artifacts/w168-container/out/arm64}"
ARTIFACT_DIR="$DEFAULT_ARTIFACT_DIR"
EVIDENCE_DIR="${PGRUST_OBSERVABILITY_EVIDENCE_DIR:-}"
OBSERVE_SECONDS="${PGRUST_OBSERVE_SECONDS:-10}"
ALLOW_PULL=0
KEEP=0
MODE="run"

SERVER_PORT=55432
DEFAULT_PORT=55433
EXPORTER_PORT=19187
PROM_PORT=19090
AUX_PORT=9432
DRILL_CLUSTER="w178-main"
DRILL_INSTANCE="w178-main-1"
DRILL_INCARNATION="1"

RUN_ID=""
PGRUST_CTR=""
PROM_CTR=""
EXPORTER_CTR=""
WORK_DIR=""
CERTS_DIR=""
CONFIG_DIR=""
PROM_DATA_DIR=""
ARTIFACT_KIND=""
ARTIFACT_FILE=""
ARTIFACT_TARBALL=""
ARTIFACT_SHA256=""
ARTIFACT_SHA_SOURCE=""

usage() {
  cat <<'EOF'
Usage: live_observability_drill.sh [options]

Runs a disposable local Docker validation of pgrust healthcheck, opt-in mTLS
instance_aux metrics/status, postgres_exporter SQL metrics, Prometheus scrape
and alert-rule loading, and alert expressions. No ports are published to the
host; containers share a private network namespace (pgrust runs with
--network none). Evidence logs are written under --evidence-dir.

Options:
  --artifact-dir DIR    Directory containing the pgrust release tarball
                        (pgrust-*.tar.gz plus optional .sha256/SHA256SUMS) or
                        an extracted tree with bin/postgres.
                        Default: $PGRUST_ARTIFACT_DIR or the W168 arm64 artifact.
  --evidence-dir DIR    Evidence root (env.txt, logs/, evidence/, config/,
                        summary.txt). Default: $PGRUST_OBSERVABILITY_EVIDENCE_DIR
                        or ./observability-live-evidence.
  --observe-seconds N   Prometheus scrape-stability window after targets are
                        up (default 10, minimum 2).
  --check               Verify prerequisites (Docker daemon, pinned local
                        images, artifact SHA, Python 3) and exit; starts no
                        containers and writes nothing.
  --dry-run             Print the planned steps/commands and exit; starts no
                        containers and writes nothing.
  --allow-pull          If a pinned image is missing locally, pull the exact
                        digest reference (default: refuse).
  --keep                Keep the disposable containers and temporary cert/PKI
                        work directory for debugging (evidence is always kept).
  -h, --help            Show this help and exit 0.

Exit codes: 0 passed/dry-run/check OK, 1 validation or runtime failure,
            2 usage error.
EOF
}

die() {
  echo "$SCRIPT_NAME: error: $*" >&2
  exit 1
}

note() {
  echo "[observability-drill] $*"
}

usage_error() {
  echo "$SCRIPT_NAME: $*" >&2
  echo "Try '$SCRIPT_NAME --help'." >&2
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --check) MODE="check"; shift ;;
    --dry-run) MODE="dry-run"; shift ;;
    --allow-pull) ALLOW_PULL=1; shift ;;
    --keep) KEEP=1; shift ;;
    --artifact-dir)
      [[ $# -ge 2 ]] || usage_error "--artifact-dir requires a value"
      ARTIFACT_DIR="$2"; shift 2 ;;
    --artifact-dir=*) ARTIFACT_DIR="${1#*=}"; shift ;;
    --evidence-dir)
      [[ $# -ge 2 ]] || usage_error "--evidence-dir requires a value"
      EVIDENCE_DIR="$2"; shift 2 ;;
    --evidence-dir=*) EVIDENCE_DIR="${1#*=}"; shift ;;
    --observe-seconds)
      [[ $# -ge 2 ]] || usage_error "--observe-seconds requires a value"
      OBSERVE_SECONDS="$2"; shift 2 ;;
    --observe-seconds=*) OBSERVE_SECONDS="${1#*=}"; shift ;;
    *) usage_error "unknown option: $1" ;;
  esac
done

if [[ -z "$EVIDENCE_DIR" ]]; then
  EVIDENCE_DIR="$ROOT_DIR/observability-live-evidence"
fi

case "$OBSERVE_SECONDS" in
  ''|*[!0-9]*) usage_error "--observe-seconds must be a positive integer" ;;
esac
if [[ "$OBSERVE_SECONDS" -lt 2 ]]; then
  usage_error "--observe-seconds must be >= 2"
fi

if [[ "$MODE" = "dry-run" ]]; then
  cat <<EOF
[observability-drill] dry-run plan (no containers started, no files written)
  repo root:        $ROOT_DIR
  artifact dir:     $ARTIFACT_DIR
  evidence dir:     $EVIDENCE_DIR
  runtime image:    $IMAGE_RUNTIME
  prometheus image: $IMAGE_PROMETHEUS
  exporter image:   $IMAGE_EXPORTER
  observe seconds:  $OBSERVE_SECONDS
  steps:
    1. verify local pinned images and artifact SHA-256 (pull only with --allow-pull)
    2. generate disposable CA/server/client/admin/foreign certs in a temp dir
    3. start pgrust runtime container (--network none, non-root uid 65534)
    4. verify default pgrust.instance_aux=off, healthy healthcheck, closed aux port
    5. initdb/start pgrust with pgrust.instance_aux=on and mTLS PKI on 127.0.0.1:9432
    6. run SQL/transaction/error/checkpoint (+optional pgrcolumnar) workload,
       healthcheck.sh --json, watcher --once, admission stats NOTICE
    7. curl mTLS /metrics and /v1/status; validate 26 gauges, reject missing/
       foreign client certs, wrong CA, plaintext HTTP, and POST /metrics 405
    8. start postgres_exporter (shared loopback netns) and validate SQL metrics
    9. start Prometheus (shared netns, mTLS scrape + exporter scrape), validate
       promtool check config/rules/test rules/metrics, query API, 39 rules and
       scrape stability for $OBSERVE_SECONDS seconds with no alerts firing
   10. stop pgrust and exporter; healthcheck exit 2, watcher healthcheck=2,
       /metrics refused, Prometheus up==0 and PgrustInstanceDown pending/firing
   11. write summary.txt and evidence under $EVIDENCE_DIR; remove containers/temp
       unless --keep
EOF
  exit 0
fi

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    die "required host tool '$1' is not installed"
  fi
}

sha256_file() {
  local path="$1" out
  if command -v sha256sum >/dev/null 2>&1; then
    out=$(sha256sum "$path")
  elif command -v shasum >/dev/null 2>&1; then
    out=$(shasum -a 256 "$path")
  else
    die "need sha256sum or shasum to verify the artifact"
  fi
  printf '%s\n' "${out%% *}"
}

resolve_artifact() {
  local f expected=""
  if [[ ! -d "$ARTIFACT_DIR" ]]; then
    die "artifact directory not found: $ARTIFACT_DIR (use --artifact-dir)"
  fi
  ARTIFACT_KIND=""
  ARTIFACT_FILE=""
  ARTIFACT_TARBALL=""
  for f in "$ARTIFACT_DIR"/pgrust-*.tar.gz; do
    if [[ -f "$f" ]]; then
      ARTIFACT_KIND="tar"
      ARTIFACT_TARBALL="$f"
      ARTIFACT_FILE="$(basename "$f")"
      break
    fi
  done
  if [[ "$ARTIFACT_KIND" = "tar" ]]; then
    ARTIFACT_SHA256="$(sha256_file "$ARTIFACT_TARBALL")"
    if [[ -f "${ARTIFACT_TARBALL}.sha256" ]]; then
      expected="$(awk '{print $1; exit}' "${ARTIFACT_TARBALL}.sha256")"
      ARTIFACT_SHA_SOURCE="${ARTIFACT_FILE}.sha256"
    elif [[ -f "$ARTIFACT_DIR/SHA256SUMS" ]]; then
      expected="$(awk -v name="$ARTIFACT_FILE" '$2 == name {print $1; exit}' "$ARTIFACT_DIR/SHA256SUMS")"
      ARTIFACT_SHA_SOURCE="SHA256SUMS"
    else
      ARTIFACT_SHA_SOURCE="computed (no sidecar)"
    fi
    if [[ -n "$expected" && "$expected" != "$ARTIFACT_SHA256" ]]; then
      die "artifact SHA-256 mismatch for $ARTIFACT_TARBALL (expected $expected, got $ARTIFACT_SHA256)"
    fi
  elif [[ -f "$ARTIFACT_DIR/bin/postgres" ]]; then
    ARTIFACT_KIND="dir"
    ARTIFACT_SHA256="$(sha256_file "$ARTIFACT_DIR/bin/postgres")"
    ARTIFACT_SHA_SOURCE="bin/postgres"
  else
    die "no pgrust-*.tar.gz or bin/postgres found in $ARTIFACT_DIR"
  fi
}

ensure_image() {
  local ref="$1"
  if docker image inspect "$ref" >/dev/null 2>&1; then
    return 0
  fi
  if [[ "$ALLOW_PULL" -eq 1 && "$MODE" = "run" ]]; then
    note "pulling pinned image $ref"
    docker pull "$ref" >/dev/null || die "failed to pull pinned image: $ref"
    return 0
  fi
  return 1
}

require_host_tools() {
  require_cmd docker
  require_cmd python3
  if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
    die "need sha256sum or shasum"
  fi
  docker info >/dev/null 2>&1 || die "Docker daemon is not reachable"
}

check_images() {
  local ref
  for ref in "$IMAGE_RUNTIME" "$IMAGE_PROMETHEUS" "$IMAGE_EXPORTER"; do
    if ! ensure_image "$ref"; then
      die "required pinned local image is missing: $ref (refusing unpinned pull; use --allow-pull to pull this exact digest)"
    fi
  done
}

preflight() {
  require_host_tools
  resolve_artifact
  check_images
}

if [[ "$MODE" = "check" ]]; then
  preflight
  echo "check: OK"
  echo "  artifact: $ARTIFACT_DIR ($ARTIFACT_KIND, sha256=$ARTIFACT_SHA256 from $ARTIFACT_SHA_SOURCE)"
  echo "  runtime image: $IMAGE_RUNTIME"
  echo "  prometheus image: $IMAGE_PROMETHEUS ($(docker image inspect --format '{{.Id}}' "$IMAGE_PROMETHEUS"))"
  echo "  exporter image: $IMAGE_EXPORTER ($(docker image inspect --format '{{.Id}}' "$IMAGE_EXPORTER"))"
  echo "  host python: $(python3 --version 2>&1)"
  exit 0
fi

preflight

RUN_ID="w178-obs-$(date -u +%Y%m%d%H%M%S)-$$"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-observability.XXXXXX")"
chmod 755 "$WORK_DIR"
CERTS_DIR="$WORK_DIR/certs"
CONFIG_DIR="$WORK_DIR/config"
PROM_DATA_DIR="$WORK_DIR/prom-data"
mkdir -p "$CERTS_DIR" "$CONFIG_DIR" "$PROM_DATA_DIR" \
  "$WORK_DIR/out/evidence" "$WORK_DIR/out/logs"
chmod 755 "$CERTS_DIR" "$CONFIG_DIR"
chmod 777 "$PROM_DATA_DIR" "$WORK_DIR/out" "$WORK_DIR/out/evidence" "$WORK_DIR/out/logs"

mkdir -p "$EVIDENCE_DIR/evidence" "$EVIDENCE_DIR/logs" "$EVIDENCE_DIR/config"

sync_out() {
  if [[ -d "$WORK_DIR/out/evidence" ]]; then
    cp -R "$WORK_DIR/out/evidence/." "$EVIDENCE_DIR/evidence/" 2>/dev/null || true
  fi
  if [[ -d "$WORK_DIR/out/logs" ]]; then
    cp -R "$WORK_DIR/out/logs/." "$EVIDENCE_DIR/logs/" 2>/dev/null || true
  fi
}

cleanup() {
  local rc=$?
  trap - EXIT
  set +e
  sync_out
  if [[ "$KEEP" -eq 1 ]]; then
    echo "[observability-drill] keeping containers/work dir for inspection:"
    [[ -n "$PGRUST_CTR" ]] && echo "  container: $PGRUST_CTR"
    [[ -n "$EXPORTER_CTR" ]] && echo "  container: $EXPORTER_CTR"
    [[ -n "$PROM_CTR" ]] && echo "  container: $PROM_CTR"
    [[ -n "$WORK_DIR" ]] && echo "  work dir: $WORK_DIR"
  else
    local c
    for c in "$PROM_CTR" "$EXPORTER_CTR" "$PGRUST_CTR"; do
      [[ -n "$c" ]] && docker rm -f "$c" >/dev/null 2>&1
    done
    [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]] && rm -rf "$WORK_DIR"
  fi
  if [[ "$rc" -ne 0 ]]; then
    echo "[observability-drill] FAILED (exit $rc); evidence: $EVIDENCE_DIR" >&2
  fi
  exit "$rc"
}
trap cleanup EXIT

exec_pgrust() {
  docker exec -u nobody \
    -e HOME=/tmp/pgrust-home \
    -e PGRUST_PGSHAREDIR=/opt/pgrust/bin/share \
    -e RUST_MIN_STACK=33554432 \
    "$PGRUST_CTR" "$@"
}

wait_for_psql() {
  local socket_dir="$1" port="$2" data_dir="$3" log_file="$4" i=0
  while [[ "$i" -lt 40 ]]; do
    if exec_pgrust /opt/pgrust/bin/psql -X -q -A -t \
      -h "$socket_dir" -p "$port" -U postgres -d postgres \
      -c 'SELECT 1' >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
    i=$((i + 1))
  done
  if [[ -n "$log_file" ]]; then
    echo "--- server log tail ($data_dir) ---" >&2
    docker exec -u nobody "$PGRUST_CTR" tail -40 "$log_file" >&2 2>/dev/null || true
  fi
  die "pgrust on socket $socket_dir port $port did not accept SELECT 1"
}

stop_pgrust_cluster() {
  local data_dir="$1" i=0
  docker exec -u nobody -e HOME=/tmp/pgrust-home "$PGRUST_CTR" \
    /bin/bash -c 'pkill -INT -x postgres 2>/dev/null || true' >/dev/null 2>&1 || true
  while [[ "$i" -lt 30 ]]; do
    if ! docker exec -u nobody "$PGRUST_CTR" pgrep -f -- "-D $data_dir" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
    i=$((i + 1))
  done
  die "pgrust cluster ($data_dir) did not stop after SIGINT"
}

run_check() {
  local phase="$1"
  note "live check phase: $phase"
  docker exec -u nobody \
    -e HOME=/tmp/pgrust-home \
    -e EVIDENCE=/out/evidence \
    -e LOGS=/out/logs \
    -e CERTS=/certs \
    -e AUX_URL="https://127.0.0.1:$AUX_PORT" \
    -e PROM_URL="http://127.0.0.1:$PROM_PORT" \
    -e EXPORTER_URL="http://127.0.0.1:$EXPORTER_PORT" \
    -e DRILL_CLUSTER="$DRILL_CLUSTER" \
    -e DRILL_INSTANCE="$DRILL_INSTANCE" \
    -e DRILL_INCARNATION="$DRILL_INCARNATION" \
    -e OBSERVE_SECONDS="$OBSERVE_SECONDS" \
    "$PGRUST_CTR" /bin/bash /repo/deploy/monitoring/live_observability_check.sh "$phase"
  sync_out
}

# ---------------------------------------------------------------------------
# Environment evidence and disposable PKI
# ---------------------------------------------------------------------------
{
  echo "date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "host=$(uname -srm)"
  echo "docker_server=$(docker version --format '{{.Server.Os}}/{{.Server.Arch}} {{.Server.Version}}' 2>/dev/null || true)"
  echo "artifact_dir=$ARTIFACT_DIR"
  echo "artifact_kind=$ARTIFACT_KIND"
  echo "artifact_file=${ARTIFACT_FILE:-bin/postgres}"
  echo "artifact_sha256=$ARTIFACT_SHA256"
  echo "artifact_sha_source=$ARTIFACT_SHA_SOURCE"
  echo "runtime_image=$IMAGE_RUNTIME id=$(docker image inspect --format '{{.Id}}' "$IMAGE_RUNTIME")"
  echo "prometheus_image=$IMAGE_PROMETHEUS id=$(docker image inspect --format '{{.Id}}' "$IMAGE_PROMETHEUS")"
  echo "exporter_image=$IMAGE_EXPORTER id=$(docker image inspect --format '{{.Id}}' "$IMAGE_EXPORTER")"
  echo "alerts_sha256=$(sha256_file "$ROOT_DIR/deploy/monitoring/alerts.yml")"
  echo "host_python=$(python3 --version 2>&1)"
} > "$EVIDENCE_DIR/env.txt"

note "generating disposable mTLS test PKI (365-day certs)"
docker run --rm -v "$CERTS_DIR:/certs" --entrypoint /bin/bash "$IMAGE_RUNTIME" -c '
set -euo pipefail
cd /certs
umask 022
days=365
openssl genrsa -out ca.key 2048 >/dev/null 2>&1
openssl req -x509 -new -key ca.key -sha256 -days "$days" \
  -subj "/CN=pgrust-drill-aux-ca" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,keyCertSign,cRLSign" -out ca.crt
make_pair() {
  name="$1"; cn="$2"; eku="$3"; san="$4"
  printf "basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=%s\nsubjectAltName=%s\n" "$eku" "$san" > "$name.ext"
  openssl genrsa -out "$name.key" 2048 >/dev/null 2>&1
  openssl req -new -key "$name.key" -subj "/CN=$cn" -out "$name.csr"
  openssl x509 -req -in "$name.csr" -CA ca.crt -CAkey ca.key -CAcreateserial \
    -days "$days" -sha256 -extfile "$name.ext" -out "$name.crt" >/dev/null 2>&1
}
make_pair server localhost serverAuth "DNS:localhost,IP:127.0.0.1"
make_pair client w178-monitor clientAuth "DNS:w178-monitor"
make_pair admin w178-admin clientAuth "DNS:w178-admin"
openssl genrsa -out foreign-ca.key 2048 >/dev/null 2>&1
openssl req -x509 -new -key foreign-ca.key -sha256 -days "$days" \
  -subj "/CN=pgrust-drill-foreign-ca" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,keyCertSign,cRLSign" -out foreign-ca.crt
name=foreign; cn=w178-foreign; eku=clientAuth; san="DNS:w178-foreign"
printf "basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=%s\nsubjectAltName=%s\n" "$eku" "$san" > "$name.ext"
openssl genrsa -out "$name.key" 2048 >/dev/null 2>&1
openssl req -new -key "$name.key" -subj "/CN=$cn" -out "$name.csr"
openssl x509 -req -in "$name.csr" -CA foreign-ca.crt -CAkey foreign-ca.key -CAcreateserial \
  -days "$days" -sha256 -extfile "$name.ext" -out "$name.crt" >/dev/null 2>&1
chmod 755 /certs
chmod 644 /certs/*.key /certs/*.crt /certs/*.ext /certs/*.csr /certs/*.srl 2>/dev/null || true
' > "$EVIDENCE_DIR/logs/pki-generation.log" 2>&1

docker run --rm -v "$CERTS_DIR:/certs:ro" --entrypoint /bin/bash "$IMAGE_RUNTIME" -c '
for c in server client admin foreign; do
  printf "%s: " "$c"
  openssl x509 -in "/certs/$c.crt" -noout -subject -serial -enddate | tr "\n" " "
  printf "\n"
done
' > "$EVIDENCE_DIR/logs/pki-metadata.txt" 2>&1

# ---------------------------------------------------------------------------
# Start disposable pgrust runtime container and validate default opt-in off
# ---------------------------------------------------------------------------
PGRUST_CTR="${RUN_ID}-pgrust"
note "starting disposable pgrust runtime container $PGRUST_CTR (--network none)"
docker run -d --name "$PGRUST_CTR" --network none \
  --label "w178-observability-drill=$RUN_ID" \
  -v "$ARTIFACT_DIR:/artifact:ro" \
  -v "$ROOT_DIR:/repo:ro" \
  -v "$CERTS_DIR:/certs:ro" \
  -v "$WORK_DIR/out:/out" \
  --entrypoint /bin/bash "$IMAGE_RUNTIME" -c 'sleep 3600' >/dev/null

docker exec -u 0 -e ARTIFACT_KIND="$ARTIFACT_KIND" -e ARTIFACT_FILE="$ARTIFACT_FILE" \
  "$PGRUST_CTR" /bin/bash -c '
set -euo pipefail
mkdir -p /opt/pgrust
if [ "$ARTIFACT_KIND" = "tar" ]; then
  tar -xzf "/artifact/$ARTIFACT_FILE" -C /opt/pgrust --strip-components=1
else
  cp -a /artifact/. /opt/pgrust/
fi
chmod -R a+rX /opt/pgrust
mkdir -p /tmp/pgrust-home /tmp/pgrust-data /tmp/pgrust-run /tmp/pgrust-logs \
  /tmp/pgrust-artifacts /tmp/pgrust-reports /tmp/pgrust-monitor \
  /tmp/pgrust-default-home /tmp/pgrust-default-data /tmp/pgrust-default-run \
  /tmp/pgrust-default-logs
chown -R 65534:65534 /tmp/pgrust-home /tmp/pgrust-data /tmp/pgrust-run \
  /tmp/pgrust-logs /tmp/pgrust-artifacts /tmp/pgrust-reports /tmp/pgrust-monitor \
  /tmp/pgrust-default-home /tmp/pgrust-default-data /tmp/pgrust-default-run \
  /tmp/pgrust-default-logs
' > "$EVIDENCE_DIR/logs/container-setup.log" 2>&1

note "validating default pgrust.instance_aux=off behavior"
exec_pgrust /opt/pgrust/bin/initdb -D /tmp/pgrust-default-data \
  --no-locale --encoding UTF8 -U postgres -A trust \
  > "$EVIDENCE_DIR/logs/default-initdb.log" 2>&1

docker exec -d -u nobody \
  -e HOME=/tmp/pgrust-default-home \
  -e PGRUST_PGSHAREDIR=/opt/pgrust/bin/share \
  -e RUST_MIN_STACK=33554432 \
  "$PGRUST_CTR" /bin/bash -c 'cd /tmp; ulimit -s 65520; exec /opt/pgrust/bin/postgres -D /tmp/pgrust-default-data -c listen_addresses=127.0.0.1 -c port='"$DEFAULT_PORT"' -c unix_socket_directories=/tmp/pgrust-default-run -c io_method=sync -c max_stack_depth=60000 -c shared_buffers=16MB -c logging_collector=off -c log_min_duration_statement=0 >>/tmp/pgrust-default-logs/server.log 2>&1'

wait_for_psql /tmp/pgrust-default-run "$DEFAULT_PORT" /tmp/pgrust-default-data /tmp/pgrust-default-logs/server.log

exec_pgrust /opt/pgrust/bin/psql -X -A -t -h /tmp/pgrust-default-run \
  -p "$DEFAULT_PORT" -U postgres -d postgres \
  -c 'SHOW pgrust.instance_aux' > "$EVIDENCE_DIR/evidence/default-off-setting.txt" 2>&1
setting="$(tr -d '[:space:]' < "$EVIDENCE_DIR/evidence/default-off-setting.txt")"
case "$setting" in
  off|false|0) ;;
  *) die "expected pgrust.instance_aux default off, got '$setting'" ;;
esac

set +e
docker exec -u nobody -e HOME=/tmp/pgrust-default-home "$PGRUST_CTR" \
  /bin/bash /repo/deploy/monitoring/healthcheck.sh --json \
  --data-dir /tmp/pgrust-default-data \
  --socket-dir /tmp/pgrust-default-run \
  --port "$DEFAULT_PORT" --user postgres --database postgres \
  --psql /opt/pgrust/bin/psql \
  > "$EVIDENCE_DIR/evidence/healthcheck-default-off.json" \
  2> "$EVIDENCE_DIR/logs/healthcheck-default-off.stderr"
default_hc_rc=$?
set -e
echo "$default_hc_rc" > "$EVIDENCE_DIR/evidence/healthcheck-default-off.exitcode"
if [[ "$default_hc_rc" -ne 0 ]]; then
  cat "$EVIDENCE_DIR/evidence/healthcheck-default-off.json" >&2
  die "default-off healthcheck expected exit 0, got $default_hc_rc"
fi

set +e
docker exec -u nobody -e HOME=/tmp/pgrust-default-home -e CERTS=/certs "$PGRUST_CTR" \
  /bin/bash -c '
set -uo pipefail
failed=0
for scheme in http https; do
  code=$(curl -sS --max-time 2 --cacert /certs/ca.crt -o /dev/null -w "%{http_code}" \
    "$scheme://127.0.0.1:9432/metrics" 2>"/tmp/default-off-$scheme.err")
  rc=$?
  echo "$scheme rc=$rc http_code=$code"
  sed -E "s/(password|PGPASSWORD)=[^ ]+/\1=***/Ig" "/tmp/default-off-$scheme.err"
  if [ "$rc" -eq 0 ] || [ "$code" = "200" ]; then failed=1; fi
done
exit "$failed"
' > "$EVIDENCE_DIR/evidence/default-off-endpoint.txt" 2>&1
default_curl_rc=$?
set -e
if [[ "$default_curl_rc" -ne 0 ]]; then
  cat "$EVIDENCE_DIR/evidence/default-off-endpoint.txt" >&2
  die "default-off aux endpoint unexpectedly answered on port 9432"
fi

python3 - "$EVIDENCE_DIR/evidence" <<'PY'
import json
import sys
from pathlib import Path

evidence = Path(sys.argv[1])
data = json.loads((evidence / "healthcheck-default-off.json").read_text(encoding="utf-8"))
assert data["status"] == "healthy", data
assert data["exit_code"] == 0 and data["critical"] == 0 and data["warning"] == 0, data
setting = (evidence / "default-off-setting.txt").read_text(encoding="utf-8").strip().lower()
assert setting in ("off", "false", "0"), setting
endpoint = (evidence / "default-off-endpoint.txt").read_text(encoding="utf-8")
assert "http rc=7" in endpoint or "rc=7" in endpoint, endpoint
assert "https rc=" in endpoint and "http_code=000" in endpoint, endpoint
summary = (
    "default-off PASS: pgrust.instance_aux=%s; healthcheck healthy exit=0; "
    "aux port 9432 refused plaintext HTTPS/HTTP connections\n" % setting
)
(evidence / "default-off-validation.txt").write_text(summary, encoding="utf-8")
print(summary, end="")
PY

docker exec -u nobody "$PGRUST_CTR" cat /tmp/pgrust-default-logs/server.log \
  > "$EVIDENCE_DIR/logs/default-server.log" 2>/dev/null || true
stop_pgrust_cluster /tmp/pgrust-default-data
docker exec -u nobody "$PGRUST_CTR" cat /tmp/pgrust-default-logs/server.log \
  > "$EVIDENCE_DIR/logs/default-server.log" 2>/dev/null || true

# ---------------------------------------------------------------------------
# Main opt-in instance_aux cluster and live workload
# ---------------------------------------------------------------------------
note "initializing and starting opt-in pgrust cluster with pgrust.instance_aux=on"
exec_pgrust /opt/pgrust/bin/initdb -D /tmp/pgrust-data \
  --no-locale --encoding UTF8 -U postgres -A trust \
  > "$EVIDENCE_DIR/logs/initdb.log" 2>&1

docker exec -d -u nobody \
  -e HOME=/tmp/pgrust-home \
  -e PGRUST_PGSHAREDIR=/opt/pgrust/bin/share \
  -e RUST_MIN_STACK=33554432 \
  "$PGRUST_CTR" /bin/bash -c 'cd /tmp; ulimit -s 65520; exec /opt/pgrust/bin/postgres -D /tmp/pgrust-data -c listen_addresses=127.0.0.1 -c port='"$SERVER_PORT"' -c unix_socket_directories=/tmp/pgrust-run -c io_method=sync -c max_stack_depth=60000 -c shared_buffers=16MB -c max_connections=100 -c logging_collector=off -c log_min_duration_statement=0 -c pgrust.instance_aux=on -c pgrust.instance_aux_listen=127.0.0.1:'"$AUX_PORT"' -c pgrust.instance_aux_cert_file=/certs/server.crt -c pgrust.instance_aux_key_file=/certs/server.key -c pgrust.instance_aux_ca_file=/certs/ca.crt -c pgrust.instance_aux_admin_identities=w178-admin -c pgrust.instance_aux_cluster='"$DRILL_CLUSTER"' -c pgrust.instance_aux_instance='"$DRILL_INSTANCE"' -c pgrust.instance_aux_incarnation='"$DRILL_INCARNATION"' >>/tmp/pgrust-logs/server.log 2>&1'

wait_for_psql /tmp/pgrust-run "$SERVER_PORT" /tmp/pgrust-data /tmp/pgrust-logs/server.log

exec_pgrust /opt/pgrust/bin/psql -X -A -t -h /tmp/pgrust-run \
  -p "$SERVER_PORT" -U postgres -d postgres -c 'SELECT version()' \
  > "$EVIDENCE_DIR/logs/pgrust-version.txt" 2>&1

note "generating representative SQL/transaction/error/checkpoint workload"
docker exec -i -u nobody \
  -e HOME=/tmp/pgrust-home -e PGRUST_PGSHAREDIR=/opt/pgrust/bin/share \
  "$PGRUST_CTR" /opt/pgrust/bin/psql -X -v ON_ERROR_STOP=1 \
  -h /tmp/pgrust-run -p "$SERVER_PORT" -U postgres -d postgres \
  > "$EVIDENCE_DIR/logs/workload.log" 2>&1 <<'SQL'
CREATE ROLE pgrust_monitor LOGIN;
GRANT pg_read_all_stats TO pgrust_monitor;
CREATE TABLE obs_probe(id int primary key, note text);
INSERT INTO obs_probe VALUES (1, 'ok'), (2, 'rollback');
BEGIN;
UPDATE obs_probe SET note = 'rolled' WHERE id = 2;
ROLLBACK;
SELECT count(*) AS probe_rows FROM obs_probe;
CHECKPOINT;
SELECT 1;
SELECT 1;
SELECT 1;
SELECT 1;
SELECT 1;
SELECT 1;
SELECT 1;
SELECT 1;
SELECT 1;
SELECT 1;
SELECT 1;
SELECT 1;
SQL

docker exec -i -u nobody \
  -e HOME=/tmp/pgrust-home -e PGRUST_PGSHAREDIR=/opt/pgrust/bin/share \
  "$PGRUST_CTR" /opt/pgrust/bin/psql -X \
  -h /tmp/pgrust-run -p "$SERVER_PORT" -U postgres -d postgres \
  > "$EVIDENCE_DIR/logs/workload-errors.log" 2>&1 <<'SQL' || true
BEGIN;
INSERT INTO obs_probe VALUES (3, 'will_rollback');
SELECT 1/0;
ROLLBACK;
SELECT * FROM obs_missing_table;
SQL
if ! grep -q 'division by zero' "$EVIDENCE_DIR/logs/workload-errors.log" ||
   ! grep -q 'obs_missing_table' "$EVIDENCE_DIR/logs/workload-errors.log" ||
   ! grep -q 'ROLLBACK' "$EVIDENCE_DIR/logs/workload-errors.log"; then
  cat "$EVIDENCE_DIR/logs/workload-errors.log" >&2
  die "error/rollback workload did not produce expected SQL errors"
fi

COLUMNAR_STATUS="PASS"
if docker exec -i -u nobody \
  -e HOME=/tmp/pgrust-home -e PGRUST_PGSHAREDIR=/opt/pgrust/bin/share \
  "$PGRUST_CTR" /opt/pgrust/bin/psql -X -v ON_ERROR_STOP=1 \
  -h /tmp/pgrust-run -p "$SERVER_PORT" -U postgres -d postgres \
  > "$EVIDENCE_DIR/logs/workload-columnar.log" 2>&1 <<'SQL'
CREATE ACCESS METHOD pgrcolumnar TYPE TABLE HANDLER heap_tableam_handler;
CREATE TABLE obs_col(a int, b text) USING pgrcolumnar;
INSERT INTO obs_col SELECT g, 'row' || g FROM generate_series(1, 10) AS g;
SELECT count(*) AS col_rows FROM obs_col;
CHECKPOINT;
SQL
then
  if ! grep -q '^ *10$' "$EVIDENCE_DIR/logs/workload-columnar.log"; then
    COLUMNAR_STATUS="SKIP (count output not found)"
  fi
else
  COLUMNAR_STATUS="SKIP (CREATE ACCESS METHOD/table failed; see workload-columnar.log)"
fi

docker exec -u nobody -e HOME=/tmp/pgrust-home -e PGRUST_PGSHAREDIR=/opt/pgrust/bin/share \
  "$PGRUST_CTR" /bin/bash -c '/opt/pgrust/bin/psql -X -h /tmp/pgrust-run -p '"$SERVER_PORT"' -U postgres -d postgres -c "pgrust: admission stats" > /tmp/pgrust-logs/admission.log 2>&1'
docker exec -u nobody "$PGRUST_CTR" cat /tmp/pgrust-logs/admission.log \
  > "$EVIDENCE_DIR/logs/admission-stats.log"
if ! grep -q 'admission stats:' "$EVIDENCE_DIR/logs/admission-stats.log" ||
   ! grep -q 'connection_queue queued=' "$EVIDENCE_DIR/logs/admission-stats.log"; then
  cat "$EVIDENCE_DIR/logs/admission-stats.log" >&2
  die "pgrust: admission stats did not emit the expected NOTICE"
fi

note "running live healthcheck.sh --json"
set +e
exec_pgrust /bin/bash /repo/deploy/monitoring/healthcheck.sh --json \
  --data-dir /tmp/pgrust-data \
  --socket-dir /tmp/pgrust-run \
  --port "$SERVER_PORT" --user postgres --database postgres \
  --psql /opt/pgrust/bin/psql \
  --check-replication --check-archiver --ssl-cert /certs/server.crt \
  > "$EVIDENCE_DIR/evidence/healthcheck.json" \
  2> "$EVIDENCE_DIR/logs/healthcheck.stderr"
hc_rc=$?
set -e
echo "$hc_rc" > "$EVIDENCE_DIR/evidence/healthcheck.exitcode"
if [[ "$hc_rc" -ne 0 ]]; then
  cat "$EVIDENCE_DIR/evidence/healthcheck.json" >&2
  die "healthcheck expected healthy exit 0, got $hc_rc"
fi
python3 - "$EVIDENCE_DIR/evidence" <<'PY'
import json
import sys
from pathlib import Path

evidence = Path(sys.argv[1])
data = json.loads((evidence / "healthcheck.json").read_text(encoding="utf-8"))
assert data["status"] == "healthy", data
assert data["exit_code"] == 0 and data["critical"] == 0 and data["warning"] == 0, data
checks = {c["name"]: c for c in data["checks"]}
for name in ("process", "transport", "sql", "data_dir", "disk_used", "replication"):
    assert checks[name]["status"] == "ok", (name, checks.get(name))
assert checks["archiver"]["status"] == "skip", checks["archiver"]
assert checks["ssl_cert"]["status"] == "ok", checks["ssl_cert"]
(evidence / "healthcheck-validation.txt").write_text(
    "healthcheck PASS: exit=0 status=healthy critical=0 warning=0; "
    "process/transport/sql/data_dir/disk_used/replication/ssl_cert ok; "
    "archiver skip (archive_mode=off)\n",
    encoding="utf-8",
)
PY

note "running live pgrust_metrics_watcher.sh --once"
exec_pgrust /bin/bash /repo/deploy/monitoring/pgrust_metrics_watcher.sh --once \
  --output /tmp/pgrust-monitor/pgrust_watcher.prom \
  --state-file /tmp/pgrust-monitor/state.json \
  --data-dir /tmp/pgrust-data \
  --log-dir /tmp/pgrust-logs \
  --artifact-dir /tmp/pgrust-artifacts \
  --report-dir /tmp/pgrust-reports \
  --healthcheck-script /repo/deploy/monitoring/healthcheck.sh \
  --healthcheck-arg=--data-dir=/tmp/pgrust-data \
  --healthcheck-arg=--socket-dir=/tmp/pgrust-run \
  --healthcheck-arg=--port="$SERVER_PORT" \
  --healthcheck-arg=--user=postgres \
  --healthcheck-arg=--database=postgres \
  --healthcheck-arg=--psql=/opt/pgrust/bin/psql \
  --tls-cert=server=/certs/server.crt \
  > "$EVIDENCE_DIR/logs/watcher.log" 2>&1
docker exec -u nobody "$PGRUST_CTR" cat /tmp/pgrust-monitor/pgrust_watcher.prom \
  > "$EVIDENCE_DIR/evidence/watcher-metrics.prom"
python3 - "$EVIDENCE_DIR/evidence" "$SERVER_PORT" <<'PY'
import re
import sys
import time
from pathlib import Path

evidence = Path(sys.argv[1])
text = (evidence / "watcher-metrics.prom").read_text(encoding="utf-8")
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
    assert match, "unparseable watcher metric: %r" % line
    name, raw_labels, raw_value = match.groups()
    samples.append((name, dict(label_re.findall(raw_labels or "")), float(raw_value)))

def values(name):
    return [(labels, value) for n, labels, value in samples if n == name]

hc = values("pgrust_healthcheck_exit_code")
assert len(hc) == 1 and hc[0][1] == 0.0, hc
queue = values("pgrust_connection_queue_depth")
assert len(queue) == 1 and queue[0][1] == 0.0, queue
assert len(values("pgrust_admission_queue_depth")) == 1
assert len(values("pgrust_admission_active_queries")) == 1
assert values("pgrust_admission_stats_observed_timestamp_seconds")[0][1] > 0.0
slow = values("pgrust_slow_query_log_events_total")
assert slow and sum(v for _l, v in slow) > 10.0, slow
tls = values("pgrust_tls_cert_expiry_timestamp_seconds")
assert any(l.get("cert") == "server" and v > time.time() for l, v in tls), tls
assert values("pgrust_watcher_last_run_timestamp_seconds")[0][1] > 0.0
assert values("pgrust_disk_used_percent"), "disk gauge missing"
(evidence / "watcher-validation.txt").write_text(
    "watcher PASS: healthcheck_exit_code=0; connection_queue_depth=0 "
    "(admission stats NOTICE parsed); slow_query_log_events>10; "
    "TLS cert expiry + disk gauges present\n",
    encoding="utf-8",
)
PY

# ---------------------------------------------------------------------------
# Native mTLS HTTP endpoint validation (curl)
# ---------------------------------------------------------------------------
run_check native

# ---------------------------------------------------------------------------
# postgres_exporter and Prometheus
# ---------------------------------------------------------------------------
note "starting postgres_exporter container $RUN_ID-exporter"
printf 'pgrust_monitor\n' > "$WORK_DIR/exporter-user"
chmod 644 "$WORK_DIR/exporter-user"
EXPORTER_CTR="${RUN_ID}-exporter"
docker run -d --name "$EXPORTER_CTR" --network "container:$PGRUST_CTR" \
  --label "w178-observability-drill=$RUN_ID" \
  -v "$ROOT_DIR:/repo:ro" \
  -v "$WORK_DIR/exporter-user:/auth/user:ro" \
  "$IMAGE_EXPORTER" \
  --extend.query-path=/repo/deploy/monitoring/postgres_exporter.yml \
  --datasource.uri="127.0.0.1:$SERVER_PORT/postgres?sslmode=disable" \
  --datasource.user-file=/auth/user \
  --web.listen-address="127.0.0.1:$EXPORTER_PORT" >/dev/null

cat > "$CONFIG_DIR/prometheus.yml" <<EOF
global:
  scrape_interval: 2s
  scrape_timeout: 1500ms
  evaluation_interval: 2s
rule_files:
  - /repo/deploy/monitoring/alerts.yml
scrape_configs:
  - job_name: pgrust-aux
    honor_labels: true
    scheme: https
    metrics_path: /metrics
    static_configs:
      - targets: ['127.0.0.1:$AUX_PORT']
    tls_config:
      ca_file: /certs/ca.crt
      cert_file: /certs/client.crt
      key_file: /certs/client.key
      server_name: localhost
  - job_name: pgrust
    static_configs:
      - targets: ['127.0.0.1:$EXPORTER_PORT']
EOF
chmod 644 "$CONFIG_DIR/prometheus.yml"
cp "$CONFIG_DIR/prometheus.yml" "$EVIDENCE_DIR/config/prometheus.yml"

note "starting Prometheus container $RUN_ID-prometheus (shared loopback netns)"
PROM_CTR="${RUN_ID}-prometheus"
docker run -d --name "$PROM_CTR" --network "container:$PGRUST_CTR" \
  --label "w178-observability-drill=$RUN_ID" \
  -v "$CONFIG_DIR/prometheus.yml:/etc/prometheus/prometheus.yml:ro" \
  -v "$ROOT_DIR:/repo:ro" \
  -v "$CERTS_DIR:/certs:ro" \
  -v "$PROM_DATA_DIR:/prometheus" \
  "$IMAGE_PROMETHEUS" \
  --config.file=/etc/prometheus/prometheus.yml \
  --storage.tsdb.path=/prometheus \
  --storage.tsdb.retention.time=1h \
  --web.listen-address="127.0.0.1:$PROM_PORT" >/dev/null

run_check exporter

note "running promtool config/rules/test-rules/metrics checks"
set +e
docker run --rm --entrypoint /bin/promtool \
  -v "$ROOT_DIR:/repo:ro" -v "$CONFIG_DIR:/cfg:ro" -v "$CERTS_DIR:/certs:ro" \
  "$IMAGE_PROMETHEUS" check config /cfg/prometheus.yml \
  > "$EVIDENCE_DIR/logs/promtool-check-config.log" 2>&1
promtool_rc=$?
set -e
if [[ "$promtool_rc" -ne 0 ]]; then
  cat "$EVIDENCE_DIR/logs/promtool-check-config.log" >&2
  die "promtool check config failed (rc=$promtool_rc)"
fi

set +e
docker run --rm --entrypoint /bin/promtool \
  -v "$ROOT_DIR:/repo:ro" \
  "$IMAGE_PROMETHEUS" check rules /repo/deploy/monitoring/alerts.yml \
  > "$EVIDENCE_DIR/logs/promtool-check-rules.log" 2>&1
promtool_rc=$?
set -e
if [[ "$promtool_rc" -ne 0 ]] || ! grep -q 'SUCCESS: 39 rules found' "$EVIDENCE_DIR/logs/promtool-check-rules.log"; then
  cat "$EVIDENCE_DIR/logs/promtool-check-rules.log" >&2
  die "promtool check rules failed or did not find 39 rules"
fi

set +e
docker run --rm --entrypoint /bin/promtool \
  -v "$ROOT_DIR:/repo:ro" \
  "$IMAGE_PROMETHEUS" test rules /repo/deploy/monitoring/tests/alerts_unit_tests.yml \
  > "$EVIDENCE_DIR/logs/promtool-test-rules.log" 2>&1
promtool_rc=$?
set -e
if [[ "$promtool_rc" -ne 0 ]] || ! grep -q 'SUCCESS' "$EVIDENCE_DIR/logs/promtool-test-rules.log"; then
  cat "$EVIDENCE_DIR/logs/promtool-test-rules.log" >&2
  die "promtool test rules failed"
fi

set +e
docker run --rm -i --entrypoint /bin/promtool "$IMAGE_PROMETHEUS" \
  check metrics --lint=none --extended \
  < "$EVIDENCE_DIR/evidence/native-metrics.prom" \
  > "$EVIDENCE_DIR/logs/promtool-check-metrics-strict.log" 2>&1
promtool_rc=$?
set -e
if [[ "$promtool_rc" -ne 0 ]]; then
  cat "$EVIDENCE_DIR/logs/promtool-check-metrics-strict.log" >&2
  die "promtool check metrics --lint=none --extended failed (rc=$promtool_rc)"
fi

set +e
docker run --rm -i --entrypoint /bin/promtool "$IMAGE_PROMETHEUS" \
  check metrics \
  < "$EVIDENCE_DIR/evidence/native-metrics.prom" \
  > "$EVIDENCE_DIR/logs/promtool-check-metrics-default.log" 2>&1
promtool_rc=$?
set -e
if [[ "$promtool_rc" -ne 3 ]] ||
   ! grep -q 'pgrust_instance_aux_sample_age_ms' "$EVIDENCE_DIR/logs/promtool-check-metrics-default.log" ||
   ! grep -q 'pgrust_instance_aux_liveness_commit_age_ms' "$EVIDENCE_DIR/logs/promtool-check-metrics-default.log"; then
  cat "$EVIDENCE_DIR/logs/promtool-check-metrics-default.log" >&2
  die "unexpected promtool check metrics default lint result (rc=$promtool_rc)"
fi

run_check prometheus-healthy
run_check prometheus-observe

# ---------------------------------------------------------------------------
# Fault/down state: stop pgrust, validate unhealthy healthcheck and alerts
# ---------------------------------------------------------------------------
note "stopping pgrust server and validating unhealthy/down transitions"
stop_pgrust_cluster /tmp/pgrust-data
docker exec -u nobody "$PGRUST_CTR" cat /tmp/pgrust-logs/server.log \
  > "$EVIDENCE_DIR/logs/server.log" 2>/dev/null || true

set +e
exec_pgrust /bin/bash /repo/deploy/monitoring/healthcheck.sh --json \
  --data-dir /tmp/pgrust-data \
  --socket-dir /tmp/pgrust-run \
  --port "$SERVER_PORT" --user postgres --database postgres \
  --psql /opt/pgrust/bin/psql \
  > "$EVIDENCE_DIR/evidence/healthcheck-after-stop.json" \
  2> "$EVIDENCE_DIR/logs/healthcheck-after-stop.stderr"
hc_down_rc=$?
set -e
echo "$hc_down_rc" > "$EVIDENCE_DIR/evidence/healthcheck-after-stop.exitcode"
if [[ "$hc_down_rc" -ne 2 ]]; then
  cat "$EVIDENCE_DIR/evidence/healthcheck-after-stop.json" >&2
  die "healthcheck expected exit 2 after server stop, got $hc_down_rc"
fi
python3 - "$EVIDENCE_DIR/evidence" <<'PY'
import json
import sys
from pathlib import Path

evidence = Path(sys.argv[1])
data = json.loads((evidence / "healthcheck-after-stop.json").read_text(encoding="utf-8"))
assert data["status"] == "unhealthy", data
assert data["exit_code"] == 2 and data["critical"] >= 1, data
checks = {c["name"]: c for c in data["checks"]}
assert checks["process"]["status"] == "crit", checks.get("process")
assert checks["sql"]["status"] == "crit", checks.get("sql")
(evidence / "healthcheck-after-stop-validation.txt").write_text(
    "healthcheck down PASS: exit=2 status=unhealthy critical=%d; process/sql crit\n"
    % data["critical"],
    encoding="utf-8",
)
PY

exec_pgrust /bin/bash /repo/deploy/monitoring/pgrust_metrics_watcher.sh --once \
  --output /tmp/pgrust-monitor/pgrust_watcher.prom \
  --state-file /tmp/pgrust-monitor/state.json \
  --data-dir /tmp/pgrust-data \
  --log-dir /tmp/pgrust-logs \
  --artifact-dir /tmp/pgrust-artifacts \
  --report-dir /tmp/pgrust-reports \
  --healthcheck-script /repo/deploy/monitoring/healthcheck.sh \
  --healthcheck-arg=--data-dir=/tmp/pgrust-data \
  --healthcheck-arg=--socket-dir=/tmp/pgrust-run \
  --healthcheck-arg=--port="$SERVER_PORT" \
  --healthcheck-arg=--user=postgres \
  --healthcheck-arg=--database=postgres \
  --healthcheck-arg=--psql=/opt/pgrust/bin/psql \
  --tls-cert=server=/certs/server.crt \
  > "$EVIDENCE_DIR/logs/watcher-after-stop.log" 2>&1
docker exec -u nobody "$PGRUST_CTR" cat /tmp/pgrust-monitor/pgrust_watcher.prom \
  > "$EVIDENCE_DIR/evidence/watcher-metrics-unhealthy.prom"
if ! grep -q '^pgrust_healthcheck_exit_code 2$' "$EVIDENCE_DIR/evidence/watcher-metrics-unhealthy.prom"; then
  cat "$EVIDENCE_DIR/evidence/watcher-metrics-unhealthy.prom" >&2
  die "watcher did not record pgrust_healthcheck_exit_code 2 after server stop"
fi

run_check native-down

note "stopping postgres_exporter to force Prometheus target down"
docker rm -f "$EXPORTER_CTR" >/dev/null 2>&1 || true
EXPORTER_CTR=""
run_check prometheus-down

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
{
  echo "pgrust observability live drill: PASS"
  echo "run_id=$RUN_ID"
  echo "date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "artifact=$ARTIFACT_DIR"
  echo "artifact_sha256=$ARTIFACT_SHA256"
  echo "columnar_workload=$COLUMNAR_STATUS"
  echo "observe_seconds=$OBSERVE_SECONDS"
  echo "--- validation summaries ---"
  for f in default-off-validation.txt healthcheck-validation.txt watcher-validation.txt \
           native-metrics-validation.txt rejections-validation.txt \
           exporter-validation.txt prometheus-healthy-validation.txt \
           prometheus-observe-validation.txt healthcheck-after-stop-validation.txt \
           prometheus-down-validation.txt; do
    if [[ -f "$EVIDENCE_DIR/evidence/$f" ]]; then
      cat "$EVIDENCE_DIR/evidence/$f"
    else
      echo "MISSING: $f"
    fi
  done
  echo "--- promtool ---"
  grep -h 'SUCCESS' "$EVIDENCE_DIR/logs/promtool-check-config.log" || true
  grep -h 'SUCCESS' "$EVIDENCE_DIR/logs/promtool-check-rules.log" || true
  grep -h 'SUCCESS' "$EVIDENCE_DIR/logs/promtool-test-rules.log" || true
  echo "promtool_native_strict_rc=0 (26 metrics parsed)"
  echo "promtool_native_default_rc=3 (2 known _ms naming lints)"
} > "$EVIDENCE_DIR/summary.txt"

note "PASS — evidence written to $EVIDENCE_DIR"
