#!/usr/bin/env python3
"""pgrust instance aux bridge: Prometheus textfile exporter for /v1/status.

pgrust's optional instance_aux process (`pgrust.instance_aux=on`) exposes a
mutually authenticated TLS HTTP JSON status endpoint; it is not a Prometheus
exporter. This bridge performs a read-only GET of /v1/status (no mutating
routes), parses the JSON schema `pgrust.instance_aux.status/v1`, and writes a
Prometheus textfile atomically for the node_exporter textfile collector.

Alert-contract metrics (deploy/monitoring/alerts.yml):
  pgrust_instance_aux_ready          probes.ready.ok (1/0)
  pgrust_instance_aux_fenced         fenced (1/0)
  pgrust_instance_aux_crash_restart  crash_restart (1/0)
  pgrust_instance_aux_up             1 when fetch+parse succeeded, else 0

Diagnostic gauges are also emitted from the status JSON (see README.md).
On a connection/TLS/HTTP/parse failure the bridge overwrites its output with
pgrust_instance_aux_up 0, pgrust_instance_aux_ready 0 (so the ready alert
fires), the last successful scrape timestamp from --state-file if known, and
exits non-zero in --once mode; it never crashes or logs response bodies,
certificate/key contents, or secrets. Output is written atomically (temp file
in the target directory + os.replace).

Only Python 3 standard library is used. See deploy/monitoring/README.md and
docs/runbooks/observability.md.
"""

import argparse
import json
import os
import signal
import ssl
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

VERSION = "1.0"
STATE_VERSION = 1
DEFAULT_URL = "https://127.0.0.1:9432/v1/status"
DEFAULT_OUTPUT = "/var/lib/node_exporter/textfile_collector/pgrust_aux_bridge.prom"
DEFAULT_TIMEOUT = 5.0
DEFAULT_INTERVAL = 15.0
MAX_BODY_BYTES = 1024 * 1024


class BridgeError(Exception):
    """Expected scrape failure; stage is a short non-secret diagnostic."""

    def __init__(self, stage, detail=None):
        Exception.__init__(self, stage)
        self.stage = stage
        self.detail = detail


def positive_float(value):
    try:
        number = float(value)
    except ValueError:
        raise argparse.ArgumentTypeError("must be a number")
    if number <= 0:
        raise argparse.ArgumentTypeError("must be > 0")
    return number


def build_parser():
    parser = argparse.ArgumentParser(
        prog=os.path.basename(sys.argv[0]),
        description=(
            "Scrape pgrust instance_aux GET /v1/status over mTLS and write "
            "pgrust_instance_aux_* metrics to a Prometheus textfile atomically."
        ),
        epilog=(
            "Requires pgrust.instance_aux=on with a trusted client certificate "
            "(pgrust.instance_aux_ca_file); there is no plaintext HTTP mode. "
            "Use --input-fixture for offline/fixture validation only. "
            "--insecure disables certificate verification and is for tests only."
        ),
    )
    parser.add_argument(
        "--url",
        default=os.environ.get("PGRUST_AUX_URL", DEFAULT_URL),
        help="HTTPS /v1/status URL (default: %(default)s)",
    )
    parser.add_argument(
        "--ca-file",
        default=os.environ.get("PGRUST_AUX_CA_FILE"),
        metavar="PATH",
        help="CA certificate used to verify the aux server (env PGRUST_AUX_CA_FILE)",
    )
    parser.add_argument(
        "--cert-file",
        default=os.environ.get("PGRUST_AUX_CERT_FILE"),
        metavar="PATH",
        help="Client certificate for mTLS (env PGRUST_AUX_CERT_FILE)",
    )
    parser.add_argument(
        "--key-file",
        default=os.environ.get("PGRUST_AUX_KEY_FILE"),
        metavar="PATH",
        help="Client private key for mTLS (env PGRUST_AUX_KEY_FILE)",
    )
    parser.add_argument(
        "--insecure",
        action="store_true",
        help="Disable TLS certificate verification (tests only; never in production)",
    )
    parser.add_argument(
        "--timeout",
        type=positive_float,
        default=DEFAULT_TIMEOUT,
        help="HTTPS request timeout in seconds (default: %(default)s)",
    )
    parser.add_argument(
        "--input-fixture",
        default=None,
        metavar="FILE",
        help=(
            "Read status JSON from a local file instead of HTTPS "
            "(offline/fixture validation only)"
        ),
    )
    parser.add_argument(
        "--output",
        default=os.environ.get("PGRUST_AUX_BRIDGE_OUTPUT", DEFAULT_OUTPUT),
        help="Prometheus textfile output path (default: %(default)s)",
    )
    parser.add_argument(
        "--state-file",
        default=os.environ.get("PGRUST_AUX_BRIDGE_STATE_FILE"),
        help="Optional persistent state JSON (last successful scrape timestamp)",
    )
    parser.add_argument(
        "--once",
        action="store_true",
        help="Run one scrape and exit (non-zero on failure)",
    )
    parser.add_argument(
        "--interval",
        type=positive_float,
        default=DEFAULT_INTERVAL,
        help="Seconds between cycles when --once is not given (default: 15)",
    )
    parser.add_argument(
        "--version",
        action="version",
        version="pgrust_aux_bridge %s" % VERSION,
    )
    return parser


def escape_label(value):
    return (
        str(value)
        .replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
    )


def fmt_value(value):
    if isinstance(value, bool):
        return "1" if value else "0"
    if isinstance(value, int):
        return str(value)
    number = float(value)
    if number != number or number in (float("inf"), float("-inf")):
        return "0"
    if number.is_integer() and abs(number) < 1e15:
        return str(int(number))
    return repr(number)


def add_sample(families, name, help_text, metric_type, labels, value):
    family = families.get(name)
    if family is None:
        family = {"help": help_text, "type": metric_type, "samples": []}
        families[name] = family
    family["samples"].append((dict(labels), value))


def render_prometheus(families):
    lines = []
    for name in sorted(families):
        family = families[name]
        samples = family["samples"]
        if not samples:
            continue
        lines.append("# HELP %s %s" % (name, family["help"]))
        lines.append("# TYPE %s %s" % (name, family["type"]))
        ordered = sorted(
            samples, key=lambda item: json.dumps(item[0], sort_keys=True)
        )
        for labels, value in ordered:
            if labels:
                label_text = ",".join(
                    '%s="%s"' % (key, escape_label(labels[key]))
                    for key in sorted(labels)
                )
                lines.append("%s{%s} %s" % (name, label_text, fmt_value(value)))
            else:
                lines.append("%s %s" % (name, fmt_value(value)))
    return ("\n".join(lines) + "\n") if lines else ""


def write_atomic(path, data, mode=0o644):
    path = os.path.abspath(os.path.expanduser(path))
    directory = os.path.dirname(path) or "."
    os.makedirs(directory, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".pgrust-aux-bridge.", dir=directory)
    try:
        try:
            os.fchmod(fd, mode)
        except (AttributeError, OSError):
            pass
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            fd = -1
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_path, path)
        tmp_path = None
        try:
            dir_fd = os.open(directory, os.O_RDONLY)
            try:
                os.fsync(dir_fd)
            finally:
                os.close(dir_fd)
        except OSError:
            pass
    except BaseException:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
        if tmp_path is not None:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
        raise


def _number(value):
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    if isinstance(value, float):
        if value != value or value in (float("inf"), float("-inf")):
            return None
        return value
    return None


def _bool_value(value):
    return 1 if value is True else 0


def build_ssl_context(args):
    try:
        if args.insecure:
            context = ssl.create_default_context()
            context.check_hostname = False
            context.verify_mode = ssl.CERT_NONE
        elif args.ca_file:
            context = ssl.create_default_context(cafile=args.ca_file)
        else:
            context = ssl.create_default_context()
        if args.cert_file or args.key_file:
            if not args.cert_file or not args.key_file:
                raise BridgeError("tls_config", "cert_file and key_file must be set together")
            context.load_cert_chain(certfile=args.cert_file, keyfile=args.key_file)
    except BridgeError:
        raise
    except (OSError, ssl.SSLError, ValueError) as exc:
        raise BridgeError("tls_config", exc.__class__.__name__)
    return context


def fetch_https(args):
    parsed = urllib.parse.urlparse(args.url)
    if parsed.scheme != "https" or not parsed.netloc:
        raise BridgeError("url", "url must be https://host:port/path")
    context = build_ssl_context(args)
    request = urllib.request.Request(
        args.url,
        headers={
            "Accept": "application/json",
            "User-Agent": "pgrust_aux_bridge/%s" % VERSION,
        },
        method="GET",
    )
    try:
        response = urllib.request.urlopen(
            request, timeout=args.timeout, context=context
        )
    except urllib.error.HTTPError as exc:
        raise BridgeError("http_status", str(exc.code))
    except urllib.error.URLError as exc:
        reason = exc.reason
        raise BridgeError(
            "connection",
            reason.__class__.__name__
            if isinstance(reason, BaseException)
            else "URLError",
        )
    except (ssl.SSLError, TimeoutError, OSError, ValueError) as exc:
        raise BridgeError("connection", exc.__class__.__name__)
    try:
        status = getattr(response, "status", None)
        if status is None:
            status = response.getcode()
        if status != 200:
            raise BridgeError("http_status", str(status))
        body = response.read(MAX_BODY_BYTES + 1)
    except BridgeError:
        raise
    except (ssl.SSLError, TimeoutError, OSError, ValueError) as exc:
        raise BridgeError("read", exc.__class__.__name__)
    finally:
        try:
            response.close()
        except Exception:
            pass
    if len(body) > MAX_BODY_BYTES:
        raise BridgeError("read", "payload_too_large")
    try:
        return body.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise BridgeError("decode", exc.__class__.__name__)


def read_fixture(path):
    try:
        with open(os.path.expanduser(path), "r", encoding="utf-8") as handle:
            return handle.read(MAX_BODY_BYTES + 1)
    except (OSError, ValueError) as exc:
        raise BridgeError("fixture", exc.__class__.__name__)


def parse_status(text):
    if len(text) > MAX_BODY_BYTES:
        raise BridgeError("parse", "payload_too_large")
    try:
        data = json.loads(text)
    except ValueError as exc:
        raise BridgeError("parse", exc.__class__.__name__)
    if not isinstance(data, dict):
        raise BridgeError("parse", "root_not_object")
    probes = data.get("probes")
    ready = probes.get("ready") if isinstance(probes, dict) else None
    if not isinstance(ready, dict) or not isinstance(ready.get("ok"), bool):
        raise BridgeError("parse", "missing_probes_ready_ok")
    for field in ("fenced", "crash_restart"):
        if field in data and data[field] is not None and not isinstance(data[field], bool):
            raise BridgeError("parse", "invalid_%s" % field)
    return data


def add_usage_families(families, disk, name):
    if not isinstance(disk, dict):
        return
    total = _number(disk.get("total_bytes"))
    avail = _number(disk.get("avail_bytes"))
    if total is not None:
        add_sample(
            families,
            "pgrust_instance_aux_disk_%s_total_bytes" % name,
            "instance_aux disk.%s.total_bytes from /v1/status" % name,
            "gauge",
            {},
            total,
        )
    if avail is not None:
        add_sample(
            families,
            "pgrust_instance_aux_disk_%s_avail_bytes" % name,
            "instance_aux disk.%s.avail_bytes from /v1/status" % name,
            "gauge",
            {},
            avail,
        )
    if total is not None and avail is not None:
        add_sample(
            families,
            "pgrust_instance_aux_disk_%s_used_bytes" % name,
            "instance_aux disk.%s used bytes (total_bytes - avail_bytes)" % name,
            "gauge",
            {},
            max(0, total - avail),
        )


def add_verdict_family(families, probes, key):
    verdict = probes.get(key) if isinstance(probes, dict) else None
    if isinstance(verdict, dict) and isinstance(verdict.get("ok"), bool):
        add_sample(
            families,
            "pgrust_instance_aux_probe_%s_ok" % key,
            "instance_aux probes.%s.ok from /v1/status (1 ok, 0 failed)" % key,
            "gauge",
            {},
            _bool_value(verdict["ok"]),
        )


def add_ha_lease_families(families, data):
    ext = data.get("ext")
    if not isinstance(ext, dict):
        return
    valid = ext.get("ha_lease_valid")
    if not isinstance(valid, bool):
        return
    add_sample(
        families,
        "pgrust_instance_aux_ha_lease_valid",
        "instance_aux HA lease valid from /v1/status (1 valid)",
        "gauge",
        {},
        _bool_value(valid),
    )
    for field, metric, help_text in (
        (
            "ha_lease_remaining_ms",
            "pgrust_instance_aux_ha_lease_remaining_ms",
            "instance_aux HA lease remaining until local fence deadline (min mono/wall)",
        ),
        (
            "ha_lease_wall_remaining_ms",
            "pgrust_instance_aux_ha_lease_wall_remaining_ms",
            "instance_aux HA lease remaining until wall deadline",
        ),
        (
            "ha_lease_term",
            "pgrust_instance_aux_ha_lease_term",
            "instance_aux HA lease term from /v1/status",
        ),
        (
            "ha_lease_epoch",
            "pgrust_instance_aux_ha_lease_epoch",
            "instance_aux HA lease epoch from /v1/status",
        ),
    ):
        value = _number(ext.get(field))
        if value is not None:
            add_sample(families, metric, help_text, "gauge", {}, value)
    for field, metric, label, help_text in (
        (
            "ha_lease_role",
            "pgrust_instance_aux_ha_lease_role_info",
            "role",
            "instance_aux HA lease role info from /v1/status (primary|standby|none)",
        ),
        (
            "ha_lease_block",
            "pgrust_instance_aux_ha_lease_block_info",
            "block",
            "instance_aux HA lease block reason info from /v1/status",
        ),
    ):
        value = ext.get(field)
        if isinstance(value, str) and value:
            add_sample(families, metric, help_text, "gauge", {label: value}, 1)


def build_success_families(data, now):
    families = {}
    add_sample(
        families,
        "pgrust_instance_aux_up",
        "1 when the aux /v1/status scrape and JSON parse succeeded",
        "gauge",
        {},
        1,
    )
    probes = data.get("probes") or {}
    ready_ok = isinstance(probes, dict) and isinstance(probes.get("ready"), dict) and probes["ready"].get("ok") is True
    add_sample(
        families,
        "pgrust_instance_aux_ready",
        "instance_aux probes.ready.ok from /v1/status (1 ready, 0 not ready)",
        "gauge",
        {},
        1 if ready_ok else 0,
    )
    add_sample(
        families,
        "pgrust_instance_aux_fenced",
        "instance_aux fenced flag from /v1/status (1 fenced)",
        "gauge",
        {},
        _bool_value(data.get("fenced")),
    )
    add_sample(
        families,
        "pgrust_instance_aux_crash_restart",
        "instance_aux crash_restart flag from /v1/status (1 crash restart)",
        "gauge",
        {},
        _bool_value(data.get("crash_restart")),
    )
    add_sample(
        families,
        "pgrust_instance_aux_scrape_timestamp_seconds",
        "Unix timestamp of the last aux bridge scrape attempt",
        "gauge",
        {},
        float(int(now)),
    )
    add_sample(
        families,
        "pgrust_instance_aux_last_success_timestamp_seconds",
        "Unix timestamp of the last successful aux /v1/status scrape",
        "gauge",
        {},
        float(int(now)),
    )

    for key in ("startup", "live"):
        add_verdict_family(families, probes, key)

    role = data.get("role")
    if isinstance(role, str) and role:
        add_sample(
            families,
            "pgrust_instance_aux_role_info",
            "instance_aux role label from /v1/status",
            "gauge",
            {"role": role},
            1,
        )
    server_state = data.get("server_state")
    if isinstance(server_state, str) and server_state:
        add_sample(
            families,
            "pgrust_instance_aux_server_state_info",
            "instance_aux server_state label from /v1/status",
            "gauge",
            {"server_state": server_state},
            1,
        )
    for field, metric in (
        ("epoch", "pgrust_instance_aux_epoch"),
        ("term", "pgrust_instance_aux_term"),
        ("timeline", "pgrust_instance_aux_timeline"),
        ("sample_age_ms", "pgrust_instance_aux_sample_age_ms"),
    ):
        value = _number(data.get(field))
        if value is not None:
            add_sample(
                families,
                metric,
                "instance_aux %s from /v1/status" % field,
                "gauge",
                {},
                value,
            )

    add_ha_lease_families(families, data)

    liveness = data.get("liveness")
    if isinstance(liveness, dict):
        if isinstance(liveness.get("write_wedged"), bool):
            add_sample(
                families,
                "pgrust_instance_aux_write_wedged",
                "instance_aux liveness.write_wedged from /v1/status (1 wedged)",
                "gauge",
                {},
                _bool_value(liveness["write_wedged"]),
            )
        value = _number(liveness.get("commit_age_ms"))
        if value is not None:
            add_sample(
                families,
                "pgrust_instance_aux_liveness_commit_age_ms",
                "instance_aux liveness.commit_age_ms from /v1/status",
                "gauge",
                {},
                value,
            )

    disk = data.get("disk")
    if isinstance(disk, dict):
        add_usage_families(families, disk.get("data"), "data")
        add_usage_families(families, disk.get("wal"), "wal")
        value = _number(disk.get("wal_budget_bytes"))
        if value is not None:
            add_sample(
                families,
                "pgrust_instance_aux_wal_budget_bytes",
                "instance_aux disk.wal_budget_bytes from /v1/status",
                "gauge",
                {},
                value,
            )

    lag = data.get("lag")
    if isinstance(lag, dict):
        for field, metric in (
            ("bytes", "pgrust_instance_aux_lag_bytes"),
            ("ms", "pgrust_instance_aux_lag_ms"),
        ):
            value = _number(lag.get(field))
            if value is not None:
                add_sample(
                    families,
                    metric,
                    "instance_aux lag.%s from /v1/status" % field,
                    "gauge",
                    {},
                    value,
                )

    connections = data.get("connections")
    if isinstance(connections, dict):
        for field, metric in (
            ("current", "pgrust_instance_aux_connections_current"),
            ("max", "pgrust_instance_aux_connections_max"),
        ):
            value = _number(connections.get(field))
            if value is not None:
                add_sample(
                    families,
                    metric,
                    "instance_aux connections.%s from /v1/status" % field,
                    "gauge",
                    {},
                    value,
                )

    tls = data.get("tls")
    if isinstance(tls, dict):
        for cert_name in ("aux", "server"):
            cert = tls.get(cert_name)
            if not isinstance(cert, dict):
                continue
            not_after = _number(cert.get("not_after"))
            if not_after is not None:
                add_sample(
                    families,
                    "pgrust_instance_aux_tls_not_after_timestamp_seconds",
                    "instance_aux tls.%s.not_after Unix timestamp from /v1/status" % cert_name,
                    "gauge",
                    {"cert": cert_name},
                    not_after,
                )
    return families


def build_failure_families(now, last_success):
    families = {}
    add_sample(
        families,
        "pgrust_instance_aux_up",
        "1 when the aux /v1/status scrape and JSON parse succeeded",
        "gauge",
        {},
        0,
    )
    add_sample(
        families,
        "pgrust_instance_aux_ready",
        "instance_aux probes.ready.ok from /v1/status (1 ready, 0 not ready)",
        "gauge",
        {},
        0,
    )
    add_sample(
        families,
        "pgrust_instance_aux_scrape_timestamp_seconds",
        "Unix timestamp of the last aux bridge scrape attempt",
        "gauge",
        {},
        float(int(now)),
    )
    if last_success is not None:
        add_sample(
            families,
            "pgrust_instance_aux_last_success_timestamp_seconds",
            "Unix timestamp of the last successful aux /v1/status scrape",
            "gauge",
            {},
            float(last_success),
        )
    return families


class Bridge:
    def __init__(self, args):
        self.args = args
        self.output = os.path.abspath(os.path.expanduser(args.output))
        self.state_file = (
            os.path.abspath(os.path.expanduser(args.state_file))
            if args.state_file
            else None
        )
        self.last_success = None
        self._last_warning_key = None

    def warn(self, message, key=None):
        if key is not None and key == self._last_warning_key:
            return
        if key is not None:
            self._last_warning_key = key
        sys.stderr.write("pgrust_aux_bridge: warning: %s\n" % message)

    def load_state(self):
        if not self.state_file or not os.path.exists(self.state_file):
            return
        try:
            with open(self.state_file, "r", encoding="utf-8") as handle:
                state = json.load(handle)
        except (OSError, ValueError) as exc:
            self.warn(
                "state file could not be read/parsed (%s); ignoring"
                % exc.__class__.__name__,
                key="state-load",
            )
            return
        if not isinstance(state, dict):
            self.warn("state file is not a JSON object; ignoring", key="state-shape")
            return
        value = _number(state.get("last_success_timestamp_seconds"))
        if value is not None and value > 0:
            self.last_success = value

    def save_state(self, timestamp):
        if not self.state_file:
            return
        state = {
            "version": STATE_VERSION,
            "last_success_timestamp_seconds": int(timestamp),
        }
        try:
            write_atomic(
                self.state_file,
                json.dumps(state, sort_keys=True, indent=2) + "\n",
                mode=0o600,
            )
        except Exception as exc:
            self.warn(
                "failed to write state file (%s)" % exc.__class__.__name__,
                key="state-write",
            )

    def scrape(self):
        args = self.args
        if args.input_fixture:
            text = read_fixture(args.input_fixture)
        else:
            text = fetch_https(args)
        return parse_status(text)

    def run_cycle(self):
        now = time.time()
        try:
            data = self.scrape()
        except BridgeError as exc:
            detail = " stage=%s" % exc.stage
            if exc.detail:
                detail += " error=%s" % exc.detail
            self.warn("scrape failed:%s" % detail, key="scrape:" + str(exc.stage) + ":" + str(exc.detail))
            return self._write_failure(now)
        except Exception as exc:
            self.warn(
                "scrape failed: stage=internal error=%s" % exc.__class__.__name__,
                key="scrape:internal",
            )
            return self._write_failure(now)
        families = build_success_families(data, now)
        try:
            write_atomic(self.output, render_prometheus(families), mode=0o644)
        except Exception as exc:
            self.warn(
                "failed to write output (%s)" % exc.__class__.__name__,
                key="output-write",
            )
            return 1
        self.last_success = float(int(now))
        self.save_state(now)
        self._last_warning_key = None
        return 0

    def _write_failure(self, now):
        families = build_failure_families(now, self.last_success)
        try:
            write_atomic(self.output, render_prometheus(families), mode=0o644)
        except Exception as exc:
            self.warn(
                "failed to write failure metrics (%s)" % exc.__class__.__name__,
                key="output-write-error",
            )
            return 1
        return 1


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    if bool(args.cert_file) != bool(args.key_file):
        parser.error("--cert-file and --key-file must be provided together")
    if not args.input_fixture:
        parsed = urllib.parse.urlparse(args.url)
        if parsed.scheme != "https" or not parsed.netloc:
            parser.error("--url must be an https://host:port/path URL")
    bridge = Bridge(args)
    bridge.load_state()
    if args.once:
        return bridge.run_cycle()

    stop = {"requested": False}

    def handle_signal(_signum, _frame):
        stop["requested"] = True

    signal.signal(signal.SIGINT, handle_signal)
    signal.signal(signal.SIGTERM, handle_signal)
    while not stop["requested"]:
        bridge.run_cycle()
        deadline = time.monotonic() + args.interval
        while not stop["requested"]:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            time.sleep(min(0.5, remaining))
    return 0


if __name__ == "__main__":
    sys.exit(main())
