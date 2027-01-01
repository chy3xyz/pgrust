#!/usr/bin/env bash
# pgrust HA deployment artifact validator and dry-run-friendly install helper.
#
# Validates deploy/ha/pgrust-ha.service, pgrust-ha-supervisor.json.example and
# pgrust.ha.conf.example against the W247/W248 supervisor config schema,
# hardening baseline and lease-state/permission contract. Never reads or prints
# secret values; auth passwords/keys are referenced by path only.
#
# Usage:
#   check_ha_units.sh [--check] [--config FILE] [--guc FILE]
#   check_ha_units.sh --installed [--root DIR] [--expected-owner USER]
#   check_ha_units.sh --install [--apply] [--root DIR]
#   check_ha_units.sh --help
#
# Modes:
#   --check (default)  static validation of repo artifacts (unit, config
#                      example, GUC example, doc paths). --config/--guc replace
#                      the repo example files for custom validation.
#   --installed        validate an installed target root (default /): unit mode,
#                      configuration mode 0600/owner, lease state dir 0700 and
#                      lease/auth/key permissions, TLS files, fencing executable,
#                      placeholder endpoints rejected.
#   --install          validate artifacts, then print install commands; add
#                      --apply to actually write unit/examples under --root.
#                      Never overwrites /etc/pgrust/ha-supervisor.json or
#                      /etc/pgrust/postgresql.ha.conf.
#
# Exit codes: 0 PASS, 1 validation failure, 2 usage error.
set -euo pipefail
export LC_ALL=C

PROG=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd -P)

MODE="check"
CONFIG=""
GUC=""
ROOT="/"
EXPECTED_OWNER="postgres"
APPLY=0

usage() {
    cat <<'EOF'
Usage: check_ha_units.sh [--check] [--config FILE] [--guc FILE]
       check_ha_units.sh --installed [--root DIR] [--expected-owner USER]
       check_ha_units.sh --install [--apply] [--root DIR]
       check_ha_units.sh --help

Modes:
  --check (default)  Static validation of deploy/ha artifacts (unit hardening,
                     config JSON schema/constraints, GUC example consistency,
                     doc path existence).
  --config FILE      Validate FILE instead of the repo config example.
  --guc FILE         Validate FILE instead of the repo GUC example.
  --installed        Validate installed state under --root (default /):
                     regular non-symlink unit and config with mode 0600 owned
                     by --expected-owner (default postgres), StateDirectory
                     /var/lib/pgrust-ha mode 0700, optional lease state file
                     and auth password file mode 0600, TLS key permissions,
                     executable fencing provider, no placeholder .invalid etcd
                     endpoints or missing fencing_command.
  --install          Print install commands for unit/config/GUC examples.
  --apply            With --install, actually write under --root (refuses to
                     overwrite /etc/pgrust/ha-supervisor.json or
                     /etc/pgrust/postgresql.ha.conf).
  --root DIR         Target root for --install/--installed (default /).
  --expected-owner U Service account for permission checks (default postgres).
  --help             Show this help.

Never prints secrets or file contents. Exit codes: 0 PASS, 1 failure, 2 usage.
EOF
}

die_usage() {
    printf '%s: error: %s\n' "$PROG" "$*" >&2
    exit 2
}

die() {
    printf '%s: FAIL: %s\n' "$PROG" "$*" >&2
    exit 1
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --check) MODE="check"; shift ;;
        --config)
            [ "$#" -ge 2 ] || die_usage "--config requires FILE"
            CONFIG=$2; shift 2 ;;
        --guc)
            [ "$#" -ge 2 ] || die_usage "--guc requires FILE"
            GUC=$2; shift 2 ;;
        --installed) MODE="installed"; shift ;;
        --install) MODE="install"; shift ;;
        --apply) APPLY=1; shift ;;
        --root)
            [ "$#" -ge 2 ] || die_usage "--root requires DIR"
            ROOT=$2; shift 2 ;;
        --expected-owner)
            [ "$#" -ge 2 ] || die_usage "--expected-owner requires USER"
            EXPECTED_OWNER=$2; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) die_usage "unknown argument: $1 (try --help)" ;;
    esac
done

if [ "$MODE" = "check" ] && [ "$APPLY" -eq 1 ]; then
    die_usage "--apply is only valid with --install"
fi
if [ "$ROOT" != "/" ] && [ -n "$ROOT" ]; then
    ROOT=${ROOT%/}
    [ -n "$ROOT" ] || ROOT="/"
fi

command -v python3 >/dev/null 2>&1 || die "python3 is required for artifact validation"

UNIT="$REPO_ROOT/deploy/ha/pgrust-ha.service"
CONFIG_EX="$REPO_ROOT/deploy/ha/pgrust-ha-supervisor.json.example"
GUC_EX="$REPO_ROOT/deploy/ha/pgrust.ha.conf.example"

validate_static() {
    local cfg=${CONFIG:-$CONFIG_EX}
    local guc=${GUC:-$GUC_EX}
    [ -f "$UNIT" ] || die "missing unit file: $UNIT"
    [ -f "$cfg" ] || die "missing config file: $cfg"
    [ -f "$guc" ] || die "missing GUC file: $guc"
    python3 - "$UNIT" "$cfg" "$guc" "$REPO_ROOT" "$CONFIG" <<'PY'
import json
import os
import re
import stat
import sys

unit_path, cfg_path, guc_path, repo_root, explicit_cfg = sys.argv[1:6]


def fail(msg):
    sys.stderr.write("check_ha_units: FAIL: %s\n" % msg)
    sys.exit(1)


def read_text(path, label):
    try:
        st = os.lstat(path)
    except OSError as exc:
        fail("%s: cannot stat: %s" % (label, exc))
    if stat.S_ISLNK(st.st_mode):
        fail("%s must not be a symlink" % label)
    if not stat.S_ISREG(st.st_mode):
        fail("%s must be a regular file" % label)
    if st.st_size > 1024 * 1024:
        fail("%s is too large" % label)
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return handle.read()
    except (OSError, UnicodeDecodeError) as exc:
        fail("%s: cannot read: %s" % (label, exc))


def parse_unit(text, label):
    if text.startswith("\ufeff"):
        fail("%s has a UTF-8 BOM" % label)
    if "\r" in text:
        fail("%s contains CR/CRLF line endings" % label)
    sections = {}
    current = None
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or line.startswith(";"):
            continue
        if line.startswith("[") and line.endswith("]"):
            current = line[1:-1]
            sections.setdefault(current, {})
            continue
        if current is None or "=" not in line:
            fail("%s has malformed line: %s" % (label, line[:80]))
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        sections[current].setdefault(key, []).append(value)
    return sections


def unit_single(sections, section, key, label):
    values = sections.get(section, {}).get(key, [])
    if len(values) != 1:
        fail("%s: expected exactly one [%s] %s= (found %d)" % (label, section, key, len(values)))
    return values[0]


def unit_contains(sections, section, key, needle, label):
    value = unit_single(sections, section, key, label)
    if needle not in value.split():
        fail("%s: [%s] %s= must contain %s" % (label, section, key, needle))
    return value


unit = read_text(unit_path, "unit file")
if "PRIVATE KEY" in unit:
    fail("unit file contains private key material")
u = parse_unit(unit, "unit file")
for sec in ("Unit", "Service", "Install"):
    if sec not in u:
        fail("unit file missing [%s] section" % sec)

exact = {
    ("Unit", "StartLimitIntervalSec"): "300",
    ("Unit", "StartLimitBurst"): "10",
    ("Service", "Type"): "notify",
    ("Service", "NotifyAccess"): "main",
    ("Service", "User"): "postgres",
    ("Service", "Group"): "postgres",
    ("Service", "ExecStart"): "/opt/pgrust/bin/pgrust-ha run --config /etc/pgrust/ha-supervisor.json",
    ("Service", "TimeoutStartSec"): "30s",
    ("Service", "TimeoutStopSec"): "30s",
    ("Service", "KillSignal"): "SIGTERM",
    ("Service", "KillMode"): "mixed",
    ("Service", "SendSIGKILL"): "yes",
    ("Service", "Restart"): "on-failure",
    ("Service", "RestartSec"): "5s",
    ("Service", "WatchdogSec"): "45s",
    ("Service", "EnvironmentFile"): "-/etc/pgrust/ha-supervisor.env",
    ("Service", "WorkingDirectory"): "/var/lib/pgrust-ha",
    ("Service", "StateDirectory"): "pgrust-ha",
    ("Service", "StateDirectoryMode"): "0700",
    ("Service", "UMask"): "0077",
    ("Service", "StandardOutput"): "journal",
    ("Service", "StandardError"): "journal",
    ("Service", "SyslogIdentifier"): "pgrust-ha",
    ("Service", "ProtectSystem"): "strict",
    ("Service", "ProtectHome"): "true",
    ("Service", "PrivateTmp"): "true",
    ("Service", "PrivateDevices"): "true",
    ("Service", "ReadOnlyPaths"): "/etc/pgrust /opt/pgrust",
    ("Service", "ReadWritePaths"): "/var/lib/pgrust-ha",
    ("Service", "NoNewPrivileges"): "true",
    ("Service", "CapabilityBoundingSet"): "",
    ("Service", "AmbientCapabilities"): "",
    ("Service", "RestrictSUIDSGID"): "true",
    ("Service", "RestrictRealtime"): "true",
    ("Service", "LockPersonality"): "true",
    ("Service", "ProtectKernelTunables"): "true",
    ("Service", "ProtectKernelModules"): "true",
    ("Service", "ProtectKernelLogs"): "true",
    ("Service", "ProtectControlGroups"): "true",
    ("Service", "ProtectClock"): "true",
    ("Service", "ProtectHostname"): "true",
    ("Service", "SystemCallArchitectures"): "native",
    ("Service", "RestrictAddressFamilies"): "AF_UNIX AF_INET AF_INET6",
    ("Service", "MemoryDenyWriteExecute"): "true",
    ("Install", "WantedBy"): "multi-user.target",
}
for (sec, key), want in exact.items():
    got = unit_single(u, sec, key, "unit file")
    if got != want:
        fail("unit file [%s] %s= expected %r, got %r" % (sec, key, want, got))

if len(u.get("Service", {}).get("ExecStart", [])) != 1:
    fail("unit file must have exactly one ExecStart=")
for forbidden_key in ("ExecStartPre", "ExecStartPost", "ExecReload", "PermissionsStartOnly", "RootDirectory"):
    if forbidden_key in u.get("Service", {}):
        fail("unit file must not contain [Service] %s=" % forbidden_key)
if "Documentation" not in u.get("Unit", {}):
    fail("unit file missing [Unit] Documentation=")
docs = u["Unit"]["Documentation"]
for required in (
    "file:/opt/pgrust/docs/runbooks/ha-production-deployment.md",
):
    if required not in docs:
        fail("unit file Documentation= must contain %s" % required)
for doc in docs:
    if isinstance(doc, str) and "/docs/production/" in doc:
        fail("unit file Documentation= must not reference repo-only docs/production: %s" % doc)
unit_contains(u, "Unit", "After", "network-online.target", "unit file")
unit_contains(u, "Unit", "After", "pgrust.service", "unit file")
unit_contains(u, "Unit", "Wants", "network-online.target", "unit file")

active_unit = "\n".join(
    line for line in unit.splitlines()
    if line.strip() and not line.lstrip().startswith(("#", ";"))
)
for pat, why in (
    (r"(?i)StrictHostKeyChecking\s*=\s*no", "unsafe SSH host-key bypass"),
    (r"(?i)\b(password|passphrase|secret|token)\s*=", "secret-looking assignment"),
    (r"PRIVATE KEY", "private key material"),
    (r"(?i)NoNewPrivileges\s*=\s*(no|false|0)", "NoNewPrivileges disabled"),
    (r"(?i)User\s*=\s*root\b", "root User="),
    (r"(?i)Group\s*=\s*root\b", "root Group="),
    (r"(?i)chmod\s+777", "world-writable mode"),
    (r"/bin/(sh|bash)\s+-c", "shell wrapper in ExecStart"),
):
    if re.search(pat, active_unit):
        fail("unit file contains forbidden content: %s" % why)
for rw in unit_single(u, "Service", "ReadWritePaths", "unit file").split():
    if rw in ("/", "/var", "/etc", "/tmp", "/opt", "/var/lib", "/var/lib/pgrust"):
        fail("unit file ReadWritePaths is too broad: %s" % rw)
    if not rw.startswith("/"):
        fail("unit file ReadWritePaths must be absolute: %s" % rw)
unit_statedir = unit_single(u, "Service", "StateDirectory", "unit file")
if unit_statedir != "pgrust-ha":
    fail("unit file StateDirectory= must be pgrust-ha")
state_dir = "/var/lib/pgrust-ha"
allowed_rw = set(unit_single(u, "Service", "ReadWritePaths", "unit file").split())
if state_dir not in allowed_rw:
    fail("unit file ReadWritePaths= must include %s" % state_dir)

watchdog_raw = unit_single(u, "Service", "WatchdogSec", "unit file")
m = re.fullmatch(r"([0-9]+)s", watchdog_raw)
if not m:
    fail("unit file WatchdogSec= must be seconds (example 45s)")
watchdog_sec = int(m.group(1))
if not (30 <= watchdog_sec <= 300):
    fail("unit file WatchdogSec out of expected range 30..300s")

ROOT_KEYS = {
    "schema", "cluster_id", "node_id", "etcd", "key_prefix",
    "lease_ttl_seconds", "renew_interval_ms", "fencing_command",
    "fencing_timeout_seconds", "aux", "lease_state_file", "poll_interval_ms",
    "watchdog_notify",
}
ETCD_KEYS = {
    "endpoints", "ca_file", "cert_file", "key_file", "auth_user",
    "auth_password_file", "request_timeout_ms", "allow_insecure_http",
}
AUX_KEYS = {"url", "ca_file", "cert_file", "key_file", "incarnation"}


def check_keys(obj, required, ctx):
    if not isinstance(obj, dict):
        fail("config %s must be a JSON object" % ctx)
    extra = sorted(set(obj) - set(required))
    missing = sorted(set(required) - set(obj))
    if extra:
        fail("config %s has unknown field(s): %s" % (ctx, ", ".join(extra)))
    if missing:
        fail("config %s missing field(s): %s" % (ctx, ", ".join(missing)))


def is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def check_path(value, ctx):
    if not isinstance(value, str) or not value or len(value) > 4096:
        fail("config %s must be a non-empty string" % ctx)
    if "\x00" in value or any(ord(ch) < 32 or ord(ch) == 127 for ch in value):
        fail("config %s contains NUL/control characters" % ctx)
    if not value.startswith("/"):
        fail("config %s must be an absolute path" % ctx)
    parts = value.split("/")
    for part in parts[1:]:
        if part in (".", ".."):
            fail("config %s must not contain . or .. components" % ctx)
    if value.rstrip("/") == "":
        fail("config %s must name a file" % ctx)


def check_origin(value, ctx, allow_http=False):
    if not isinstance(value, str) or not value or len(value) > 2048:
        fail("config %s must be a non-empty URL string" % ctx)
    if any(ch.isspace() or ord(ch) < 32 for ch in value):
        fail("config %s contains whitespace/control characters" % ctx)
    if "://" not in value:
        fail("config %s must have a scheme" % ctx)
    scheme, rest = value.split("://", 1)
    if scheme not in (("http", "https") if allow_http else ("https",)):
        fail("config %s must use https" % ctx)
    authority = rest[:-1] if rest.endswith("/") else rest
    if not authority or any(c in authority for c in "/?#@\\ "):
        fail("config %s must be an origin without path/userinfo/query" % ctx)
    if ":" not in authority:
        fail("config %s must include :port" % ctx)
    host, port = authority.rsplit(":", 1)
    if not host or not re.fullmatch(r"[0-9]{1,5}", port) or not (1 <= int(port) <= 65535):
        fail("config %s has invalid host/port" % ctx)
    return host, int(port)


raw_cfg = read_text(cfg_path, "config file")
if "PRIVATE KEY" in raw_cfg:
    fail("config example must not contain private key material")
try:
    cfg = json.loads(raw_cfg)
except json.JSONDecodeError as exc:
    fail("config is not valid JSON (line %d column %d)" % (exc.lineno, exc.colno))

check_keys(cfg, ROOT_KEYS, "root")
if cfg.get("schema") != "pgrust-ha-supervisor-config-v1":
    fail('config schema must be "pgrust-ha-supervisor-config-v1"')


def check_id(value, ctx, max_len):
    if not isinstance(value, str) or not value or len(value) > max_len:
        fail("config %s must be a string of length 1..%d" % (ctx, max_len))
    if value in (".", "..") or not re.fullmatch(r"[A-Za-z0-9._-]+", value):
        fail("config %s contains unsafe characters" % ctx)


check_id(cfg.get("cluster_id"), "cluster_id", 128)
check_id(cfg.get("node_id"), "node_id", 128)

etcd = cfg.get("etcd")
check_keys(etcd, ETCD_KEYS, "etcd")
if not isinstance(etcd.get("allow_insecure_http"), bool):
    fail("config etcd.allow_insecure_http must be a boolean")
eps = etcd.get("endpoints")
if not isinstance(eps, list) or not (1 <= len(eps) <= 32):
    fail("config etcd.endpoints must contain 1..32 URLs")
example_config = explicit_cfg == ""
for idx, ep in enumerate(eps):
    check_origin(ep, "etcd.endpoints[%d]" % idx, allow_http=etcd["allow_insecure_http"])
    if example_config and ".invalid" not in ep:
        # Placeholder hosts are expected in the repo example; real configs are
        # checked in --installed mode.
        pass
if not etcd["allow_insecure_http"] and any(not str(ep).startswith("https://") for ep in eps):
    fail("config etcd.endpoints must be https when allow_insecure_http is false")
for key in ("ca_file", "cert_file", "key_file"):
    check_path(etcd.get(key), "etcd.%s" % key)
if "auth_user" not in etcd or "auth_password_file" not in etcd:
    fail("config etcd auth fields missing")
au = etcd["auth_user"]
ap = etcd["auth_password_file"]
if (au is None) != (ap is None):
    fail("config etcd.auth_user and auth_password_file must both be set or both null")
if au is not None:
    if not isinstance(au, str) or not (1 <= len(au) <= 128) or not re.fullmatch(r"[A-Za-z0-9._@-]+", au):
        fail("config etcd.auth_user contains unsafe characters or length")
    check_path(ap, "etcd.auth_password_file")
if not is_int(etcd.get("request_timeout_ms")):
    fail("config etcd.request_timeout_ms must be a non-negative integer")
request_timeout_ms = etcd["request_timeout_ms"]

kp = cfg.get("key_prefix")
if not isinstance(kp, str) or not (2 <= len(kp) <= 256) or not kp.startswith("/"):
    fail("config key_prefix must be an absolute path of 2..256 bytes")
if kp.endswith("/") or "//" in kp:
    fail("config key_prefix must not have empty/trailing components")
for part in kp[1:].split("/"):
    if part in ("", ".", "..") or not re.fullmatch(r"[a-z0-9._-]+", part):
        fail("config key_prefix components must be lowercase [a-z0-9._-]")

for key in ("lease_ttl_seconds", "renew_interval_ms", "fencing_timeout_seconds", "poll_interval_ms"):
    if not is_int(cfg.get(key)):
        fail("config %s must be a non-negative integer" % key)
if not isinstance(cfg.get("watchdog_notify"), bool):
    fail("config watchdog_notify must be a boolean")
if not cfg["watchdog_notify"]:
    fail("config watchdog_notify must be true for systemd Type=notify deployment")
lease_ttl = cfg["lease_ttl_seconds"]
if not (2 <= lease_ttl <= 3600):
    fail("config lease_ttl_seconds must be 2..3600")
ttl_ms = lease_ttl * 1000
renew_ms = cfg["renew_interval_ms"]
if not (1 <= renew_ms <= 60000) or renew_ms >= ttl_ms // 2:
    fail("config renew_interval_ms must be 1..60000 and < lease_ttl_seconds*1000/2")
if not (50 <= request_timeout_ms <= 60000) or request_timeout_ms > ttl_ms // 2:
    fail("config etcd.request_timeout_ms must be 50..60000 and <= lease_ttl_ms/2")
if not (1 <= cfg["poll_interval_ms"] <= 60000) or cfg["poll_interval_ms"] > ttl_ms:
    fail("config poll_interval_ms must be 1..60000 and <= lease_ttl_ms")
fence_timeout = cfg["fencing_timeout_seconds"]
if not (1 <= fence_timeout <= 600):
    fail("config fencing_timeout_seconds must be 1..600")

fc = cfg.get("fencing_command")
if fc is None:
    fail("config fencing_command must be set for production HA (null is lab-only)")
if not isinstance(fc, list) or not (1 <= len(fc) <= 128):
    fail("config fencing_command must be an argv array of 1..128 strings")
for idx, item in enumerate(fc):
    if not isinstance(item, str) or not item or len(item) > 4096 or "\x00" in item:
        fail("config fencing_command[%d] must be a non-empty string without NUL" % idx)
check_path(fc[0], "fencing_command[0]")
if fence_timeout * 1000 >= lease_ttl * 1000:
    fail("config fencing_timeout_seconds must be smaller than lease_ttl_seconds")
if watchdog_sec * 1000 <= max(2 * len(eps) * request_timeout_ms, fence_timeout * 2000):
    fail("config WatchdogSec is too small for endpoint/timeout/fencing budget")

aux = cfg.get("aux")
check_keys(aux, AUX_KEYS, "aux")
aux_host, aux_port = check_origin(aux.get("url"), "aux.url")
for key in ("ca_file", "cert_file", "key_file"):
    check_path(aux.get(key), "aux.%s" % key)
inc = aux.get("incarnation")
if not isinstance(inc, str) or not (1 <= len(inc) <= 64) or inc in (".", "..") or not re.fullmatch(r"[A-Za-z0-9._-]+", inc):
    fail("config aux.incarnation contains unsafe characters or length")

check_path(cfg.get("lease_state_file"), "lease_state_file")
lease_parent = os.path.dirname(cfg["lease_state_file"].rstrip("/"))
if lease_parent not in allowed_rw:
    fail("config lease_state_file parent must be in unit ReadWritePaths (%s)" % ", ".join(sorted(allowed_rw)))
if lease_parent != state_dir:
    fail("config lease_state_file parent must be unit StateDirectory %s" % state_dir)

# --- GUC example validation -------------------------------------------------
guc_text = read_text(guc_path, "GUC file")
if "PRIVATE KEY" in guc_text:
    fail("GUC example must not contain private key material")
if "\r" in guc_text:
    fail("GUC example contains CR/CRLF line endings")
guc = {}
for raw in guc_text.splitlines():
    line = raw.strip()
    if not line or line.startswith("#"):
        continue
    m = re.fullmatch(r"([a-z_][a-z0-9_.]*)\s*=\s*(.*?)\s*", line)
    if not m:
        fail("GUC example has malformed active line: %s" % line[:80])
    key, value = m.group(1), m.group(2)
    if key in guc:
        fail("GUC example has duplicate setting: %s" % key)
    guc[key] = value

required_guc = {
    "pgrust.instance_aux",
    "pgrust.instance_aux_listen",
    "pgrust.instance_aux_cert_file",
    "pgrust.instance_aux_key_file",
    "pgrust.instance_aux_ca_file",
    "pgrust.instance_aux_admin_identities",
    "pgrust.instance_aux_cluster",
    "pgrust.instance_aux_instance",
    "pgrust.instance_aux_incarnation",
    "pgrust.ha_lease_file",
    "pgrust.ha_lease_safety_margin_ms",
}
missing_guc = sorted(required_guc - set(guc))
if missing_guc:
    fail("GUC example missing setting(s): %s" % ", ".join(missing_guc))
if guc["pgrust.instance_aux"] not in ("on", "'on'", "true"):
    fail("GUC example must set pgrust.instance_aux = on")


def unquote(value):
    if len(value) >= 2 and value[0] == "'" and value[-1] == "'":
        return value[1:-1]
    return value


listen = unquote(guc["pgrust.instance_aux_listen"])
if listen != "%s:%d" % (aux_host, aux_port):
    fail("GUC pgrust.instance_aux_listen must match config aux.url host:port (%s:%d)" % (aux_host, aux_port))
if unquote(guc["pgrust.instance_aux_cluster"]) != cfg["cluster_id"]:
    fail("GUC pgrust.instance_aux_cluster must match config cluster_id")
if unquote(guc["pgrust.instance_aux_instance"]) != cfg["node_id"]:
    fail("GUC pgrust.instance_aux_instance must match config node_id")
if unquote(guc["pgrust.instance_aux_incarnation"]) != inc:
    fail("GUC pgrust.instance_aux_incarnation must match config aux.incarnation")
if unquote(guc["pgrust.ha_lease_file"]) != cfg["lease_state_file"]:
    fail("GUC pgrust.ha_lease_file must match config lease_state_file")
for key in ("pgrust.instance_aux_cert_file", "pgrust.instance_aux_key_file", "pgrust.instance_aux_ca_file"):
    if not unquote(guc[key]).startswith("/"):
        fail("GUC %s must be an absolute path" % key)
admin_ids = unquote(guc["pgrust.instance_aux_admin_identities"])
if not admin_ids.strip():
    fail("GUC pgrust.instance_aux_admin_identities must not be empty")
margin = unquote(guc["pgrust.ha_lease_safety_margin_ms"])
if not re.fullmatch(r"[0-9]+", margin) or not (0 <= int(margin) <= 60000):
    fail("GUC pgrust.ha_lease_safety_margin_ms must be 0..60000")
if int(margin) >= ttl_ms:
    fail("GUC pgrust.ha_lease_safety_margin_ms must be smaller than lease TTL")
for needle in ("include_if_exists", "0600", "postgres"):
    if needle not in guc_text:
        fail("GUC example must document %s" % needle)

# Documented repo-relative paths in unit Documentation= must exist.
for doc in docs:
    if not isinstance(doc, str) or not doc.startswith("file:/opt/pgrust/"):
        continue
    rel = doc[len("file:/opt/pgrust/"):]
    candidate = os.path.join(repo_root, rel)
    if not os.path.isfile(candidate):
        fail("unit Documentation path missing from repo: %s" % rel)
for needed in (
    "docs/runbooks/ha-production-deployment.md",
    "deploy/ha/README.md",
):
    if not os.path.isfile(os.path.join(repo_root, needed)):
        fail("missing documentation file: %s" % needed)

print("check_ha_units: static unit/config/GUC validation OK")
PY
}

validate_installed() {
    python3 - "$UNIT" "$ROOT" "$EXPECTED_OWNER" <<'PY'
import json
import os
import pwd
import re
import stat
import sys

unit_repo, root, expected_owner = sys.argv[1:4]
if not unit_repo:
    sys.stderr.write("check_ha_units: FAIL: missing unit path\n")
    sys.exit(1)


def fail(msg):
    sys.stderr.write("check_ha_units: FAIL: %s\n" % msg)
    sys.exit(1)


def mapped(path):
    if root == "/":
        return path
    if not path.startswith("/"):
        fail("installed path is not absolute: %s" % path)
    return root + path


def owner_name(st):
    try:
        return pwd.getpwuid(st.st_uid).pw_name
    except KeyError:
        return str(st.st_uid)


def lstat_regular(path, label, mode_exact=None, allow_owner=(), no_world=True,
                  allow_other_read=False, allow_other_exec=False,
                  no_group_write=True, executable=False):
    try:
        st = os.lstat(path)
    except OSError as exc:
        fail("%s: cannot stat %s: %s" % (label, path, exc))
    if stat.S_ISLNK(st.st_mode):
        fail("%s must not be a symlink: %s" % (label, path))
    if not stat.S_ISREG(st.st_mode):
        fail("%s must be a regular file: %s" % (label, path))
    mode = stat.S_IMODE(st.st_mode)
    if mode_exact is not None and mode != mode_exact:
        fail("%s must have mode %04o (found %04o): %s" % (label, mode_exact, mode, path))
    if no_world and (mode & 0o007):
        fail("%s must not be accessible by other users (mode %04o): %s" % (label, mode, path))
    if not no_world:
        if mode & 0o002:
            fail("%s must not be writable by other users (mode %04o): %s" % (label, mode, path))
        if (mode & 0o004) and not allow_other_read:
            fail("%s must not be readable by other users (mode %04o): %s" % (label, mode, path))
        if (mode & 0o001) and not allow_other_exec:
            fail("%s must not be executable by other users (mode %04o): %s" % (label, mode, path))
    if no_group_write and (mode & 0o020):
        fail("%s must not be group-writable (mode %04o): %s" % (label, mode, path))
    if executable and not (mode & 0o111):
        fail("%s must be executable (mode %04o): %s" % (label, mode, path))
    if mode & 0o6000:
        fail("%s must not be setuid/setgid (mode %04o): %s" % (label, mode, path))
    owner = owner_name(st)
    if allow_owner and owner not in allow_owner:
        fail("%s must be owned by %s (found %s): %s" % (label, "/".join(allow_owner), owner, path))
    return st, mode, owner


root_st = None
try:
    root_st = os.lstat(root)
except OSError as exc:
    fail("root %s: cannot stat: %s" % (root, exc))
if stat.S_ISLNK(root_st.st_mode) or not stat.S_ISDIR(root_st.st_mode):
    fail("root must be a non-symlink directory: %s" % root)

unit_path = mapped("/etc/systemd/system/pgrust-ha.service")
lstat_regular(unit_path, "installed unit", allow_owner=("root", expected_owner), no_world=False, allow_other_read=True)
with open(unit_path, "r", encoding="utf-8") as handle:
    unit_text = handle.read()
if "ExecStart=/opt/pgrust/bin/pgrust-ha run --config /etc/pgrust/ha-supervisor.json" not in unit_text:
    fail("installed unit has unexpected ExecStart")
if "WatchdogSec=45s" not in unit_text or "Type=notify" not in unit_text:
    fail("installed unit missing Type=notify/WatchdogSec=45s")
if "ProtectSystem=strict" not in unit_text or "NoNewPrivileges=true" not in unit_text:
    fail("installed unit missing hardening directives")

cfg_path = mapped("/etc/pgrust/ha-supervisor.json")
_, cfg_mode, cfg_owner = lstat_regular(
    cfg_path, "installed supervisor config", mode_exact=0o600, allow_owner=(expected_owner,)
)
try:
    with open(cfg_path, "r", encoding="utf-8") as handle:
        cfg = json.load(handle)
except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
    fail("installed supervisor config is not readable valid JSON: %s" % exc)

if cfg.get("schema") != "pgrust-ha-supervisor-config-v1":
    fail("installed config schema mismatch")
if not cfg.get("watchdog_notify"):
    fail("installed config watchdog_notify must be true")
etcd = cfg.get("etcd", {})
aux = cfg.get("aux", {})
for idx, ep in enumerate(etcd.get("endpoints", [])):
    if ".invalid" in str(ep) or not str(ep).startswith("https://"):
        fail("installed config etcd.endpoints[%d] must be a real https endpoint (replace .invalid placeholder)" % idx)
if not etcd.get("endpoints"):
    fail("installed config etcd.endpoints must not be empty")
lease_file = cfg.get("lease_state_file")
if not isinstance(lease_file, str) or not lease_file.startswith("/"):
    fail("installed config lease_state_file must be absolute")
if os.path.dirname(lease_file.rstrip("/")) != "/var/lib/pgrust-ha":
    fail("installed config lease_state_file must be under /var/lib/pgrust-ha")

state_dir = mapped("/var/lib/pgrust-ha")
try:
    st = os.lstat(state_dir)
except OSError as exc:
    fail("lease state directory missing: %s (%s)" % (state_dir, exc))
if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
    fail("lease state directory must be a non-symlink directory: %s" % state_dir)
mode = stat.S_IMODE(st.st_mode)
if mode != 0o700:
    fail("lease state directory must have mode 0700 (found %04o): %s" % (mode, state_dir))
if owner_name(st) != expected_owner:
    fail("lease state directory must be owned by %s (found %s)" % (expected_owner, owner_name(st)))

lease_path = mapped(lease_file)
if os.path.lexists(lease_path):
    lst, lmode, lowner = lstat_regular(
        lease_path, "lease state file", mode_exact=0o600, allow_owner=(expected_owner,)
    )
    if lst.st_size <= 0 or lst.st_size > 64 * 1024:
        fail("lease state file has invalid size: %s" % lease_path)
    try:
        with open(lease_path, "r", encoding="utf-8") as handle:
            text = handle.read()
    except (OSError, UnicodeDecodeError) as exc:
        fail("lease state file is not readable UTF-8: %s" % exc)
    fields = {}
    for line in text.rstrip("\n").split("\n"):
        if not line or "=" not in line:
            fail("lease state file has malformed line")
        k, v = line.split("=", 1)
        if k in fields:
            fail("lease state file has duplicate field %s" % k)
        fields[k] = v
    required = {
        "schema", "term", "epoch", "role", "leader", "renew_seq",
        "lease_ttl_ms", "lease_remaining_ms", "updated_unix_ms",
    }
    if set(fields) != required:
        fail("lease state file fields do not match pgrust-ha-lease-v1")
    if fields["schema"] != "pgrust-ha-lease-v1":
        fail("lease state file schema mismatch")
    if fields["role"] not in ("primary", "standby"):
        fail("lease state file role invalid")
else:
    # Absent is valid before first supervisor start (supervisor writes
    # standby state atomically at startup).
    pass

auth_file = etcd.get("auth_password_file")
if auth_file is not None:
    ap = mapped(auth_file)
    ast, amode, aowner = lstat_regular(
        ap, "etcd auth password file", mode_exact=0o600, allow_owner=(expected_owner,)
    )
    if ast.st_size <= 0 or ast.st_size > 64 * 1024:
        fail("etcd auth password file has invalid size")

for section, label in ((etcd, "etcd"), (aux, "aux")):
    for key in ("ca_file", "cert_file", "key_file"):
        val = section.get(key)
        if not isinstance(val, str) or not val.startswith("/"):
            fail("installed config %s.%s must be an absolute path" % (label, key))
        p = mapped(val)
        if key == "key_file":
            lstat_regular(p, "%s %s" % (label, key), allow_owner=("root", expected_owner))
        else:
            lstat_regular(p, "%s %s" % (label, key), allow_owner=("root", expected_owner), no_world=False, allow_other_read=True, no_group_write=True)

fc = cfg.get("fencing_command")
if not isinstance(fc, list) or not fc or not isinstance(fc[0], str) or not fc[0].startswith("/"):
    fail("installed config fencing_command must be a non-empty absolute argv")
fence_path = mapped(fc[0])
lstat_regular(
    fence_path,
    "fencing executable",
    allow_owner=("root", expected_owner),
    no_world=False,
    allow_other_read=True,
    allow_other_exec=True,
    executable=True,
)
if stat.S_IMODE(os.lstat(fence_path).st_mode) & 0o022:
    fail("fencing executable must not be group/world writable: %s" % fence_path)

guc_path = mapped("/etc/pgrust/postgresql.ha.conf")
if os.path.lexists(guc_path):
    lstat_regular(guc_path, "installed GUC file", allow_owner=("root", expected_owner), no_world=False, allow_other_read=True)
    with open(guc_path, "r", encoding="utf-8") as handle:
        guc_text = handle.read()
    for needle in ("pgrust.instance_aux = on", "pgrust.ha_lease_file = '%s'" % lease_file):
        if needle not in guc_text:
            fail("installed GUC file missing expected setting: %s" % needle)
print("check_ha_units: installed state validation OK")
PY
}

install_artifacts() {
    validate_static
    local root_prefix=""
    if [ "$ROOT" != "/" ]; then
        root_prefix=$ROOT
    fi
    local dst_unit="${root_prefix}/etc/systemd/system/pgrust-ha.service"
    local dst_cfg_ex="${root_prefix}/etc/pgrust/ha-supervisor.json.example"
    local dst_guc_ex="${root_prefix}/etc/pgrust/postgresql.ha.conf.example"
    local dst_readme="${root_prefix}/opt/pgrust/docs/ha/README.md"
    local dst_runbook="${root_prefix}/opt/pgrust/docs/runbooks/ha-production-deployment.md"

    if [ "$APPLY" -eq 1 ] && [ "$ROOT" = "/" ] && [ "$(id -u)" -ne 0 ]; then
        die "--install --apply with --root / requires root"
    fi

    if [ "$APPLY" -ne 1 ]; then
        printf '[dry-run] %s\n' "install -d -m 0755 ${root_prefix}/etc/systemd/system ${root_prefix}/etc/pgrust ${root_prefix}/opt/pgrust/docs/ha ${root_prefix}/opt/pgrust/docs/runbooks"
        printf '[dry-run] %s\n' "install -m 0644 ${UNIT} ${dst_unit}"
        printf '[dry-run] %s\n' "install -m 0600 ${CONFIG_EX} ${dst_cfg_ex}"
        printf '[dry-run] %s\n' "install -m 0644 ${GUC_EX} ${dst_guc_ex}"
        printf '[dry-run] %s\n' "install -m 0644 ${REPO_ROOT}/deploy/ha/README.md ${dst_readme}"
        printf '[dry-run] %s\n' "install -m 0644 ${REPO_ROOT}/docs/runbooks/ha-production-deployment.md ${dst_runbook}"
        printf '%s: dry-run only; re-run with --apply to install under %s\n' "$PROG" "$ROOT"
        return 0
    fi
    # shellcheck disable=SC2086
    install -d -m 0755 \
        "${root_prefix}/etc/systemd/system" \
        "${root_prefix}/etc/pgrust" \
        "${root_prefix}/opt/pgrust/docs/ha" \
        "${root_prefix}/opt/pgrust/docs/runbooks"
    install -m 0644 "$UNIT" "$dst_unit"
    install -m 0600 "$CONFIG_EX" "$dst_cfg_ex"
    install -m 0644 "$GUC_EX" "$dst_guc_ex"
    install -m 0644 "$REPO_ROOT/deploy/ha/README.md" "$dst_readme"
    install -m 0644 "$REPO_ROOT/docs/runbooks/ha-production-deployment.md" "$dst_runbook"
    printf '%s: installed unit and examples under %s (active config files were NOT created/overwritten)\n' "$PROG" "$ROOT"
    printf 'Next steps:\n'
    printf '  1. install -m 0600 -o postgres -g postgres %s /etc/pgrust/ha-supervisor.json\n' "$dst_cfg_ex"
    printf '     then edit placeholders and run: pgrust-ha check --config /etc/pgrust/ha-supervisor.json\n'
    printf '  2. install -m 0640 -o root -g postgres %s /etc/pgrust/postgresql.ha.conf\n' "$dst_guc_ex"
    printf '     then add: include_if_exists = '\''/etc/pgrust/postgresql.ha.conf'\'' to postgresql.conf\n'
    printf '  3. systemctl daemon-reload && systemctl enable --now pgrust-ha\n'
    printf '  4. %s --installed\n' "$PROG"
}

case "$MODE" in
    check) validate_static ;;
    installed) validate_installed ;;
    install) install_artifacts ;;
    *) die_usage "unknown mode: $MODE" ;;
esac
