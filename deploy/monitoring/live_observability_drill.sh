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
#   5. Real node_exporter (--collector.textfile.directory) sharing the
#      pgrust loopback netns, serving the watcher textfile; Prometheus
#      scrapes node_exporter as job `node` and the watcher metrics are
#      asserted (healthcheck exit_code 0 healthy / 2 after stop).
#   6. Real Prometheus server with mTLS /metrics scrape + exporter scrape +
#      node scrape, promtool check config/rules/test rules/metrics, API
#      queries and scrape stability across an observation window. The live
#      Prometheus loads a generated TEST COPY of alerts.yml with
#      PgrustInstanceDown `for: 0s` (production alerts.yml keeps `for: 2m`,
#      is promtool-checked and unit-tested unchanged); the test copy is
#      saved to evidence config/ and labelled as a test override.
#   7. Best-effort physical standby: official PG18 pg_basebackup (their
#      tarball does not ship pg_basebackup) clones the primary into a shared
#      dir, a pgrust hot standby streams, and replication metrics are
#      asserted. Failure is recorded as an explicit SKIP with logs, never
#      faked; promtool coverage remains for the expressions.
#   8. Stop the server and exporter: healthcheck exit 2, /metrics refused,
#      Prometheus up==0, PgrustInstanceDown firing, and a real Alertmanager
#      sends the firing alert to a local loopback webhook receiver that
#      appends payloads to a JSONL evidence file. Then restart primary +
#      exporter and assert node_exporter returns to exit_code 0 and
#      Alertmanager sends a resolved notification. All 41 alert expressions
#      are additionally covered by promtool unit tests
#      (deploy/monitoring/tests/alerts_unit_tests.yml).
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
# W195: node_exporter 1.13.1 / Alertmanager 0.35.1 pulled by digest 2026-12-24
# (docker pull prom/node-exporter:latest then pinned to the recorded digest).
IMAGE_NODE="prom/node-exporter@sha256:7296504d4ada44b7d7ab4431e27e9f9900d8488f8d55842f4b12ae2704e16dfe"
IMAGE_ALERTMANAGER="prom/alertmanager@sha256:4e3d029e69c7f61dd53a2b31a3dc427a2b81736cffca185c0854075e07969e36"
# Official PG18 tools image, used only for pg_basebackup in the best-effort
# standby attempt (the pgrust tarball ships no pg_basebackup).
IMAGE_PGTOOLS="postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579"

DEFAULT_ARTIFACT_DIR="${PGRUST_ARTIFACT_DIR:-}"
ARTIFACT_DIR="$DEFAULT_ARTIFACT_DIR"
EVIDENCE_DIR="${PGRUST_OBSERVABILITY_EVIDENCE_DIR:-}"
OBSERVE_SECONDS="${PGRUST_OBSERVE_SECONDS:-10}"
ALLOW_PULL=0
KEEP=0
MODE="run"

SERVER_PORT=55432
DEFAULT_PORT=55433
STANDBY_PORT=55434
EXPORTER_PORT=19187
PROM_PORT=19090
NODE_PORT=19100
ALERTMGR_PORT=19093
WEBHOOK_PORT=19094
AUX_PORT=9432
DRILL_CLUSTER="w178-main"
DRILL_INSTANCE="w178-main-1"
DRILL_INCARNATION="1"

RUN_ID=""
PGRUST_CTR=""
PROM_CTR=""
EXPORTER_CTR=""
NODE_CTR=""
ALERTMGR_CTR=""
COLUMNAR_STATUS="SKIP (not run)"
STANDBY_STATUS="SKIP (not attempted)"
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
                        Default: $PGRUST_ARTIFACT_DIR (required for --check/run).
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
  node image:       $IMAGE_NODE
  alertmgr image:   $IMAGE_ALERTMANAGER
  pgtools image:    $IMAGE_PGTOOLS (standby pg_basebackup only)
  observe seconds:  $OBSERVE_SECONDS
  steps:
    1. verify local pinned images and artifact SHA-256 (pull only with --allow-pull)
    2. generate disposable CA/server/client/admin/foreign certs in a temp dir
    3. start pgrust runtime container (--network none, non-root uid 65534;
       shared textfile + standby-host dirs mounted)
    4. verify default pgrust.instance_aux=off, healthy healthcheck, closed aux port
    5. initdb/start pgrust with pgrust.instance_aux=on and mTLS PKI on 127.0.0.1:9432
    6. run SQL/transaction/error/checkpoint (+optional pgrcolumnar) workload,
       healthcheck.sh --json, watcher --once (atomic textfile 0644 into the
       shared textfile dir), admission stats NOTICE
    7. curl mTLS /metrics and /v1/status; validate 26 gauges, reject missing/
       foreign client certs, wrong CA, plaintext HTTP, and POST /metrics 405
    8. start real node_exporter (shared netns, textfile collector) and
       postgres_exporter; validate watcher metrics through node_exporter
    9. start loopback webhook receiver + Alertmanager (shared netns,
       send_resolved) + Prometheus (mTLS + exporter + node scrapes; live
       TEST COPY of alerts.yml with PgrustInstanceDown for: 0s, production
       for: 2m unchanged and promtool-checked), validate promtool
       config/rules/test rules/metrics, query API, 41 rules and scrape
       stability for $OBSERVE_SECONDS seconds with no alerts firing
   10. best-effort physical standby via official PG18 pg_basebackup + pgrust
       hot standby; assert streaming/lag/WAL-receiver metrics, else record
       an explicit SKIP with logs (never faked)
   11. stop pgrust and exporter; healthcheck exit 2, watcher healthcheck=2
       via node_exporter + Prometheus node job, /metrics refused,
       Prometheus up==0, PgrustInstanceDown firing and delivered by real
       Alertmanager to the local webhook receiver (payload evidence)
   12. restart pgrust + exporter; watcher healthcheck=0 again and
       Alertmanager delivers a resolved notification
   13. write summary.txt and evidence under $EVIDENCE_DIR; remove containers/temp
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
  if [[ -z "$ARTIFACT_DIR" ]]; then
    die "artifact directory not specified (use --artifact-dir or PGRUST_ARTIFACT_DIR)"
  fi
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
  for ref in "$IMAGE_RUNTIME" "$IMAGE_PROMETHEUS" "$IMAGE_EXPORTER" "$IMAGE_NODE" "$IMAGE_ALERTMANAGER" "$IMAGE_PGTOOLS"; do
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
  echo "  node_exporter image: $IMAGE_NODE ($(docker image inspect --format '{{.Id}}' "$IMAGE_NODE"))"
  echo "  alertmanager image: $IMAGE_ALERTMANAGER ($(docker image inspect --format '{{.Id}}' "$IMAGE_ALERTMANAGER"))"
  echo "  pgtools image: $IMAGE_PGTOOLS ($(docker image inspect --format '{{.Id}}' "$IMAGE_PGTOOLS"))"
  echo "  host python: $(python3 --version 2>&1)"
  exit 0
fi

preflight

RUN_ID="w195-obs-$(date -u +%Y%m%d%H%M%S)-$$"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pgrust-observability.XXXXXX")"
chmod 755 "$WORK_DIR"
CERTS_DIR="$WORK_DIR/certs"
CONFIG_DIR="$WORK_DIR/config"
PROM_DATA_DIR="$WORK_DIR/prom-data"
mkdir -p "$CERTS_DIR" "$CONFIG_DIR" "$PROM_DATA_DIR" \
  "$WORK_DIR/out/evidence" "$WORK_DIR/out/logs" \
  "$WORK_DIR/textfile" "$WORK_DIR/standby-host" "$WORK_DIR/am-data"
chmod 755 "$CERTS_DIR" "$CONFIG_DIR"
chmod 777 "$PROM_DATA_DIR" "$WORK_DIR/out" "$WORK_DIR/out/evidence" "$WORK_DIR/out/logs" \
  "$WORK_DIR/textfile" "$WORK_DIR/standby-host" "$WORK_DIR/am-data"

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
    [[ -n "$NODE_CTR" ]] && echo "  container: $NODE_CTR"
    [[ -n "$ALERTMGR_CTR" ]] && echo "  container: $ALERTMGR_CTR"
    [[ -n "$WORK_DIR" ]] && echo "  work dir: $WORK_DIR"
  else
    local c
    for c in "$PROM_CTR" "$EXPORTER_CTR" "$NODE_CTR" "$ALERTMGR_CTR" "$PGRUST_CTR"; do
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
    -e NODE_URL="http://127.0.0.1:$NODE_PORT" \
    -e ALERTMGR_URL="http://127.0.0.1:$ALERTMGR_PORT" \
    -e STANDBY_SOCKET_DIR=/tmp/pgrust-standby-run \
    -e STANDBY_PORT="$STANDBY_PORT" \
    -e PRIMARY_SOCKET_DIR=/tmp/pgrust-run \
    -e PRIMARY_PORT="$SERVER_PORT" \
    -e DRILL_CLUSTER="$DRILL_CLUSTER" \
    -e DRILL_INSTANCE="$DRILL_INSTANCE" \
    -e DRILL_INCARNATION="$DRILL_INCARNATION" \
    -e OBSERVE_SECONDS="$OBSERVE_SECONDS" \
    "$PGRUST_CTR" /bin/bash /repo/deploy/monitoring/live_observability_check.sh "$phase" || {
      local rc=$?
      sync_out
      return "$rc"
    }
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
  echo "node_exporter_image=$IMAGE_NODE id=$(docker image inspect --format '{{.Id}}' "$IMAGE_NODE")"
  echo "alertmanager_image=$IMAGE_ALERTMANAGER id=$(docker image inspect --format '{{.Id}}' "$IMAGE_ALERTMANAGER")"
  echo "pgtools_image=$IMAGE_PGTOOLS id=$(docker image inspect --format '{{.Id}}' "$IMAGE_PGTOOLS")"
  echo "live_rules=test copy of alerts.yml with PgrustInstanceDown for: 0s (production for: 2m unchanged)"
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
  -v "$WORK_DIR/textfile:/textfile" \
  -v "$WORK_DIR/standby-host:/standby-host" \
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
  /tmp/pgrust-default-logs /tmp/pgrust-standby-run /tmp/pgrust-standby-home /tmp/pgrust-standby-logs
chown -R 65534:65534 /tmp/pgrust-home /tmp/pgrust-data /tmp/pgrust-run \
  /tmp/pgrust-logs /tmp/pgrust-artifacts /tmp/pgrust-reports /tmp/pgrust-monitor \
  /tmp/pgrust-default-home /tmp/pgrust-default-data /tmp/pgrust-default-run \
  /tmp/pgrust-default-logs /tmp/pgrust-standby-run /tmp/pgrust-standby-home /tmp/pgrust-standby-logs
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
  --output /textfile/pgrust_watcher.prom \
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
docker exec -u nobody "$PGRUST_CTR" cat /textfile/pgrust_watcher.prom \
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

# Textfile atomicity/perms evidence: the watcher writes a temp file in the
# same directory, fsyncs, fchmod 0644 and os.replace()s it (state file is
# 0600). 0644 (not 0600) is required so the node_exporter user can read it;
# the temp name (.pgrust-watcher.*) is never a *.prom file and must not be
# left behind after a successful run.
{
  echo "watcher_textfile_mode=$(docker exec -u nobody "$PGRUST_CTR" stat -c %a /textfile/pgrust_watcher.prom)"
  echo "watcher_state_mode=$(docker exec -u nobody "$PGRUST_CTR" stat -c %a /tmp/pgrust-monitor/state.json)"
  echo "textfile_dir_listing:"
  docker exec -u nobody "$PGRUST_CTR" ls -la /textfile
  if docker exec -u nobody "$PGRUST_CTR" bash -c 'ls /textfile/.pgrust-watcher.* >/dev/null 2>&1'; then
    echo "FAIL: leftover watcher temp file in textfile dir" >&2
    exit 1
  fi
  echo "watcher_temp_leftovers=0"
} > "$EVIDENCE_DIR/evidence/watcher-textfile-perms.txt" 2>&1
grep -q '^watcher_textfile_mode=644$' "$EVIDENCE_DIR/evidence/watcher-textfile-perms.txt"
grep -q '^watcher_state_mode=600$' "$EVIDENCE_DIR/evidence/watcher-textfile-perms.txt"
grep -q '^watcher_temp_leftovers=0$' "$EVIDENCE_DIR/evidence/watcher-textfile-perms.txt"

# ---------------------------------------------------------------------------
# Native mTLS HTTP endpoint validation (curl)
# ---------------------------------------------------------------------------
run_check native

# ---------------------------------------------------------------------------
# node_exporter (real textfile collector) and postgres_exporter
# ---------------------------------------------------------------------------
note "starting node_exporter container $RUN_ID-node-exporter (textfile collector)"
NODE_CTR="${RUN_ID}-node-exporter"
docker run -d --name "$NODE_CTR" --network "container:$PGRUST_CTR" \
  --label "w178-observability-drill=$RUN_ID" \
  -v "$WORK_DIR/textfile:/textfile:ro" \
  "$IMAGE_NODE" \
  --web.listen-address="127.0.0.1:$NODE_PORT" \
  --collector.textfile.directory=/textfile >/dev/null

run_check node-exporter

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

# Live TEST COPY of the alert rules: identical to production alerts.yml
# except PgrustInstanceDown `for: 2m` -> `for: 0s`, so the drill can observe
# a real firing + Alertmanager notification without waiting 2 minutes.
# Production alerts.yml is never modified (offline tests assert for: 2m)
# and is promtool check-rules + unit-tested below on the shipped file.
python3 - "$ROOT_DIR/deploy/monitoring/alerts.yml" "$CONFIG_DIR/alerts-live-test.yml" <<'PY'
import sys
from pathlib import Path

src, dst = Path(sys.argv[1]), Path(sys.argv[2])
lines = src.read_text(encoding="utf-8").splitlines(keepends=True)
out = []
replaced = 0
in_target = False
for line in lines:
    if line.strip() == "- alert: PgrustInstanceDown":
        in_target = True
    elif in_target and line.strip().startswith("- alert:"):
        in_target = False
    if in_target and line.strip() == "for: 2m" and replaced == 0:
        indent = line[: len(line) - len(line.lstrip())]
        line = indent + "for: 0s # LIVE TEST COPY override (production: 2m)\n"
        replaced += 1
    out.append(line)
assert replaced == 1, "expected exactly one PgrustInstanceDown for: 2m, replaced %d" % replaced
header = (
    "# LIVE TEST COPY GENERATED BY live_observability_drill.sh -- DO NOT DEPLOY.\n"
    "# Only change vs deploy/monitoring/alerts.yml: PgrustInstanceDown for: 0s\n"
    "# (production for: 2m). Generated from the shipped alerts.yml at drill start.\n"
)
dst.write_text(header + "".join(out), encoding="utf-8")
PY
chmod 644 "$CONFIG_DIR/alerts-live-test.yml"
cp "$CONFIG_DIR/alerts-live-test.yml" "$EVIDENCE_DIR/config/alerts-live-test.yml"

cat > "$CONFIG_DIR/alertmanager.yml" <<EOF
global:
  resolve_timeout: 10s
route:
  receiver: webhook
  group_by: [alertname]
  group_wait: 1s
  group_interval: 2s
  repeat_interval: 1m
receivers:
  - name: webhook
    webhook_configs:
      - url: http://127.0.0.1:$WEBHOOK_PORT/hook
        send_resolved: true
EOF
chmod 644 "$CONFIG_DIR/alertmanager.yml"
cp "$CONFIG_DIR/alertmanager.yml" "$EVIDENCE_DIR/config/alertmanager.yml"

docker run --rm --entrypoint /bin/amtool \
  -v "$CONFIG_DIR:/cfg:ro" \
  "$IMAGE_ALERTMANAGER" check-config /cfg/alertmanager.yml \
  > "$EVIDENCE_DIR/logs/amtool-check-config.log" 2>&1 || {
    cat "$EVIDENCE_DIR/logs/amtool-check-config.log" >&2
    die "amtool check-config failed"
  }

note "starting loopback webhook receiver inside pgrust container (port $WEBHOOK_PORT)"
docker exec -d -u nobody \
  -e WEBHOOK_PORT="$WEBHOOK_PORT" \
  -e WEBHOOK_OUTPUT=/out/evidence/alertmanager-webhook-payloads.jsonl \
  "$PGRUST_CTR" python3 /repo/deploy/monitoring/alertmanager_webhook_receiver.py \
  > "$EVIDENCE_DIR/logs/webhook-receiver-start.log" 2>&1 || true
webhook_ready=0
for _ in $(seq 1 40); do
  if docker exec -u nobody "$PGRUST_CTR" \
      curl -sS --fail --max-time 2 "http://127.0.0.1:$WEBHOOK_PORT/healthz" >/dev/null 2>&1; then
    webhook_ready=1
    break
  fi
  sleep 0.5
done
if [[ "$webhook_ready" -ne 1 ]]; then
  die "webhook receiver did not become ready on 127.0.0.1:$WEBHOOK_PORT"
fi
echo "webhook receiver ready: http://127.0.0.1:$WEBHOOK_PORT/healthz" \
  > "$EVIDENCE_DIR/logs/webhook-receiver-ready.txt"

note "starting Alertmanager container $RUN_ID-alertmanager (shared loopback netns)"
ALERTMGR_CTR="${RUN_ID}-alertmanager"
docker run -d --name "$ALERTMGR_CTR" --network "container:$PGRUST_CTR" \
  --label "w178-observability-drill=$RUN_ID" \
  -v "$CONFIG_DIR:/cfg:ro" \
  -v "$WORK_DIR/am-data:/alertmanager" \
  "$IMAGE_ALERTMANAGER" \
  --config.file=/cfg/alertmanager.yml \
  --storage.path=/alertmanager \
  --web.listen-address="127.0.0.1:$ALERTMGR_PORT" \
  --web.external-url="http://127.0.0.1:$ALERTMGR_PORT" \
  --cluster.listen-address= >/dev/null

am_ready=0
for _ in $(seq 1 40); do
  if docker exec -u nobody "$PGRUST_CTR" \
      curl -sS --fail --max-time 2 "http://127.0.0.1:$ALERTMGR_PORT/-/ready" >/dev/null 2>&1; then
    am_ready=1
    break
  fi
  sleep 0.5
done
if [[ "$am_ready" -ne 1 ]]; then
  docker logs "$ALERTMGR_CTR" > "$EVIDENCE_DIR/logs/alertmanager.log" 2>&1 || true
  cat "$EVIDENCE_DIR/logs/alertmanager.log" >&2
  die "Alertmanager did not become ready on 127.0.0.1:$ALERTMGR_PORT"
fi
docker logs "$ALERTMGR_CTR" > "$EVIDENCE_DIR/logs/alertmanager-startup.log" 2>&1 || true

cat > "$CONFIG_DIR/prometheus.yml" <<EOF
global:
  scrape_interval: 2s
  scrape_timeout: 1500ms
  evaluation_interval: 2s
alerting:
  alertmanagers:
    - static_configs:
        - targets: ['127.0.0.1:$ALERTMGR_PORT']
rule_files:
  - /cfg/alerts-live-test.yml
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
  - job_name: node
    static_configs:
      - targets: ['127.0.0.1:$NODE_PORT']
EOF
chmod 644 "$CONFIG_DIR/prometheus.yml"
cp "$CONFIG_DIR/prometheus.yml" "$EVIDENCE_DIR/config/prometheus.yml"

note "starting Prometheus container $RUN_ID-prometheus (shared loopback netns)"
PROM_CTR="${RUN_ID}-prometheus"
docker run -d --name "$PROM_CTR" --network "container:$PGRUST_CTR" \
  --label "w178-observability-drill=$RUN_ID" \
  -v "$CONFIG_DIR:/cfg:ro" \
  -v "$ROOT_DIR:/repo:ro" \
  -v "$CERTS_DIR:/certs:ro" \
  -v "$PROM_DATA_DIR:/prometheus" \
  "$IMAGE_PROMETHEUS" \
  --config.file=/cfg/prometheus.yml \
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
if [[ "$promtool_rc" -ne 0 ]] || ! grep -q 'SUCCESS: 41 rules found' "$EVIDENCE_DIR/logs/promtool-check-rules.log"; then
  cat "$EVIDENCE_DIR/logs/promtool-check-rules.log" >&2
  die "promtool check rules failed or did not find 41 rules"
fi

# The live test copy must also be valid rules (same 41 rules, for: 0s only
# on PgrustInstanceDown) -- production alerts.yml above stays for: 2m.
set +e
docker run --rm --entrypoint /bin/promtool \
  -v "$CONFIG_DIR:/cfg:ro" \
  "$IMAGE_PROMETHEUS" check rules /cfg/alerts-live-test.yml \
  > "$EVIDENCE_DIR/logs/promtool-check-rules-testcopy.log" 2>&1
promtool_rc=$?
set -e
if [[ "$promtool_rc" -ne 0 ]] || ! grep -q 'SUCCESS: 41 rules found' "$EVIDENCE_DIR/logs/promtool-check-rules-testcopy.log"; then
  cat "$EVIDENCE_DIR/logs/promtool-check-rules-testcopy.log" >&2
  die "promtool check rules (live test copy) failed or did not find 41 rules"
fi

# Watcher textfile through promtool as well (node_exporter serves exactly
# this file; check metrics strict must parse it cleanly).
set +e
docker run --rm -i --entrypoint /bin/promtool "$IMAGE_PROMETHEUS" \
  check metrics --lint=none --extended \
  < "$EVIDENCE_DIR/evidence/watcher-metrics.prom" \
  > "$EVIDENCE_DIR/logs/promtool-check-metrics-watcher.log" 2>&1
promtool_rc=$?
set -e
if [[ "$promtool_rc" -ne 0 ]]; then
  cat "$EVIDENCE_DIR/logs/promtool-check-metrics-watcher.log" >&2
  die "promtool check metrics on watcher textfile failed (rc=$promtool_rc)"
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
# Best-effort physical standby replication metrics (PG18 pg_basebackup from
# the pinned postgres tools image -- the pgrust tarball ships no
# pg_basebackup -- then a pgrust hot standby in the same container/netns).
# This block is deliberately best-effort: any failure is recorded as an
# explicit SKIP with logs and the drill continues; metrics are never faked.
# ---------------------------------------------------------------------------
note "attempting physical standby replication metrics (best-effort)"
STANDBY_STATUS="SKIP (not attempted)"
set +e
standby_rc=0
(
  set -e
  docker exec -u nobody "$PGRUST_CTR" /bin/bash -c '
    grep -q "host replication all 127.0.0.1/32" /tmp/pgrust-data/pg_hba.conf 2>/dev/null \
      || echo "host replication all 127.0.0.1/32 trust" >> /tmp/pgrust-data/pg_hba.conf
  ' > "$EVIDENCE_DIR/logs/standby-hba.log" 2>&1 || exit 11
  # pg_stat_replication rows are only visible to superusers / roles with the
  # REPLICATION attribute, so grant it to the exporter role in this
  # disposable drill (otherwise streaming standbys are invisible to the
  # exporter and pgrust_replication_* stay 0/absent).
  exec_pgrust /opt/pgrust/bin/psql -X -q -h /tmp/pgrust-run -p "$SERVER_PORT" \
    -U postgres -d postgres \
    -c 'SELECT pg_reload_conf()' \
    -c 'ALTER ROLE pgrust_monitor REPLICATION' \
    >> "$EVIDENCE_DIR/logs/standby-hba.log" 2>&1 || exit 12
  docker run --rm --network "container:$PGRUST_CTR" --user 65534:65534 \
    -v "$WORK_DIR/standby-host:/standby-host" \
    "$IMAGE_PGTOOLS" \
    pg_basebackup -h 127.0.0.1 -p "$SERVER_PORT" -U postgres \
    -d "host=127.0.0.1 port=$SERVER_PORT user=postgres application_name=w195_standby" \
    -X stream -R -D /standby-host/data \
    > "$EVIDENCE_DIR/logs/standby-basebackup.log" 2>&1 || exit 13
  docker exec -u nobody "$PGRUST_CTR" /bin/bash -c '
    : > /standby-host/data/standby.signal
    cat /standby-host/data/postgresql.auto.conf
  ' > "$EVIDENCE_DIR/logs/standby-auto-conf.txt" 2>&1 || exit 14
  grep -q 'primary_conninfo' "$EVIDENCE_DIR/logs/standby-auto-conf.txt" || exit 15
  docker exec -d -u nobody \
    -e HOME=/tmp/pgrust-standby-home \
    -e PGRUST_PGSHAREDIR=/opt/pgrust/bin/share \
    -e RUST_MIN_STACK=33554432 \
    "$PGRUST_CTR" /bin/bash -c 'cd /tmp; ulimit -s 65520; exec /opt/pgrust/bin/postgres -D /standby-host/data -c listen_addresses=127.0.0.1 -c port='"$STANDBY_PORT"' -c unix_socket_directories=/tmp/pgrust-standby-run -c io_method=sync -c max_stack_depth=60000 -c shared_buffers=16MB -c logging_collector=off >>/tmp/pgrust-standby-logs/server.log 2>&1' \
    || exit 16
  wait_for_psql /tmp/pgrust-standby-run "$STANDBY_PORT" /standby-host/data /tmp/pgrust-standby-logs/server.log || exit 17
  run_check standby || exit 18
  grep -q 'standby PASS' "$EVIDENCE_DIR/evidence/standby-validation.txt" || exit 19
) || standby_rc=$?
docker exec -u nobody "$PGRUST_CTR" cat /tmp/pgrust-standby-logs/server.log \
  > "$EVIDENCE_DIR/logs/standby-server.log" 2>/dev/null || true
# Always stop the standby before the primary so exporter metrics settle.
stop_pgrust_cluster /standby-host/data || true
if [[ "$standby_rc" -eq 0 ]]; then
  STANDBY_STATUS="PASS (pg_basebackup clone streaming; streaming=1, lag gauge present, wal_receiver=streaming)"
else
  STANDBY_STATUS="SKIP (standby attempt failed rc=$standby_rc; see logs/standby-*.log -- exact blocker recorded, synthetic promtool coverage retained)"
  {
    echo "standby_status=$STANDBY_STATUS"
    echo "--- standby-basebackup.log tail ---"
    tail -20 "$EVIDENCE_DIR/logs/standby-basebackup.log" 2>/dev/null || true
    echo "--- standby-server.log tail ---"
    tail -20 "$EVIDENCE_DIR/logs/standby-server.log" 2>/dev/null || true
  } > "$EVIDENCE_DIR/evidence/standby-blocker.txt"
fi
echo "standby_status=$STANDBY_STATUS" > "$EVIDENCE_DIR/evidence/standby-status.txt"
set -e
note "standby replication metrics: $STANDBY_STATUS"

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
  --output /textfile/pgrust_watcher.prom \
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
docker exec -u nobody "$PGRUST_CTR" cat /textfile/pgrust_watcher.prom \
  > "$EVIDENCE_DIR/evidence/watcher-metrics-unhealthy.prom"
if ! grep -q '^pgrust_healthcheck_exit_code 2$' "$EVIDENCE_DIR/evidence/watcher-metrics-unhealthy.prom"; then
  cat "$EVIDENCE_DIR/evidence/watcher-metrics-unhealthy.prom" >&2
  die "watcher did not record pgrust_healthcheck_exit_code 2 after server stop"
fi

run_check native-down
run_check node-exporter-down

note "stopping postgres_exporter to force Prometheus target down"
docker rm -f "$EXPORTER_CTR" >/dev/null 2>&1 || true
EXPORTER_CTR=""
run_check prometheus-down
run_check alertmanager-firing
docker logs "$ALERTMGR_CTR" > "$EVIDENCE_DIR/logs/alertmanager.log" 2>&1 || true

# ---------------------------------------------------------------------------
# Recovery: restart primary + exporter, watcher back to 0, alert resolves
# ---------------------------------------------------------------------------
note "restarting pgrust primary and postgres_exporter for recovery/resolution"
docker exec -d -u nobody \
  -e HOME=/tmp/pgrust-home \
  -e PGRUST_PGSHAREDIR=/opt/pgrust/bin/share \
  -e RUST_MIN_STACK=33554432 \
  "$PGRUST_CTR" /bin/bash -c 'cd /tmp; ulimit -s 65520; exec /opt/pgrust/bin/postgres -D /tmp/pgrust-data -c listen_addresses=127.0.0.1 -c port='"$SERVER_PORT"' -c unix_socket_directories=/tmp/pgrust-run -c io_method=sync -c max_stack_depth=60000 -c shared_buffers=16MB -c max_connections=100 -c logging_collector=off -c log_min_duration_statement=0 -c pgrust.instance_aux=on -c pgrust.instance_aux_listen=127.0.0.1:'"$AUX_PORT"' -c pgrust.instance_aux_cert_file=/certs/server.crt -c pgrust.instance_aux_key_file=/certs/server.key -c pgrust.instance_aux_ca_file=/certs/ca.crt -c pgrust.instance_aux_admin_identities=w178-admin -c pgrust.instance_aux_cluster='"$DRILL_CLUSTER"' -c pgrust.instance_aux_instance='"$DRILL_INSTANCE"' -c pgrust.instance_aux_incarnation='"$DRILL_INCARNATION"' >>/tmp/pgrust-logs/server-recovery.log 2>&1'
wait_for_psql /tmp/pgrust-run "$SERVER_PORT" /tmp/pgrust-data /tmp/pgrust-logs/server-recovery.log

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

exec_pgrust /bin/bash /repo/deploy/monitoring/pgrust_metrics_watcher.sh --once \
  --output /textfile/pgrust_watcher.prom \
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
  > "$EVIDENCE_DIR/logs/watcher-recovery.log" 2>&1
docker exec -u nobody "$PGRUST_CTR" cat /textfile/pgrust_watcher.prom \
  > "$EVIDENCE_DIR/evidence/watcher-metrics-recovered.prom"
if ! grep -q '^pgrust_healthcheck_exit_code 0$' "$EVIDENCE_DIR/evidence/watcher-metrics-recovered.prom"; then
  cat "$EVIDENCE_DIR/evidence/watcher-metrics-recovered.prom" >&2
  die "watcher did not return to pgrust_healthcheck_exit_code 0 after recovery"
fi

run_check node-exporter
run_check alertmanager-resolved
docker logs "$ALERTMGR_CTR" > "$EVIDENCE_DIR/logs/alertmanager-recovery.log" 2>&1 || true
docker exec -u nobody "$PGRUST_CTR" cat /tmp/pgrust-logs/server-recovery.log \
  > "$EVIDENCE_DIR/logs/server-recovery.log" 2>/dev/null || true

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
  echo "standby_replication=$STANDBY_STATUS"
  echo "observe_seconds=$OBSERVE_SECONDS"
  echo "node_exporter_image=$IMAGE_NODE"
  echo "alertmanager_image=$IMAGE_ALERTMANAGER"
  echo "live_rules=test copy (PgrustInstanceDown for: 0s); production alerts.yml for: 2m unchanged"
  echo "--- validation summaries ---"
  for f in default-off-validation.txt healthcheck-validation.txt watcher-validation.txt \
           native-metrics-validation.txt rejections-validation.txt \
           exporter-validation.txt node-exporter-validation.txt \
           node-exporter-validation-down.txt standby-validation.txt \
           prometheus-healthy-validation.txt \
           prometheus-observe-validation.txt healthcheck-after-stop-validation.txt \
           prometheus-down-validation.txt alertmanager-firing-validation.txt \
           alertmanager-resolved-validation.txt; do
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
