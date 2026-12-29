#!/usr/bin/env bash
# Offline + optional disposable real-systemd live tests for the W251 HA
# deployment artifacts (deploy/ha/pgrust-ha.service, config/GUC examples,
# scripts/ha/check_ha_units.sh).
#
# Default: offline static/schema/permission/helper tests only (no Docker,
# network, systemd, secrets, or root required).
# Optional live drill: --live-container --pgrust-ha-bin FILE launches a
# disposable privileged Docker container running real systemd 257 (W235/W238
# pattern) and exercises the unit with the real pgrust-ha binary. The binary
# platform must match --container-platform (default linux/amd64 for the W250
# x86_64 artifact). The container is removed unless --keep is given.
#
# Usage: test_ha_systemd_units.sh [--help]
#        test_ha_systemd_units.sh --live-container --pgrust-ha-bin FILE
#            [--container-image postgres:18] [--container-platform linux/amd64]
#            [--keep]
# Exit codes: 0 all passed, 1 failure, 2 usage error.
set -euo pipefail
export LC_ALL=C

SCRIPT_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd -P)
HELPER="$SCRIPT_DIR/check_ha_units.sh"
UNIT="$REPO_ROOT/deploy/ha/pgrust-ha.service"
CONFIG_EX="$REPO_ROOT/deploy/ha/pgrust-ha-supervisor.json.example"
GUC_EX="$REPO_ROOT/deploy/ha/pgrust.ha.conf.example"
HA_README="$REPO_ROOT/deploy/ha/README.md"
RUNBOOK="$REPO_ROOT/docs/runbooks/ha-production-deployment.md"

LIVE=0
PGRUST_HA_BIN=${PGRUST_HA_BIN:-}
CONTAINER_IMAGE="postgres:18"
CONTAINER_PLATFORM="linux/amd64"
KEEP_CONTAINER=0

usage() {
    cat <<'EOF'
Usage: test_ha_systemd_units.sh [--help]
       test_ha_systemd_units.sh --live-container --pgrust-ha-bin FILE
           [--container-image postgres:18] [--container-platform linux/amd64]
           [--keep]

Offline tests (default) need only bash, coreutils, python3 and optionally
shellcheck/openssl; no Docker/systemd/root/network/secrets. The optional
--live-container mode runs a disposable privileged Docker container with real
systemd 257 and the supplied Linux pgrust-ha binary (the binary architecture
must match --container-platform). Exit codes: 0 PASS, 1 failure, 2 usage.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --live-container) LIVE=1; shift ;;
        --pgrust-ha-bin)
            [ "$#" -ge 2 ] || { printf '%s: error: --pgrust-ha-bin requires FILE\n' "$SCRIPT_NAME" >&2; exit 2; }
            PGRUST_HA_BIN=$2; shift 2 ;;
        --container-image)
            [ "$#" -ge 2 ] || { printf '%s: error: --container-image requires IMAGE\n' "$SCRIPT_NAME" >&2; exit 2; }
            CONTAINER_IMAGE=$2; shift 2 ;;
        --container-platform)
            [ "$#" -ge 2 ] || { printf '%s: error: --container-platform requires OS/ARCH\n' "$SCRIPT_NAME" >&2; exit 2; }
            CONTAINER_PLATFORM=$2; shift 2 ;;
        --keep) KEEP_CONTAINER=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) printf '%s: error: unexpected argument: %s\n' "$SCRIPT_NAME" "$1" >&2; usage >&2; exit 2 ;;
    esac
done
if [ "$LIVE" -eq 1 ]; then
    [ -n "$PGRUST_HA_BIN" ] || { printf '%s: error: --live-container requires --pgrust-ha-bin FILE\n' "$SCRIPT_NAME" >&2; exit 2; }
    [ -f "$PGRUST_HA_BIN" ] && [ -x "$PGRUST_HA_BIN" ] || { printf '%s: error: pgrust-ha binary missing/not executable: %s\n' "$SCRIPT_NAME" "$PGRUST_HA_BIN" >&2; exit 2; }
else
    if [ "$KEEP_CONTAINER" -eq 1 ]; then
        printf '%s: error: --keep requires --live-container\n' "$SCRIPT_NAME" >&2
        exit 2
    fi
fi

for f in "$HELPER" "$UNIT" "$CONFIG_EX" "$GUC_EX" "$HA_README" "$RUNBOOK" "$REPO_ROOT/docs/production/etcd-ha-supervisor.md"; do
    if [ ! -f "$f" ]; then
        printf '%s: error: missing required file: %s\n' "$SCRIPT_NAME" "$f" >&2
        exit 1
    fi
done

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/pgrust-ha-systemd-test.XXXXXX")
LIVE_CONTAINER=""
cleanup_all() {
    set +e
    if [ -n "$LIVE_CONTAINER" ] && [ "$KEEP_CONTAINER" -ne 1 ]; then
        docker rm -f "$LIVE_CONTAINER" >/dev/null 2>&1 || true
    fi
    chmod -R u+rwX "$TMPROOT" 2>/dev/null || true
    rm -rf "$TMPROOT"
}
trap cleanup_all EXIT HUP INT TERM
umask 077

PASS_COUNT=0
FAIL_COUNT=0
LAST_OUT=""
LAST_RC=0
TEST_OWNER=$(id -un)

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS case=%s\n' "$1"
}

fail() {
    printf '%s: FAIL case=%s: %s\n' "$SCRIPT_NAME" "$1" "$2" >&2
    if [ -n "${3:-}" ]; then
        printf '%s\n' "$3" >&2
    fi
    printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT" >&2
    exit 1
}

skip() {
    printf 'SKIP %s\n' "$1"
}

run_cmd() {
    set +e
    LAST_OUT=$("$@" 2>&1)
    LAST_RC=$?
    set -e
}

run_helper() {
    set +e
    LAST_OUT=$(env -i PATH="$PATH" HOME="$TMPROOT" LC_ALL=C bash "$HELPER" "$@" 2>&1)
    LAST_RC=$?
    set -e
}

expect_ok() {
    if [ "$LAST_RC" -ne 0 ]; then
        fail "$1" "expected success, rc=$LAST_RC" "$LAST_OUT"
    fi
    pass "$1"
}

expect_fail() {
    local case_name=$1 want_rc=$2 needle=$3
    if [ "$LAST_RC" -ne "$want_rc" ]; then
        fail "$case_name" "expected rc=$want_rc, got rc=$LAST_RC" "$LAST_OUT"
    fi
    case "$LAST_OUT" in
        *"$needle"*) ;;
        *) fail "$case_name" "expected '$needle' in output (rc=$LAST_RC)" "$LAST_OUT" ;;
    esac
    pass "$case_name"
}

assert_contains() {
    local case_name=$1 hay=$2 needle=$3
    case "$hay" in
        *"$needle"*) ;;
        *) fail "$case_name" "expected '$needle' in: $hay" ;;
    esac
    pass "$case_name"
}

assert_not_contains() {
    local case_name=$1 hay=$2 needle=$3
    case "$hay" in
        *"$needle"*) fail "$case_name" "unexpected '$needle' in: $hay" ;;
    esac
    pass "$case_name"
}

assert_eq() {
    local case_name=$1 got=$2 want=$3
    if [ "$got" != "$want" ]; then
        fail "$case_name" "expected '$want', got '$got'"
    fi
    pass "$case_name"
}

file_mode() {
    local p=$1 m=""
    if m=$(stat -c '%a' "$p" 2>/dev/null); then
        printf '%s\n' "$m"
    elif m=$(stat -f '%Lp' "$p" 2>/dev/null); then
        printf '%s\n' "$m"
    else
        return 1
    fi
}

active_lines() {
    grep -v '^[[:space:]]*#' "$1" | grep -v '^[[:space:]]*$' || true
}

unit_key() {
    local file=$1 section=$2 key=$3
    awk -v sec="$section" -v k="$key" '
        /^\[/ { cur=$0; next }
        cur == "[" sec "]" && index($0, k "=") == 1 {
            sub(/^[^=]*=/, "", $0); print; exit;
        }
    ' "$file"
}

unit_key_count() {
    local file=$1 section=$2 key=$3
    awk -v sec="$section" -v k="$key" '
        /^\[/ { cur=$0; next }
        cur == "[" sec "]" && index($0, k "=") == 1 { n++ }
        END { print n + 0 }
    ' "$file"
}

make_cfg_variant() {
    local out=$1 code=$2
    python3 - "$CONFIG_EX" "$out" "$code" <<'PY'
import json, os, sys
src, out, code = sys.argv[1:4]
with open(src, "r", encoding="utf-8") as handle:
    cfg = json.load(handle)
exec(code, {"cfg": cfg})
with open(out, "w", encoding="utf-8") as handle:
    json.dump(cfg, handle, indent=2)
    handle.write("\n")
os.chmod(out, 0o600)
PY
}

make_guc_variant() {
    local out=$1 old=$2 new=$3
    python3 - "$GUC_EX" "$out" "$old" "$new" <<'PY'
import os, sys
src, out, old, new = sys.argv[1:5]
with open(src, "r", encoding="utf-8") as handle:
    text = handle.read()
if old not in text:
    raise SystemExit("fixture text not found: " + old)
text = text.replace(old, new, 1)
with open(out, "w", encoding="utf-8") as handle:
    handle.write(text)
os.chmod(out, 0o600)
PY
}

new_case() {
    CASE="$TMPROOT/$1"
    rm -rf "$CASE"
    mkdir -p "$CASE"
}

write_dummy_tls() {
    local tlsdir=$1
    mkdir -p "$tlsdir"
    local name
    for name in etcd-ca.crt etcd-gateway-client.crt aux-ca.crt aux-server.crt aux-server.key ha-aux-client.crt; do
        printf '%s\n' "dummy-test-certificate material (not a real cert) $name" > "$tlsdir/$name"
        chmod 644 "$tlsdir/$name"
    done
    for name in etcd-gateway-client.key ha-aux-client.key; do
        printf '%s\n' "dummy-test-key material (not a real key) $name" > "$tlsdir/$name"
        chmod 600 "$tlsdir/$name"
    done
}

setup_installed_fixture() {
    local root=$1
    rm -rf "$root"
    mkdir -p "$root/etc/systemd/system" "$root/etc/pgrust/tls" \
        "$root/etc/pgrust/secrets" "$root/opt/pgrust/bin" "$root/var/lib/pgrust-ha"
    install -m 0644 "$UNIT" "$root/etc/systemd/system/pgrust-ha.service"
    install -m 0640 "$GUC_EX" "$root/etc/pgrust/postgresql.ha.conf"
    python3 - "$CONFIG_EX" "$root/etc/pgrust/ha-supervisor.json" <<'PY'
import json, os, sys
src, out = sys.argv[1:3]
with open(src, "r", encoding="utf-8") as handle:
    cfg = json.load(handle)
cfg["etcd"]["endpoints"] = [
    ep.replace(".example.invalid", ".example.net") for ep in cfg["etcd"]["endpoints"]
]
with open(out, "w", encoding="utf-8") as handle:
    json.dump(cfg, handle, indent=2)
    handle.write("\n")
os.chmod(out, 0o600)
PY
    write_dummy_tls "$root/etc/pgrust/tls"
    printf '%s\n' 'placeholder-auth-line-not-a-real-password' > "$root/etc/pgrust/secrets/etcd-pgrust-password"
    chmod 600 "$root/etc/pgrust/secrets/etcd-pgrust-password"
    printf '%s\n' '#!/bin/sh' 'exit 0' > "$root/opt/pgrust/bin/pgrust-fence-provider"
    chmod 755 "$root/opt/pgrust/bin/pgrust-fence-provider"
    chmod 700 "$root/var/lib/pgrust-ha"
}

write_valid_lease_file() {
    local path=$1
    cat > "$path" <<'EOF'
schema=pgrust-ha-lease-v1
term=1
epoch=1
role=standby
leader=prod-main-1
renew_seq=1
lease_ttl_ms=10000
lease_remaining_ms=0
updated_unix_ms=1
EOF
    chmod 600 "$path"
}

# --- Static artifact checks -------------------------------------------------

run_cmd bash -n "$HELPER"
expect_ok "helper-bash-n"
run_cmd bash -n "$SCRIPT_DIR/$SCRIPT_NAME"
expect_ok "test-bash-n"

if command -v shellcheck >/dev/null 2>&1; then
    run_cmd shellcheck "$HELPER" "$SCRIPT_DIR/test_ha_systemd_units.sh"
    expect_ok "helper-shellcheck"
else
    skip "shellcheck not installed"
fi

assert_eq "unit-no-crlf" "$(grep -c $'\r' "$UNIT" || true)" "0"
assert_eq "config-no-crlf" "$(grep -c $'\r' "$CONFIG_EX" || true)" "0"
assert_eq "guc-no-crlf" "$(grep -c $'\r' "$GUC_EX" || true)" "0"
assert_eq "readme-no-crlf" "$(grep -c $'\r' "$HA_README" || true)" "0"
assert_eq "runbook-no-crlf" "$(grep -c $'\r' "$RUNBOOK" || true)" "0"

for section in '[Unit]' '[Service]' '[Install]'; do
    assert_contains "unit-section-$section" "$(active_lines "$UNIT")" "$section"
done
assert_eq "unit-type" "$(unit_key "$UNIT" Service Type)" "notify"
assert_eq "unit-notify-access" "$(unit_key "$UNIT" Service NotifyAccess)" "main"
assert_eq "unit-user" "$(unit_key "$UNIT" Service User)" "postgres"
assert_eq "unit-group" "$(unit_key "$UNIT" Service Group)" "postgres"
assert_eq "unit-exec-count" "$(unit_key_count "$UNIT" Service ExecStart)" "1"
assert_eq "unit-exec" "$(unit_key "$UNIT" Service ExecStart)" \
    "/opt/pgrust/bin/pgrust-ha run --config /etc/pgrust/ha-supervisor.json"
assert_eq "unit-watchdog" "$(unit_key "$UNIT" Service WatchdogSec)" "45s"
assert_eq "unit-restart" "$(unit_key "$UNIT" Service Restart)" "on-failure"
assert_eq "unit-restart-sec" "$(unit_key "$UNIT" Service RestartSec)" "5s"
assert_eq "unit-start-limit-interval" "$(unit_key "$UNIT" Unit StartLimitIntervalSec)" "300"
assert_eq "unit-start-limit-burst" "$(unit_key "$UNIT" Unit StartLimitBurst)" "10"
assert_eq "unit-timeout-start" "$(unit_key "$UNIT" Service TimeoutStartSec)" "30s"
assert_eq "unit-timeout-stop" "$(unit_key "$UNIT" Service TimeoutStopSec)" "30s"
assert_eq "unit-kill-signal" "$(unit_key "$UNIT" Service KillSignal)" "SIGTERM"
assert_eq "unit-kill-mode" "$(unit_key "$UNIT" Service KillMode)" "mixed"
assert_eq "unit-send-sigkill" "$(unit_key "$UNIT" Service SendSIGKILL)" "yes"
assert_eq "unit-envfile" "$(unit_key "$UNIT" Service EnvironmentFile)" "-/etc/pgrust/ha-supervisor.env"
assert_eq "unit-workingdir" "$(unit_key "$UNIT" Service WorkingDirectory)" "/var/lib/pgrust-ha"
assert_eq "unit-statedir" "$(unit_key "$UNIT" Service StateDirectory)" "pgrust-ha"
assert_eq "unit-statedirmode" "$(unit_key "$UNIT" Service StateDirectoryMode)" "0700"
assert_eq "unit-umask" "$(unit_key "$UNIT" Service UMask)" "0077"
assert_eq "unit-syslog" "$(unit_key "$UNIT" Service SyslogIdentifier)" "pgrust-ha"
assert_eq "unit-wantedby" "$(unit_key "$UNIT" Install WantedBy)" "multi-user.target"
assert_contains "unit-after-network" "$(unit_key "$UNIT" Unit After)" "network-online.target"
assert_contains "unit-after-pgrust" "$(unit_key "$UNIT" Unit After)" "pgrust.service"
assert_contains "unit-wants-network" "$(unit_key "$UNIT" Unit Wants)" "network-online.target"
assert_contains "unit-doc-runbook" "$(active_lines "$UNIT")" \
    "Documentation=file:/opt/pgrust/docs/runbooks/ha-production-deployment.md"
assert_contains "unit-doc-supervisor" "$(active_lines "$UNIT")" \
    "Documentation=file:/opt/pgrust/docs/production/etcd-ha-supervisor.md"

assert_eq "unit-protect-system" "$(unit_key "$UNIT" Service ProtectSystem)" "strict"
assert_eq "unit-protect-home" "$(unit_key "$UNIT" Service ProtectHome)" "true"
assert_eq "unit-private-tmp" "$(unit_key "$UNIT" Service PrivateTmp)" "true"
assert_eq "unit-private-devices" "$(unit_key "$UNIT" Service PrivateDevices)" "true"
assert_eq "unit-readonly" "$(unit_key "$UNIT" Service ReadOnlyPaths)" "/etc/pgrust /opt/pgrust"
assert_eq "unit-readwrite" "$(unit_key "$UNIT" Service ReadWritePaths)" "/var/lib/pgrust-ha"
assert_eq "unit-nonewprivs" "$(unit_key "$UNIT" Service NoNewPrivileges)" "true"
assert_eq "unit-caps" "$(unit_key "$UNIT" Service CapabilityBoundingSet)" ""
assert_eq "unit-ambient" "$(unit_key "$UNIT" Service AmbientCapabilities)" ""
assert_eq "unit-addr-families" "$(unit_key "$UNIT" Service RestrictAddressFamilies)" "AF_UNIX AF_INET AF_INET6"
assert_eq "unit-mde" "$(unit_key "$UNIT" Service MemoryDenyWriteExecute)" "true"
for pair in \
    "RestrictSUIDSGID=true" "RestrictRealtime=true" "LockPersonality=true" \
    "ProtectKernelTunables=true" "ProtectKernelModules=true" "ProtectKernelLogs=true" \
    "ProtectControlGroups=true" "ProtectClock=true" "ProtectHostname=true" \
    "SystemCallArchitectures=native"
do
    k=${pair%%=*}
    v=${pair#*=}
    assert_eq "unit-harden-$k" "$(unit_key "$UNIT" Service "$k")" "$v"
done

svc_active=$(active_lines "$UNIT")
for forbidden in \
    "StrictHostKeyChecking=no" "User=root" "Group=root" "chmod 777" \
    "bash -c" "sh -c" "PRIVATE KEY" "PASSPHRASE=" "PASSWORD=" "SECRET=" \
    "CAP_SYS_ADMIN" "ProtectSystem=full" "NoNewPrivileges=false"
do
    assert_not_contains "unit-forbidden-$forbidden" "$svc_active" "$forbidden"
done
assert_eq "unit-no-execpre" "$(unit_key_count "$UNIT" Service ExecStartPre)" "0"
assert_eq "unit-no-execpost" "$(unit_key_count "$UNIT" Service ExecStartPost)" "0"
assert_eq "unit-no-execreload" "$(unit_key_count "$UNIT" Service ExecReload)" "0"
assert_contains "unit-comment-watchdog-rationale" "$(cat "$UNIT")" "WatchdogSec=45s"
assert_contains "unit-comment-not-hardware" "$(cat "$UNIT")" "hardware watchdog"

# --- Config example schema/field checks -------------------------------------

python3 - "$CONFIG_EX" "$UNIT" <<'PY' > "$TMPROOT/config-check.out"
import json, os, re, sys
cfg_path, unit_path = sys.argv[1:3]
with open(cfg_path, "r", encoding="utf-8") as handle:
    raw = handle.read()
if "PRIVATE KEY" in raw:
    raise SystemExit("config example contains private key material")
for marker in ("password=", "passphrase=", "secret=", "token="):
    if marker in raw.lower():
        raise SystemExit("config example has inline secret assignment: " + marker)
cfg = json.loads(raw)
root_keys = {
    "schema", "cluster_id", "node_id", "etcd", "key_prefix",
    "lease_ttl_seconds", "renew_interval_ms", "fencing_command",
    "fencing_timeout_seconds", "aux", "lease_state_file", "poll_interval_ms",
    "watchdog_notify",
}
assert set(cfg) == root_keys, ("root keys mismatch", sorted(set(cfg) ^ root_keys))
assert set(cfg["etcd"]) == {
    "endpoints", "ca_file", "cert_file", "key_file", "auth_user",
    "auth_password_file", "request_timeout_ms", "allow_insecure_http",
}
assert set(cfg["aux"]) == {"url", "ca_file", "cert_file", "key_file", "incarnation"}
assert cfg["schema"] == "pgrust-ha-supervisor-config-v1"
assert cfg["watchdog_notify"] is True
assert cfg["etcd"]["allow_insecure_http"] is False
assert isinstance(cfg["etcd"]["endpoints"], list) and 1 <= len(cfg["etcd"]["endpoints"]) <= 32
for ep in cfg["etcd"]["endpoints"]:
    assert ep.startswith("https://") and ".invalid" in ep
assert cfg["etcd"]["auth_user"] == "pgrust"
assert cfg["etcd"]["auth_password_file"].startswith("/")
assert cfg["etcd"]["request_timeout_ms"] == 2500
assert cfg["lease_ttl_seconds"] == 10
assert cfg["renew_interval_ms"] == 2000
assert cfg["renew_interval_ms"] < cfg["lease_ttl_seconds"] * 1000 / 2
assert cfg["poll_interval_ms"] == 500
assert cfg["fencing_timeout_seconds"] == 3
assert cfg["fencing_timeout_seconds"] < cfg["lease_ttl_seconds"]
assert isinstance(cfg["fencing_command"], list) and len(cfg["fencing_command"]) >= 2
assert cfg["fencing_command"][0].startswith("/")
assert cfg["aux"]["url"] == "https://127.0.0.1:9432"
assert cfg["aux"]["incarnation"] == "1"
assert cfg["lease_state_file"] == "/var/lib/pgrust-ha/lease.state"
assert os.path.dirname(cfg["lease_state_file"]) == "/var/lib/pgrust-ha"
with open(unit_path, "r", encoding="utf-8") as handle:
    unit = handle.read()
assert "ReadWritePaths=/var/lib/pgrust-ha" in unit
assert "StateDirectory=pgrust-ha" in unit
print("config-example-schema-ok")
PY
assert_contains "config-independent-schema-check" "$(cat "$TMPROOT/config-check.out")" "config-example-schema-ok"

# --- GUC example checks -----------------------------------------------------

python3 - "$GUC_EX" "$CONFIG_EX" <<'PY' > "$TMPROOT/guc-check.out"
import json, re, sys
guc_path, cfg_path = sys.argv[1:3]
with open(guc_path, "r", encoding="utf-8") as handle:
    text = handle.read()
for needle in ("include_if_exists", "0600", "postgres", "incarnation"):
    assert needle in text, "missing doc note: " + needle
if "PRIVATE KEY" in text:
    raise SystemExit("GUC example has private key material")
guc = {}
for line in text.splitlines():
    s = line.strip()
    if not s or s.startswith("#"):
        continue
    m = re.fullmatch(r"([a-z_][a-z0-9_.]*)\s*=\s*(.*?)\s*", s)
    assert m, "malformed GUC line: " + s
    assert m.group(1) not in guc, "duplicate GUC: " + m.group(1)
    guc[m.group(1)] = m.group(2)
required = {
    "pgrust.instance_aux", "pgrust.instance_aux_listen",
    "pgrust.instance_aux_cert_file", "pgrust.instance_aux_key_file",
    "pgrust.instance_aux_ca_file", "pgrust.instance_aux_admin_identities",
    "pgrust.instance_aux_cluster", "pgrust.instance_aux_instance",
    "pgrust.instance_aux_incarnation", "pgrust.ha_lease_file",
    "pgrust.ha_lease_safety_margin_ms",
}
assert set(guc) == required, ("GUC keys mismatch", sorted(set(guc) ^ required))
assert guc["pgrust.instance_aux"] == "on"
assert guc["pgrust.instance_aux_listen"] == "'127.0.0.1:9432'"
assert guc["pgrust.instance_aux_admin_identities"] == "'pgrust-controller'"
assert guc["pgrust.ha_lease_safety_margin_ms"] == "500"
assert guc["pgrust.ha_lease_file"] == "'/var/lib/pgrust-ha/lease.state'"
for key in required:
    if key.endswith("_file"):
        value = guc[key].strip("'")
        assert value.startswith("/"), key
with open(cfg_path, "r", encoding="utf-8") as handle:
    cfg = json.load(handle)
assert guc["pgrust.instance_aux_cluster"] == "'%s'" % cfg["cluster_id"]
assert guc["pgrust.instance_aux_instance"] == "'%s'" % cfg["node_id"]
assert guc["pgrust.instance_aux_incarnation"] == "'%s'" % cfg["aux"]["incarnation"]
assert guc["pgrust.ha_lease_file"] == "'%s'" % cfg["lease_state_file"]
print("guc-example-schema-ok")
PY
assert_contains "guc-independent-schema-check" "$(cat "$TMPROOT/guc-check.out")" "guc-example-schema-ok"

# --- Helper static validation and negative schema/GUC cases -----------------

run_helper --help
expect_ok "helper-help"
assert_contains "helper-help-usage" "$LAST_OUT" "Usage: check_ha_units.sh"
run_helper --bogus
expect_fail "helper-unknown-arg" 2 "unknown argument: --bogus"
run_helper --check --apply
expect_fail "helper-check-apply-rejected" 2 "--apply is only valid with --install"
run_helper --check
expect_ok "helper-check-repo"
assert_contains "helper-check-summary" "$LAST_OUT" "static unit/config/GUC validation OK"

new_case neg-config
declare -a CFG_NEG_CASES=(
    'extra|cfg["unexpected_field"]="W251_SECRET_CANARY_DO_NOT_PRINT"|unknown field'
    'missing|del cfg["watchdog_notify"]|missing field'
    'schema|cfg["schema"]="wrong-schema"|schema must be'
    'http-endpoint|cfg["etcd"]["endpoints"]=["http://etcd-1.example.invalid:2379"]|must use https'
    'auth-half|cfg["etcd"]["auth_password_file"]=None|must both be set'
    'relative-lease|cfg["lease_state_file"]="var/lib/pgrust-ha/lease.state"|must be an absolute path'
    'outside-state-dir|cfg["lease_state_file"]="/var/lib/pgrust/lease.state"|must be in unit ReadWritePaths'
    'traversal-path|cfg["aux"]["ca_file"]="/etc/pgrust/../tls/ca.crt"|must not contain . or ..'
    'renew-too-high|cfg["renew_interval_ms"]=6000|renew_interval_ms'
    'timeout-too-high|cfg["etcd"]["request_timeout_ms"]=6000|request_timeout_ms'
    'poll-too-high|cfg["poll_interval_ms"]=12000|poll_interval_ms'
    'fence-null|cfg["fencing_command"]=None|fencing_command must be set'
    'fence-too-long|cfg["fencing_timeout_seconds"]=10|must be smaller than lease_ttl'
    'fence-relative|cfg["fencing_command"]=["pgrust-fence-provider","--node"]|must be an absolute path'
    'watchdog-off|cfg["watchdog_notify"]=False|watchdog_notify must be true'
    'bad-aux-url|cfg["aux"]["url"]="http://127.0.0.1:9432"|must use https'
    'bad-incarnation|cfg["aux"]["incarnation"]="bad/inc"|unsafe characters'
    'bad-key-prefix|cfg["key_prefix"]="/PGRUST/main"|lowercase'
    'private-key|cfg["fencing_command"]=["/opt/pgrust/bin/pgrust-fence-provider","-----BEGIN PRIVATE KEY-----"]|must not contain private key'
)
for entry in "${CFG_NEG_CASES[@]}"; do
    name=${entry%%|*}
    rest=${entry#*|}
    code=${rest%|*}
    needle=${rest##*|}
    out="$CASE/cfg-$name.json"
    make_cfg_variant "$out" "$code"
    run_helper --config "$out"
    expect_fail "config-neg-$name" 1 "$needle"
    if [ "$name" = "extra" ]; then
        assert_not_contains "config-neg-secret-not-printed" "$LAST_OUT" "W251_SECRET_CANARY_DO_NOT_PRINT"
    fi
done

new_case neg-guc
declare -a GUC_NEG_CASES=(
    'instance-aux-off|pgrust.instance_aux = on|pgrust.instance_aux = off|pgrust.instance_aux = on'
    'cluster-mismatch|pgrust.instance_aux_cluster = '\''prod-main'\''|pgrust.instance_aux_cluster = '\''other-cluster'\''|must match config cluster_id'
    'instance-mismatch|pgrust.instance_aux_instance = '\''prod-main-1'\''|pgrust.instance_aux_instance = '\''prod-main-2'\''|must match config node_id'
    'incarnation-mismatch|pgrust.instance_aux_incarnation = '\''1'\''|pgrust.instance_aux_incarnation = '\''2'\''|must match config aux.incarnation'
    'lease-path-mismatch|pgrust.ha_lease_file = '\''/var/lib/pgrust-ha/lease.state'\''|pgrust.ha_lease_file = '\''/var/lib/pgrust/lease.state'\''|must match config lease_state_file'
    'lease-relative|pgrust.ha_lease_file = '\''/var/lib/pgrust-ha/lease.state'\''|pgrust.ha_lease_file = '\''lease.state'\''|must match config lease_state_file'
    'margin-too-high|pgrust.ha_lease_safety_margin_ms = 500|pgrust.ha_lease_safety_margin_ms = 70000|must be 0..60000'
    'missing-lease-key|pgrust.ha_lease_file = '\''/var/lib/pgrust-ha/lease.state'\''|# removed|missing setting'
    'aux-listen-mismatch|pgrust.instance_aux_listen = '\''127.0.0.1:9432'\''|pgrust.instance_aux_listen = '\''127.0.0.1:9999'\''|must match config aux.url'
)
for entry in "${GUC_NEG_CASES[@]}"; do
    name=${entry%%|*}
    rest=${entry#*|}
    old=${rest%%|*}
    rest=${rest#*|}
    new=${rest%%|*}
    needle=${rest#*|}
    out="$CASE/guc-$name.conf"
    make_guc_variant "$out" "$old" "$new"
    run_helper --guc "$out"
    expect_fail "guc-neg-$name" 1 "$needle"
done

# --- Installed-state permission/config checks -------------------------------

new_case inst-valid
setup_installed_fixture "$CASE/root"
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_ok "installed-valid-absent-lease"
assert_contains "installed-valid-summary" "$LAST_OUT" "installed state validation OK"
write_valid_lease_file "$CASE/root/var/lib/pgrust-ha/lease.state"
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_ok "installed-valid-with-lease"

new_case inst-config-mode
setup_installed_fixture "$CASE/root"
chmod 644 "$CASE/root/etc/pgrust/ha-supervisor.json"
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_fail "installed-config-mode" 1 "must have mode 0600"

new_case inst-config-symlink
setup_installed_fixture "$CASE/root"
mv "$CASE/root/etc/pgrust/ha-supervisor.json" "$CASE/root/etc/pgrust/real.json"
ln -s "$CASE/root/etc/pgrust/real.json" "$CASE/root/etc/pgrust/ha-supervisor.json"
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_fail "installed-config-symlink" 1 "must not be a symlink"

new_case inst-owner
setup_installed_fixture "$CASE/root"
run_helper --installed --root "$CASE/root" --expected-owner "definitely-not-a-real-user"
expect_fail "installed-owner-check" 1 "must be owned by"

new_case inst-state-dir-mode
setup_installed_fixture "$CASE/root"
chmod 755 "$CASE/root/var/lib/pgrust-ha"
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_fail "installed-state-dir-mode" 1 "mode 0700"

new_case inst-lease-mode
setup_installed_fixture "$CASE/root"
write_valid_lease_file "$CASE/root/var/lib/pgrust-ha/lease.state"
chmod 644 "$CASE/root/var/lib/pgrust-ha/lease.state"
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_fail "installed-lease-mode" 1 "must have mode 0600"

new_case inst-lease-schema
setup_installed_fixture "$CASE/root"
printf '%s\n' 'not-a-lease' > "$CASE/root/var/lib/pgrust-ha/lease.state"
chmod 600 "$CASE/root/var/lib/pgrust-ha/lease.state"
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_fail "installed-lease-schema" 1 "malformed line"

new_case inst-auth-mode
setup_installed_fixture "$CASE/root"
chmod 644 "$CASE/root/etc/pgrust/secrets/etcd-pgrust-password"
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_fail "installed-auth-mode" 1 "etcd auth password file must have mode 0600"

new_case inst-auth-missing
setup_installed_fixture "$CASE/root"
rm "$CASE/root/etc/pgrust/secrets/etcd-pgrust-password"
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_fail "installed-auth-missing" 1 "etcd auth password file: cannot stat"

new_case inst-key-mode
setup_installed_fixture "$CASE/root"
chmod 644 "$CASE/root/etc/pgrust/tls/etcd-gateway-client.key"
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_fail "installed-key-world-readable" 1 "must not be accessible by other users"

new_case inst-key-missing
setup_installed_fixture "$CASE/root"
rm "$CASE/root/etc/pgrust/tls/aux-ca.crt"
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_fail "installed-tls-missing" 1 "aux ca_file: cannot stat"

new_case inst-fence-non-exec
setup_installed_fixture "$CASE/root"
chmod 644 "$CASE/root/opt/pgrust/bin/pgrust-fence-provider"
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_fail "installed-fence-non-exec" 1 "must be executable"

new_case inst-fence-suid
setup_installed_fixture "$CASE/root"
chmod 4755 "$CASE/root/opt/pgrust/bin/pgrust-fence-provider"
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_fail "installed-fence-suid" 1 "must not be setuid/setgid"

new_case inst-placeholder
setup_installed_fixture "$CASE/root"
python3 - "$CASE/root/etc/pgrust/ha-supervisor.json" <<'PY'
import json, sys
path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    cfg = json.load(handle)
cfg["etcd"]["endpoints"] = ["https://etcd-1.example.invalid:2379"]
with open(path, "w", encoding="utf-8") as handle:
    json.dump(cfg, handle, indent=2)
PY
chmod 600 "$CASE/root/etc/pgrust/ha-supervisor.json"
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_fail "installed-placeholder-endpoint" 1 "must be a real https endpoint"

new_case inst-guc-mismatch
setup_installed_fixture "$CASE/root"
python3 - "$CASE/root/etc/pgrust/postgresql.ha.conf" <<'PY'
import sys
path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    text = handle.read()
text = text.replace("pgrust.ha_lease_file = '/var/lib/pgrust-ha/lease.state'",
                    "pgrust.ha_lease_file = '/var/lib/pgrust/lease.state'", 1)
with open(path, "w", encoding="utf-8") as handle:
    handle.write(text)
PY
run_helper --installed --root "$CASE/root" --expected-owner "$TEST_OWNER"
expect_fail "installed-guc-mismatch" 1 "installed GUC file missing expected setting"

# --- Install helper dry-run/apply behavior ----------------------------------

new_case install-dry
run_helper --install --root "$CASE/root"
expect_ok "install-dry-run"
assert_contains "install-dry-run-plan" "$LAST_OUT" "[dry-run]"
assert_contains "install-dry-run-unit" "$LAST_OUT" "pgrust-ha.service"
if [ -e "$CASE/root/etc/systemd/system/pgrust-ha.service" ]; then
    fail "install-dry-run-no-write" "dry-run created unit file"
fi
pass "install-dry-run-no-write"

new_case install-apply
run_helper --install --apply --root "$CASE/root"
expect_ok "install-apply"
assert_eq "install-unit-mode" "$(file_mode "$CASE/root/etc/systemd/system/pgrust-ha.service")" "644"
assert_eq "install-config-example-mode" "$(file_mode "$CASE/root/etc/pgrust/ha-supervisor.json.example")" "600"
assert_eq "install-guc-example-mode" "$(file_mode "$CASE/root/etc/pgrust/postgresql.ha.conf.example")" "644"
assert_eq "install-readme-mode" "$(file_mode "$CASE/root/opt/pgrust/docs/ha/README.md")" "644"
assert_eq "install-runbook-mode" "$(file_mode "$CASE/root/opt/pgrust/docs/runbooks/ha-production-deployment.md")" "644"
if [ -e "$CASE/root/etc/pgrust/ha-supervisor.json" ] || [ -e "$CASE/root/etc/pgrust/postgresql.ha.conf" ]; then
    fail "install-does-not-create-active-config" "active config files must not be auto-created"
fi
pass "install-does-not-create-active-config"
printf '%s\n' 'keep-existing-active-config' > "$CASE/root/etc/pgrust/ha-supervisor.json"
chmod 600 "$CASE/root/etc/pgrust/ha-supervisor.json"
run_helper --install --apply --root "$CASE/root"
expect_ok "install-apply-idempotent"
assert_eq "install-preserves-active-config" \
    "$(cat "$CASE/root/etc/pgrust/ha-supervisor.json")" "keep-existing-active-config"

# --- Optional real pgrust-ha check against generated files ------------------

if [ "$LIVE" -eq 0 ] && [ -n "${PGRUST_HA_BIN:-}" ] && [ -x "${PGRUST_HA_BIN:-}" ]; then
    new_case pgrust-ha-check
    BIN_DIR="$CASE/ha"
    mkdir -p "$BIN_DIR/tls" "$BIN_DIR/lease"
    chmod 700 "$BIN_DIR/lease"
    if command -v openssl >/dev/null 2>&1; then
        openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=w251-ha-test' \
            -keyout "$BIN_DIR/tls/client.key" -out "$BIN_DIR/tls/client.crt" >/dev/null 2>&1
        chmod 600 "$BIN_DIR/tls/client.key"
        cp "$BIN_DIR/tls/client.crt" "$BIN_DIR/tls/ca.crt"
        printf '%s\n' 'placeholder-password-not-real' > "$BIN_DIR/password"
        chmod 600 "$BIN_DIR/password"
        printf '%s\n' '#!/bin/sh' 'exit 0' > "$BIN_DIR/fence"
        chmod 755 "$BIN_DIR/fence"
        python3 - "$CONFIG_EX" "$CASE/ha-supervisor.json" "$BIN_DIR" <<'PY'
import json, os, sys
src, out, root = sys.argv[1:4]
with open(src, "r", encoding="utf-8") as handle:
    cfg = json.load(handle)
cfg["etcd"]["endpoints"] = ["https://127.0.0.1:1"]
cfg["etcd"]["ca_file"] = root + "/tls/ca.crt"
cfg["etcd"]["cert_file"] = root + "/tls/client.crt"
cfg["etcd"]["key_file"] = root + "/tls/client.key"
cfg["etcd"]["auth_password_file"] = root + "/password"
cfg["etcd"]["request_timeout_ms"] = 500
cfg["lease_ttl_seconds"] = 2
cfg["renew_interval_ms"] = 500
cfg["poll_interval_ms"] = 100
cfg["fencing_timeout_seconds"] = 1
cfg["fencing_command"] = [root + "/fence"]
cfg["aux"]["ca_file"] = root + "/tls/ca.crt"
cfg["aux"]["cert_file"] = root + "/tls/client.crt"
cfg["aux"]["key_file"] = root + "/tls/client.key"
cfg["lease_state_file"] = root + "/lease/lease.state"
with open(out, "w", encoding="utf-8") as handle:
    json.dump(cfg, handle, indent=2)
    handle.write("\n")
os.chmod(out, 0o600)
PY
        run_cmd env -i PATH="$PATH" HOME="$TMPROOT" LC_ALL=C "$PGRUST_HA_BIN" check --config "$CASE/ha-supervisor.json"
        expect_ok "pgrust-ha-check-real-binary"
        assert_contains "pgrust-ha-check-schema" "$LAST_OUT" '"schema": "pgrust-ha-check-v1"'
        assert_contains "pgrust-ha-check-ok" "$LAST_OUT" '"ok": true'
        assert_contains "pgrust-ha-check-auth" "$LAST_OUT" '"auth_configured": true'
        assert_contains "pgrust-ha-check-offline" "$LAST_OUT" '"network_calls_performed": false'
        assert_contains "pgrust-ha-check-no-mutations" "$LAST_OUT" '"mutations_performed": false'
        if [ -e "$BIN_DIR/lease/lease.state" ]; then
            fail "pgrust-ha-check-no-lease-mutation" "check created lease file"
        fi
        pass "pgrust-ha-check-no-lease-mutation"
    else
        skip "pgrust-ha check real binary (openssl not available)"
    fi
else
    skip "pgrust-ha check real binary (set PGRUST_HA_BIN=/path/to/pgrust-ha)"
fi

# --- Optional disposable real-systemd live drill ----------------------------

run_live_container() {
    command -v docker >/dev/null 2>&1 || fail "live-container-docker" "docker not available"
    docker info >/dev/null 2>&1 || fail "live-container-docker" "docker daemon not available"

    local tag="w251ha$$"
    local hostdir="$TMPROOT/live"
    mkdir -p "$hostdir"
    cp "$PGRUST_HA_BIN" "$hostdir/pgrust-ha"
    chmod 755 "$hostdir/pgrust-ha"
    printf '%s\n' '#!/bin/sh' 'exit 0' > "$hostdir/pgrust-fence-provider"
    chmod 755 "$hostdir/pgrust-fence-provider"
    python3 - "$CONFIG_EX" "$hostdir/ha-supervisor.json" <<'PY'
import json, os, sys
src, out = sys.argv[1:3]
with open(src, "r", encoding="utf-8") as handle:
    cfg = json.load(handle)
cfg["etcd"]["endpoints"] = ["https://127.0.0.1:1"]
cfg["lease_state_file"] = "/var/lib/pgrust-ha/lease.state"
with open(out, "w", encoding="utf-8") as handle:
    json.dump(cfg, handle, indent=2)
    handle.write("\n")
os.chmod(out, 0o600)
PY

    LIVE_CONTAINER="w251-ha-sd-${tag}"
    docker rm -f "$LIVE_CONTAINER" >/dev/null 2>&1 || true
    docker run -d --name "$LIVE_CONTAINER" --platform "$CONTAINER_PLATFORM" \
        --privileged --cgroupns=host --tmpfs /run --tmpfs /run/lock --tmpfs /tmp \
        --security-opt seccomp=unconfined --security-opt apparmor=unconfined \
        --stop-signal=SIGRTMIN+3 "$CONTAINER_IMAGE" /lib/systemd/systemd >/dev/null

    local ready=0
    for _ in $(seq 1 30); do
        local state=""
        state=$(docker exec "$LIVE_CONTAINER" systemctl is-system-running 2>/dev/null || true)
        case "$state" in
            running|degraded)
                ready=1
                break
                ;;
        esac
        sleep 1
    done
    if [ "$ready" -ne 1 ]; then
        docker exec "$LIVE_CONTAINER" systemctl --failed --no-pager 2>&1 || true
        docker logs "$LIVE_CONTAINER" 2>&1 | tail -50 || true
        fail "live-container-systemd-boot" "systemd did not reach running state"
    fi
    pass "live-container-systemd-boot"
    local failed_units
    failed_units=$(docker exec "$LIVE_CONTAINER" systemctl --failed --no-legend 2>/dev/null | wc -l | tr -d ' ')
    assert_eq "live-container-zero-failed-units" "$failed_units" "0"

    docker exec "$LIVE_CONTAINER" /bin/sh -c '
        id postgres >/dev/null 2>&1 || { groupadd --system postgres; useradd --system --gid postgres --home-dir /var/lib/pgrust --shell /usr/sbin/nologin postgres; }
        mkdir -p /etc/pgrust/tls /etc/pgrust/secrets /opt/pgrust/bin /etc/systemd/system
        openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=w251-etcd-ca \
            -keyout /tmp/etcd-ca.key -out /etc/pgrust/tls/etcd-ca.crt >/dev/null 2>&1
        openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=w251-etcd-client \
            -keyout /etc/pgrust/tls/etcd-gateway-client.key -out /etc/pgrust/tls/etcd-gateway-client.crt >/dev/null 2>&1
        openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=w251-aux-ca \
            -keyout /tmp/aux-ca.key -out /etc/pgrust/tls/aux-ca.crt >/dev/null 2>&1
        openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=w251-aux-client \
            -keyout /etc/pgrust/tls/ha-aux-client.key -out /etc/pgrust/tls/ha-aux-client.crt >/dev/null 2>&1
        openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=w251-aux-server \
            -keyout /etc/pgrust/tls/aux-server.key -out /etc/pgrust/tls/aux-server.crt >/dev/null 2>&1
        cp /etc/pgrust/tls/aux-ca.crt /etc/pgrust/tls/etcd-ca.crt 2>/dev/null || true
        printf "%s\n" "W251_FAKE_ETCD_PASSWORD_DO_NOT_LOG" > /etc/pgrust/secrets/etcd-pgrust-password
        chmod 0600 /etc/pgrust/secrets/etcd-pgrust-password
        chown postgres:postgres /etc/pgrust/secrets/etcd-pgrust-password
        chmod 0600 /etc/pgrust/tls/*.key
        chown postgres:postgres /etc/pgrust/tls/*.key
        chmod 0644 /etc/pgrust/tls/*.crt
        rm -f /tmp/etcd-ca.key /tmp/aux-ca.key
    '
    docker cp "$hostdir/pgrust-ha" "$LIVE_CONTAINER:/opt/pgrust/bin/pgrust-ha"
    docker cp "$hostdir/pgrust-fence-provider" "$LIVE_CONTAINER:/opt/pgrust/bin/pgrust-fence-provider"
    docker cp "$UNIT" "$LIVE_CONTAINER:/etc/systemd/system/pgrust-ha.service"
    docker cp "$hostdir/ha-supervisor.json" "$LIVE_CONTAINER:/etc/pgrust/ha-supervisor.json"
    docker exec "$LIVE_CONTAINER" /bin/sh -c '
        chmod 0755 /opt/pgrust/bin/pgrust-ha /opt/pgrust/bin/pgrust-fence-provider
        chown postgres:postgres /etc/pgrust/ha-supervisor.json
        chmod 0600 /etc/pgrust/ha-supervisor.json
    '

    run_cmd docker exec "$LIVE_CONTAINER" systemd-analyze verify /etc/systemd/system/pgrust-ha.service
    expect_ok "live-systemd-analyze-verify"
    run_cmd docker exec "$LIVE_CONTAINER" systemd-analyze security --offline=yes pgrust-ha.service
    expect_ok "live-systemd-analyze-security"
    assert_contains "live-security-exposure" "$LAST_OUT" "Overall exposure level"

    run_cmd docker exec "$LIVE_CONTAINER" /bin/sh -c \
        'systemctl daemon-reload && systemctl enable pgrust-ha >/dev/null 2>&1 && systemctl start pgrust-ha && systemctl is-active pgrust-ha'
    expect_ok "live-enable-start"
    assert_eq "live-active-state" "$LAST_OUT" "active"

    sleep 3
    run_cmd docker exec "$LIVE_CONTAINER" /bin/sh -c \
        'systemctl show pgrust-ha -p MainPID,ActiveState,SubState,NRestarts,WatchdogUSec,Type,NotifyAccess,User,Group,Restart,ProtectSystem,NoNewPrivileges,ReadWritePaths,ReadOnlyPaths,PrivateTmp,PrivateDevices,RestrictAddressFamilies,MemoryDenyWriteExecute'
    expect_ok "live-systemctl-show"
    assert_contains "live-show-type" "$LAST_OUT" "Type=notify"
    assert_contains "live-show-notify" "$LAST_OUT" "NotifyAccess=main"
    case "$LAST_OUT" in
        *"WatchdogUSec=45000000"*|*"WatchdogUSec=45s"*) ;;
        *) fail "live-show-watchdog" "expected WatchdogUSec 45s/45000000" "$LAST_OUT" ;;
    esac
    pass "live-show-watchdog"
    assert_contains "live-show-user" "$LAST_OUT" "User=postgres"
    assert_contains "live-show-restart" "$LAST_OUT" "Restart=on-failure"
    assert_contains "live-show-protect" "$LAST_OUT" "ProtectSystem=strict"
    assert_contains "live-show-nonewprivs" "$LAST_OUT" "NoNewPrivileges=yes"
    assert_contains "live-show-active" "$LAST_OUT" "ActiveState=active"
    assert_contains "live-show-nrestarts" "$LAST_OUT" "NRestarts=0"
    main_pid=$(printf '%s\n' "$LAST_OUT" | awk -F= '/^MainPID=/{print $2}')
    if [ -z "$main_pid" ] || [ "$main_pid" = "0" ]; then
        fail "live-mainpid" "expected live MainPID, got '$main_pid'"
    fi
    pass "live-mainpid"

    run_cmd docker exec "$LIVE_CONTAINER" /bin/sh -c \
        'stat -c "%U:%G %a" /var/lib/pgrust-ha/lease.state && head -6 /var/lib/pgrust-ha/lease.state'
    expect_ok "live-lease-state"
    assert_contains "live-lease-owner-mode" "$LAST_OUT" "postgres:postgres 600"
    assert_contains "live-lease-schema" "$LAST_OUT" "schema=pgrust-ha-lease-v1"
    assert_contains "live-lease-standby" "$LAST_OUT" "role=standby"

    run_cmd docker exec "$LIVE_CONTAINER" /bin/sh -c \
        'tr "\0" "\n" < /proc/'"$main_pid"'/status | grep -E "^(NoNewPrivs|CapEff|CapBnd):"'
    expect_ok "live-proc-status"
    assert_contains "live-proc-nonewprivs" "$LAST_OUT" "NoNewPrivs:	1"
    assert_contains "live-proc-capeff" "$LAST_OUT" "CapEff:	0000000000000000"
    assert_contains "live-proc-capbnd" "$LAST_OUT" "CapBnd:	0000000000000000"

    run_cmd docker exec "$LIVE_CONTAINER" /bin/sh -c \
        'journalctl -u pgrust-ha --no-pager -o cat -n 50'
    expect_ok "live-journal-startup"
    assert_contains "live-journal-startup-action" "$LAST_OUT" '"action":"startup"'
    assert_contains "live-journal-standby" "$LAST_OUT" '"role":"standby"'
    assert_not_contains "live-journal-no-secret" "$LAST_OUT" "W251_FAKE_ETCD_PASSWORD_DO_NOT_LOG"

    run_cmd docker exec "$LIVE_CONTAINER" /bin/sh -c \
        'systemctl stop pgrust-ha && systemctl show pgrust-ha -p ActiveState,SubState,ExecMainStatus,MainPID'
    expect_ok "live-graceful-stop"
    assert_contains "live-stop-active" "$LAST_OUT" "ActiveState=inactive"
    assert_contains "live-stop-substate" "$LAST_OUT" "SubState=dead"
    assert_contains "live-stop-status" "$LAST_OUT" "ExecMainStatus=0"
    run_cmd docker exec "$LIVE_CONTAINER" /bin/sh -c \
        'journalctl -u pgrust-ha --no-pager -o cat | tail -5; stat -c "%a" /var/lib/pgrust-ha/lease.state'
    expect_ok "live-stop-journal-lease"
    assert_contains "live-stop-shutdown" "$LAST_OUT" '"action":"shutdown_complete"'
    assert_contains "live-stop-lease-mode" "$LAST_OUT" "600"

    run_cmd docker exec "$LIVE_CONTAINER" /bin/sh -c \
        'systemctl start pgrust-ha && sleep 1 && systemctl show -p MainPID --value pgrust-ha'
    expect_ok "live-restart-for-kill"
    pid1=$LAST_OUT
    docker exec "$LIVE_CONTAINER" /bin/sh -c "kill -9 $pid1"
    local restarted=0
    for _ in $(seq 1 20); do
        local show="" active_ok=0 nr_ok=0
        show=$(docker exec "$LIVE_CONTAINER" systemctl show pgrust-ha -p ActiveState,NRestarts,MainPID 2>/dev/null || true)
        case "$show" in *"ActiveState=active"*) active_ok=1 ;; esac
        case "$show" in *"NRestarts=1"*) nr_ok=1 ;; esac
        if [ "$active_ok" -eq 1 ] && [ "$nr_ok" -eq 1 ]; then
            restarted=1
            break
        fi
        sleep 1
    done
    if [ "$restarted" -ne 1 ]; then
        docker exec "$LIVE_CONTAINER" journalctl -u pgrust-ha --no-pager -n 40 2>&1 || true
        fail "live-sigkill-restart" "unit did not restart after SIGKILL within 20s"
    fi
    pass "live-sigkill-restart"
    run_cmd docker exec "$LIVE_CONTAINER" /bin/sh -c \
        'systemctl stop pgrust-ha && systemctl show pgrust-ha -p ActiveState,ExecMainStatus'
    expect_ok "live-final-stop"
    assert_contains "live-final-inactive" "$LAST_OUT" "ActiveState=inactive"
    assert_contains "live-final-status" "$LAST_OUT" "ExecMainStatus=0"

    run_cmd docker exec "$LIVE_CONTAINER" /bin/sh -c \
        'journalctl -u pgrust-ha --no-pager -o cat'
    expect_ok "live-journal-secret-sweep-read"
    assert_not_contains "live-journal-secret-sweep" "$LAST_OUT" "W251_FAKE_ETCD_PASSWORD_DO_NOT_LOG"
    assert_not_contains "live-journal-no-key-material" "$LAST_OUT" "PRIVATE KEY"

    docker rm -f "$LIVE_CONTAINER" >/dev/null 2>&1 || true
    LIVE_CONTAINER=""
}

if [ "$LIVE" -eq 1 ]; then
    run_live_container
fi

printf '%s: %d passed, %d failed\n' "$SCRIPT_NAME" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -ne 0 ]; then
    exit 1
fi
