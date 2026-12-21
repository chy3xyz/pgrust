#!/usr/bin/env python3
"""pgrust metrics watcher: Prometheus textfile exporter for non-SQL signals.

Emits pgrust_* metrics that cannot be obtained from the SQL views alone:
  * supervisor crash artifacts (crashes.jsonl) and supervisor/server/systemd
    log lines (crash, memory watchdog, governor, cancel, slow query, connection
    queue timeout events, and `pgrust: admission stats` NOTICE gauges for
    connection queue depth/active queries), with persistent per-file line
    offsets / journal cursor so restarts do not double count;
  * backup / restore-drill / PITR-drill report status and last-success time;
  * filesystem usage for PGDATA, pg_wal, log, artifact, report, and extra paths;
  * healthcheck.sh --json exit code (executed as configured);
  * TLS certificate expiry timestamps (openssl x509 -enddate).

Only Python 3 standard library plus optional openssl/journalctl are used.
Output is written atomically (temp file in the target directory + os.replace).
No passwords, connection strings, SQL text, certificate contents, or log line
bodies are written to metrics or stderr; stderr warnings name stages/paths only.

See deploy/monitoring/README.md and docs/runbooks/observability.md.
"""

import argparse
import calendar
import glob
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

VERSION = "1.0"
STATE_VERSION = 1

DEFAULT_OUTPUT = "/var/lib/node_exporter/textfile_collector/pgrust_watcher.prom"
DEFAULT_DATA_DIR = "/var/lib/pgrust"
DEFAULT_LOG_DIR = "/var/log/pgrust"
DEFAULT_HEALTHCHECK = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "healthcheck.sh"
)

CRASH_PATTERNS = (
    "was terminated by signal",
    "all server processes terminated; reinitializing",
    "shutting down due to startup process failure",
    "crash: child pid ",
)
TIER_RE = re.compile(r"memory use \d+% of limit crossed the (\d+)% tier:")
SLOW_QUERY_RE = re.compile(r"duration: [0-9]+(?:\.[0-9]+)? ms\b")
CANCEL_PATTERNS = (
    "canceling the statement holding the most memory",
    "canceling the statement furthest past its fair share",
    "canceling the largest holder",
)
TERMINATE_PATTERN = "terminating the session of pid"
QUEUE_TIMEOUT_PATTERN = "connection admission queue: timeout after "
# Exact NOTICE emitted by `psql -c 'pgrust: admission stats'` (see
# crates/backend/tcop/postgres/src/simple_query.rs: admission_stats_command).
ADMISSION_STATS_RE = re.compile(
    r"admission stats: max_active_queries active=(\d+) waiters=(\d+) "
    r"total_waits=(\d+) total_wait_ms=(\d+) \| connection_queue queued=(\d+) "
    r"total_queued=(\d+) served=(\d+) timeouts=(\d+) hangups=(\d+)"
)

REPORT_KINDS = {
    "backup": {
        "prefix": "pgrust_backup",
        "success_marker": "backup complete:",
        "patterns": ("backup*.log", "backup*.txt", "backup*.out"),
        "help": "backup_logical.sh",
    },
    "restore_drill": {
        "prefix": "pgrust_restore_drill",
        "success_marker": "RESTORE_DRILL_OK",
        "patterns": ("restore*.log", "restore*.txt", "restore*.out"),
        "help": "restore_drill.sh",
    },
    "pitr_drill": {
        "prefix": "pgrust_pitr_drill",
        "success_marker": "PITR_DRILL_OK",
        "patterns": ("pitr*.log", "pitr*.txt", "pitr*.out"),
        "help": "pitr_drill.sh",
    },
}

COUNTER_HELP = {
    "pgrust_crash_log_events_total": (
        "Crash/restart events from crashes.jsonl or supervisor/server/journal logs"
    ),
    "pgrust_memory_watchdog_tier_events_total": (
        "Memory watchdog tier crossings parsed from server logs"
    ),
    "pgrust_memory_governor_refused_total": (
        "Memory governor refusal log lines"
    ),
    "pgrust_memory_cancel_events_total": (
        "Memory watchdog/ladder cancel or session-termination log lines"
    ),
    "pgrust_slow_query_log_events_total": (
        "Slow-query duration log lines"
    ),
    "pgrust_connection_queue_timeouts_total": (
        "Connection admission queue timeout log lines"
    ),
}

ADMISSION_FIELDS = (
    "active",
    "waiters",
    "total_waits",
    "total_wait_ms",
    "queued",
    "total_queued",
    "served",
    "timeouts",
    "hangups",
)


def new_state():
    return {
        "version": STATE_VERSION,
        "files": {},
        "counters": {},
        "reports": {},
        "admission": {},
    }


def counter_key(labels):
    return json.dumps(labels, sort_keys=True, separators=(",", ":"))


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
    return "\n".join(lines) + "\n"


def write_atomic(path, data, mode=0o644):
    path = os.path.abspath(os.path.expanduser(path))
    directory = os.path.dirname(path) or "."
    os.makedirs(directory, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".pgrust-watcher.", dir=directory)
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


def ensure_parent(path):
    directory = os.path.dirname(os.path.abspath(os.path.expanduser(path))) or "."
    os.makedirs(directory, exist_ok=True)


def positive_float(value):
    try:
        number = float(value)
    except ValueError:
        raise argparse.ArgumentTypeError("must be a number")
    if number <= 0:
        raise argparse.ArgumentTypeError("must be > 0")
    return number


def tls_cert_arg(value):
    if "=" not in value:
        raise argparse.ArgumentTypeError("expected NAME=PATH")
    name, path = value.split("=", 1)
    if not name or not re.match(r"^[A-Za-z0-9_.:-]+$", name):
        raise argparse.ArgumentTypeError(
            "cert name must contain only letters, digits, _ . : -"
        )
    if not path:
        raise argparse.ArgumentTypeError("certificate path must not be empty")
    return name, path


def build_parser():
    parser = argparse.ArgumentParser(
        prog=os.path.basename(sys.argv[0]),
        description=(
            "Write pgrust crash/log/drill/healthcheck/disk/TLS metrics to a "
            "node_exporter textfile atomically."
        ),
        epilog=(
            "Initial run backfills existing crash/log/report files from the "
            "beginning of each file; persistent state prevents recounting on "
            "later runs/restarts. Use --no-healthcheck to skip running "
            "healthcheck.sh. TLS checks are configured only via --tls-cert."
        ),
    )
    parser.add_argument(
        "--output",
        default=os.environ.get("PGRUST_WATCHER_OUTPUT", DEFAULT_OUTPUT),
        help="Prometheus textfile output path (default: %(default)s)",
    )
    parser.add_argument(
        "--state-file",
        default=os.environ.get("PGRUST_WATCHER_STATE_FILE"),
        help=(
            "Persistent state JSON for log offsets/counters/reports "
            "(default: <output>.state.json)"
        ),
    )
    parser.add_argument(
        "--once",
        action="store_true",
        help="Run one collection cycle and exit (mutually exclusive with daemon loop)",
    )
    parser.add_argument(
        "--interval",
        type=positive_float,
        default=30.0,
        help="Seconds between cycles when --once is not given (default: 30)",
    )
    parser.add_argument(
        "--data-dir",
        default=os.environ.get("PGDATA", DEFAULT_DATA_DIR),
        help="PGDATA used for disk-usage metrics (default: %(default)s)",
    )
    parser.add_argument(
        "--log-dir",
        default=os.environ.get("PGRUST_LOG_DIR", DEFAULT_LOG_DIR),
        help="Supervisor/server log directory scanned for *.log (default: %(default)s)",
    )
    parser.add_argument(
        "--artifact-dir",
        default=os.environ.get("PGRUST_ARTIFACT_DIR"),
        help="Crash artifact directory containing crashes.jsonl (default: <log-dir>/crash)",
    )
    parser.add_argument(
        "--disk-path",
        action="append",
        default=[],
        metavar="PATH",
        help=(
            "Additional path for pgrust_disk_* metrics (repeatable). By default "
            "data-dir, data-dir/pg_wal, log-dir, artifact-dir, and report-dir are included."
        ),
    )
    parser.add_argument(
        "--report-dir",
        default=os.environ.get("PGRUST_WATCHER_REPORT_DIR"),
        help=(
            "Directory scanned for newest backup*.log, restore*.log, pitr*.log "
            "reports (default: disabled)"
        ),
    )
    parser.add_argument(
        "--backup-report",
        default=None,
        metavar="FILE",
        help="Explicit backup_logical.sh report file (overrides --report-dir for backup)",
    )
    parser.add_argument(
        "--restore-drill-report",
        "--restore-report",
        dest="restore_drill_report",
        default=None,
        metavar="FILE",
        help="Explicit restore_drill.sh report file (overrides --report-dir)",
    )
    parser.add_argument(
        "--pitr-drill-report",
        "--pitr-report",
        dest="pitr_drill_report",
        default=None,
        metavar="FILE",
        help="Explicit pitr_drill.sh report file (overrides --report-dir)",
    )
    parser.add_argument(
        "--healthcheck-script",
        default=os.environ.get("PGRUST_HEALTHCHECK_SCRIPT", DEFAULT_HEALTHCHECK),
        metavar="FILE",
        help="healthcheck.sh path (default: beside this script)",
    )
    parser.add_argument(
        "--healthcheck-arg",
        action="append",
        default=[],
        metavar="ARG",
        help=(
            "Extra argument passed to healthcheck.sh (repeatable; --json is "
            "added automatically), e.g. --healthcheck-arg=--data-dir=/var/lib/pgrust"
        ),
    )
    parser.add_argument(
        "--healthcheck-timeout",
        type=positive_float,
        default=30.0,
        help="Timeout in seconds for healthcheck.sh (default: 30)",
    )
    parser.add_argument(
        "--no-healthcheck",
        action="store_true",
        help="Do not run healthcheck.sh and do not emit pgrust_healthcheck_exit_code",
    )
    parser.add_argument(
        "--tls-cert",
        action="append",
        type=tls_cert_arg,
        default=[],
        metavar="NAME=PATH",
        help=(
            "Check certificate expiry and emit "
            "pgrust_tls_cert_expiry_timestamp_seconds{cert=NAME} (repeatable; "
            "e.g. server=/etc/pgrust/tls/server.crt, aux=/etc/pgrust/tls/aux.crt)"
        ),
    )
    parser.add_argument(
        "--journal-unit",
        action="append",
        default=[],
        metavar="UNIT",
        help=(
            "Also parse journalctl output for systemd unit UNIT using a "
            "persistent cursor file (repeatable; e.g. --journal-unit pgrust)"
        ),
    )
    parser.add_argument(
        "--version",
        action="version",
        version="pgrust_metrics_watcher %s" % VERSION,
    )
    return parser


class Watcher:
    def __init__(self, args):
        self.args = args
        self.output = os.path.abspath(os.path.expanduser(args.output))
        state_file = args.state_file or (self.output + ".state.json")
        self.state_file = os.path.abspath(os.path.expanduser(state_file))
        self.data_dir = args.data_dir
        self.log_dir = args.log_dir
        self.artifact_dir = args.artifact_dir or os.path.join(
            self.log_dir, "crash"
        )
        self.report_dir = args.report_dir
        self.state = new_state()
        self._warned = set()
        self._pending_warnings = []
        self.explicit_reports = {
            "backup": args.backup_report,
            "restore_drill": args.restore_drill_report,
            "pitr_drill": args.pitr_drill_report,
        }
        self.journal_cursors = {}
        for unit in args.journal_unit:
            safe = re.sub(r"[^A-Za-z0-9_.-]+", "_", unit)
            self.journal_cursors[unit] = self.state_file + ".journal-" + safe + ".cursor"

    # -- warnings / state -------------------------------------------------

    def warn(self, message, key=None):
        if key is not None:
            if key in self._warned:
                return
            self._warned.add(key)
        self._pending_warnings.append(message)

    def flush_warnings(self):
        for message in self._pending_warnings:
            sys.stderr.write(
                "pgrust_metrics_watcher: warning: %s\n" % message
            )
        self._pending_warnings = []

    def load_state(self):
        if not os.path.exists(self.state_file):
            return new_state()
        try:
            with open(self.state_file, "r", encoding="utf-8") as handle:
                state = json.load(handle)
        except (OSError, ValueError) as exc:
            self.warn(
                "state file %s could not be read/parsed (%s); starting with empty state"
                % (self.state_file, exc.__class__.__name__),
                key="state-load",
            )
            return new_state()
        if not isinstance(state, dict):
            self.warn(
                "state file %s is not a JSON object; starting with empty state"
                % self.state_file,
                key="state-shape",
            )
            return new_state()
        state.setdefault("version", STATE_VERSION)
        state.setdefault("admission", {})
        for key in ("files", "counters", "reports", "admission"):
            if not isinstance(state.get(key), dict):
                self.warn(
                    "state file %s has invalid %s; resetting that section"
                    % (self.state_file, key),
                    key="state-section-" + key,
                )
                state[key] = {}
        return state

    # -- counters ---------------------------------------------------------

    def add_counter(self, metric, labels, amount=1):
        bucket = self.state["counters"].setdefault(metric, {})
        if not isinstance(bucket, dict):
            bucket = {}
            self.state["counters"][metric] = bucket
        key = counter_key(labels)
        try:
            current = int(bucket.get(key, 0))
        except (TypeError, ValueError):
            current = 0
        bucket[key] = current + int(amount)

    def add_counter_families(self, families):
        for metric, bucket in self.state["counters"].items():
            if not isinstance(bucket, dict):
                continue
            help_text = COUNTER_HELP.get(metric, "pgrust watcher counter")
            for key_json, value in bucket.items():
                try:
                    labels = json.loads(key_json)
                    number = int(value)
                except (TypeError, ValueError):
                    continue
                if not isinstance(labels, dict):
                    continue
                add_sample(families, metric, help_text, "counter", labels, number)

    # -- log/artifact scanning -------------------------------------------

    def process_log_line(self, line, source):
        if not line:
            return
        if any(pattern in line for pattern in CRASH_PATTERNS):
            self.add_counter(
                "pgrust_crash_log_events_total", {"source": source}
            )
        match = TIER_RE.search(line)
        if match:
            self.add_counter(
                "pgrust_memory_watchdog_tier_events_total",
                {"tier": match.group(1), "source": source},
            )
        if "memory governor refused" in line:
            self.add_counter(
                "pgrust_memory_governor_refused_total", {"source": source}
            )
        if any(pattern in line for pattern in CANCEL_PATTERNS):
            self.add_counter(
                "pgrust_memory_cancel_events_total",
                {"kind": "cancel", "source": source},
            )
        if TERMINATE_PATTERN in line:
            self.add_counter(
                "pgrust_memory_cancel_events_total",
                {"kind": "session_terminate", "source": source},
            )
        if SLOW_QUERY_RE.search(line):
            self.add_counter(
                "pgrust_slow_query_log_events_total", {"source": source}
            )
        if QUEUE_TIMEOUT_PATTERN in line:
            self.add_counter(
                "pgrust_connection_queue_timeouts_total", {"source": source}
            )
        admission = ADMISSION_STATS_RE.search(line)
        if admission:
            record = {
                field: int(value)
                for field, value in zip(ADMISSION_FIELDS, admission.groups())
            }
            record["observed_at"] = int(time.time())
            record["source"] = source
            self.state["admission"] = record

    def process_crash_jsonl_line(self, line, source):
        stripped = line.strip()
        if not stripped:
            return
        try:
            record = json.loads(stripped)
        except ValueError:
            self.warn(
                "ignoring malformed JSON line in crashes.jsonl",
                key="crashes-jsonl-parse",
            )
            return
        if not isinstance(record, dict):
            self.warn(
                "ignoring non-object JSON line in crashes.jsonl",
                key="crashes-jsonl-shape",
            )
            return
        self.add_counter("pgrust_crash_log_events_total", {"source": source})

    def scan_file(self, path, source, handler):
        path = os.path.abspath(os.path.expanduser(path))
        try:
            st = os.stat(path)
        except FileNotFoundError:
            return
        except OSError as exc:
            self.warn(
                "cannot stat %s (%s)" % (path, exc.__class__.__name__),
                key="stat:" + path,
            )
            return
        if not stat.S_ISREG(st.st_mode):
            return
        files_state = self.state["files"]
        previous = files_state.get(path)
        offset = 0
        if isinstance(previous, dict):
            try:
                prev_offset = int(previous.get("offset", 0))
            except (TypeError, ValueError):
                prev_offset = 0
            if (
                previous.get("inode") == st.st_ino
                and previous.get("dev") == st.st_dev
                and 0 <= prev_offset <= st.st_size
            ):
                offset = prev_offset
        try:
            with open(path, "rb") as handle:
                handle.seek(offset)
                while True:
                    raw = handle.readline()
                    if not raw:
                        break
                    if not raw.endswith(b"\n"):
                        # Wait for a complete line before counting/advancing.
                        break
                    text = raw.rstrip(b"\r\n").decode("utf-8", "replace")
                    handler(text, source)
                    offset += len(raw)
        except OSError as exc:
            self.warn(
                "error reading %s (%s)" % (path, exc.__class__.__name__),
                key="read:" + path,
            )
        files_state[path] = {
            "offset": offset,
            "inode": st.st_ino,
            "dev": st.st_dev,
            "size": st.st_size,
        }

    def collect_crash_artifacts(self):
        jsonl = os.path.join(self.artifact_dir, "crashes.jsonl")
        self.scan_file(jsonl, "crashes_jsonl", self.process_crash_jsonl_line)

    def discover_log_files(self):
        result = []
        if not self.log_dir or not os.path.isdir(self.log_dir):
            return result
        try:
            names = sorted(os.listdir(self.log_dir))
        except OSError:
            self.warn(
                "cannot list log directory %s" % self.log_dir, key="logdir"
            )
            return result
        seen_inodes = set()
        for name in names:
            if not name.endswith(".log"):
                continue
            path = os.path.join(self.log_dir, name)
            try:
                st = os.stat(path)
            except OSError:
                continue
            if not stat.S_ISREG(st.st_mode):
                continue
            inode_key = (st.st_dev, st.st_ino)
            if inode_key in seen_inodes:
                if name == "current.log":
                    self.scan_file(
                        os.path.realpath(path),
                        "server_log",
                        self.process_log_line,
                    )
                continue
            seen_inodes.add(inode_key)
            real_path = os.path.realpath(path)
            source = (
                "supervisor_log"
                if os.path.basename(real_path) == "supervisor.log"
                else "server_log"
            )
            result.append((real_path, source))
        return result

    def collect_log_files(self):
        for path, source in self.discover_log_files():
            self.scan_file(path, source, self.process_log_line)

    def collect_journal(self):
        if not self.args.journal_unit:
            return
        journalctl = shutil.which("journalctl")
        if not journalctl:
            self.warn(
                "journalctl not found; --journal-unit ignored",
                key="journal-missing",
            )
            return
        for unit in self.args.journal_unit:
            cursor_file = self.journal_cursors[unit]
            try:
                ensure_parent(cursor_file)
            except OSError:
                self.warn(
                    "cannot create journal cursor directory for unit %s" % unit,
                    key="journal-cursor-dir:" + unit,
                )
                continue
            command = [
                journalctl,
                "-u",
                unit,
                "--no-pager",
                "--quiet",
                "-o",
                "cat",
                "--cursor-file",
                cursor_file,
            ]
            try:
                proc = subprocess.run(
                    command,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    timeout=15,
                    check=False,
                )
            except (OSError, subprocess.TimeoutExpired) as exc:
                self.warn(
                    "journalctl failed for unit %s (%s)"
                    % (unit, exc.__class__.__name__),
                    key="journal-run:" + unit,
                )
                continue
            if proc.returncode != 0:
                self.warn(
                    "journalctl exited %d for unit %s"
                    % (proc.returncode, unit),
                    key="journal-rc:" + unit,
                )
                continue
            text = proc.stdout.decode("utf-8", "replace")
            for line in text.splitlines():
                self.process_log_line(line, "journal")

    # -- reports ----------------------------------------------------------

    def resolve_report_path(self, kind):
        explicit = self.explicit_reports.get(kind)
        if explicit:
            path = os.path.abspath(os.path.expanduser(explicit))
            return path if os.path.isfile(path) else None
        if not self.report_dir:
            return None
        directory = os.path.abspath(os.path.expanduser(self.report_dir))
        if not os.path.isdir(directory):
            self.warn(
                "report directory %s does not exist" % directory,
                key="report-dir",
            )
            return None
        candidates = []
        for pattern in REPORT_KINDS[kind]["patterns"]:
            for candidate in glob.glob(os.path.join(directory, pattern)):
                try:
                    st = os.stat(candidate)
                except OSError:
                    continue
                if not stat.S_ISREG(st.st_mode):
                    continue
                candidates.append((st.st_mtime_ns, candidate))
        if not candidates:
            return None
        candidates.sort()
        return candidates[-1][1]

    def parse_report(self, kind, path):
        try:
            st = os.stat(path)
            with open(path, "rb") as handle:
                if st.st_size > 2 * 1024 * 1024:
                    handle.seek(-2 * 1024 * 1024, os.SEEK_END)
                text = handle.read().decode("utf-8", "replace")
        except OSError as exc:
            self.warn(
                "cannot read %s report %s (%s)"
                % (kind, path, exc.__class__.__name__),
                key="report-read:" + kind,
            )
            return None

        exit_code = None
        for match in re.finditer(
            r"(?im)^\s*exit[_ ]?code\s*[=:]\s*(-?\d+)\s*$", text
        ):
            try:
                exit_code = int(match.group(1))
            except ValueError:
                pass

        config = REPORT_KINDS[kind]
        if exit_code is None:
            if config["success_marker"] in text:
                exit_code = 0
            elif re.search(r"(?im)^\s*Try .*--help\s*$", text):
                exit_code = 2
            elif re.search(r"(?im):\s*error:|\berror:", text):
                exit_code = 1
            else:
                return None

        success_timestamp = None
        if exit_code == 0:
            success_timestamp = float(st.st_mtime)
            if kind == "backup":
                meta_ts = self.backup_meta_timestamp(text, path)
                if meta_ts is not None:
                    success_timestamp = meta_ts
            else:
                # Allow wrapper lines such as FINISHED_AT_UTC=2026-...Z.
                ts_match = re.search(
                    r"(?im)^\s*(?:finished_at_utc|timestamp_utc)\s*[=:]\s*"
                    r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z)\s*$",
                    text,
                )
                if ts_match:
                    parsed = parse_iso_utc(ts_match.group(1))
                    if parsed is not None:
                        success_timestamp = parsed
        return {
            "exit_code": exit_code,
            "success_timestamp": success_timestamp,
        }

    def backup_meta_timestamp(self, text, report_path):
        match = re.search(r"backup complete:\s*(\S+)", text)
        if not match:
            return None
        dump = match.group(1).strip()
        candidates = [dump]
        if not os.path.isabs(dump):
            candidates.append(
                os.path.join(os.path.dirname(os.path.abspath(report_path)), dump)
            )
        meta_path = None
        for candidate in candidates:
            if os.path.isfile(candidate + ".meta"):
                meta_path = candidate + ".meta"
                break
        if not meta_path:
            return None
        try:
            with open(meta_path, "r", encoding="utf-8", errors="replace") as handle:
                for line in handle:
                    if line.startswith("finished_at_utc=") or line.startswith(
                        "created_at_utc="
                    ):
                        value = line.split("=", 1)[1].strip()
                        parsed = parse_iso_utc(value)
                        if parsed is not None:
                            return parsed
        except OSError:
            return None
        return None

    def collect_reports(self):
        reports_state = self.state["reports"]
        for kind in ("backup", "restore_drill", "pitr_drill"):
            path = self.resolve_report_path(kind)
            if not path:
                continue
            parsed = self.parse_report(kind, path)
            if not parsed:
                continue
            bucket = reports_state.get(kind)
            if not isinstance(bucket, dict):
                bucket = {}
                reports_state[kind] = bucket
            bucket["last_exit_code"] = int(parsed["exit_code"])
            bucket["last_report"] = os.path.abspath(path)
            if parsed["exit_code"] == 0 and parsed.get("success_timestamp"):
                ts = float(parsed["success_timestamp"])
                try:
                    previous = bucket.get("last_success_timestamp_seconds")
                    previous = (
                        float(previous) if previous is not None else None
                    )
                except (TypeError, ValueError):
                    previous = None
                if previous is None or ts > previous:
                    bucket["last_success_timestamp_seconds"] = ts

    def add_admission_families(self, families):
        bucket = self.state.get("admission")
        if not isinstance(bucket, dict):
            return
        samples = (
            (
                "pgrust_connection_queue_depth",
                "Connection admission queue queued count from latest "
                "'pgrust: admission stats' NOTICE (D6 queue depth)",
                "queued",
            ),
            (
                "pgrust_admission_queue_depth",
                "Alias of pgrust_connection_queue_depth from latest "
                "'pgrust: admission stats' NOTICE (queued count)",
                "queued",
            ),
            (
                "pgrust_admission_active_queries",
                "Active queries at the admission gate from latest "
                "'pgrust: admission stats' NOTICE",
                "active",
            ),
            (
                "pgrust_admission_stats_waiters",
                "Gate waiters from latest 'pgrust: admission stats' NOTICE",
                "waiters",
            ),
            (
                "pgrust_admission_stats_total_wait_ms",
                "Cumulative admission-gate wait milliseconds from latest "
                "'pgrust: admission stats' NOTICE",
                "total_wait_ms",
            ),
            (
                "pgrust_admission_stats_observed_timestamp_seconds",
                "Unix timestamp when the watcher parsed the latest "
                "'pgrust: admission stats' NOTICE",
                "observed_at",
            ),
        )
        for metric, help_text, field in samples:
            value = bucket.get(field)
            if isinstance(value, int) and not isinstance(value, bool):
                add_sample(
                    families, metric, help_text, "gauge", {}, value
                )

    def add_report_families(self, families):
        reports_state = self.state["reports"]
        for kind in ("backup", "restore_drill", "pitr_drill"):
            config = REPORT_KINDS[kind]
            bucket = reports_state.get(kind)
            if not isinstance(bucket, dict):
                continue
            prefix = config["prefix"]
            if isinstance(bucket.get("last_exit_code"), int):
                add_sample(
                    families,
                    prefix + "_last_exit_code",
                    "%s last exit code (0 success)" % config["help"],
                    "gauge",
                    {},
                    bucket["last_exit_code"],
                )
            ts = bucket.get("last_success_timestamp_seconds")
            if isinstance(ts, (int, float)):
                add_sample(
                    families,
                    prefix + "_last_success_timestamp_seconds",
                    "%s last successful run Unix timestamp" % config["help"],
                    "gauge",
                    {},
                    float(ts),
                )

    # -- healthcheck ------------------------------------------------------

    def collect_healthcheck(self):
        if self.args.no_healthcheck:
            return None
        script = os.path.abspath(
            os.path.expanduser(self.args.healthcheck_script)
        )
        if not os.path.isfile(script) or not os.access(script, os.X_OK):
            self.warn(
                "healthcheck script missing or not executable: %s" % script,
                key="healthcheck-missing",
            )
            return 3
        command = [script] + list(self.args.healthcheck_arg)
        if "--help" not in command and "-h" not in command:
            if "--json" not in command:
                command.append("--json")
        else:
            return None
        env = dict(os.environ)
        env.setdefault("LC_ALL", "C")
        try:
            proc = subprocess.run(
                command,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=self.args.healthcheck_timeout,
                env=env,
                check=False,
            )
        except subprocess.TimeoutExpired:
            self.warn(
                "healthcheck timed out after %ss" % self.args.healthcheck_timeout,
                key="healthcheck-timeout",
            )
            return 3
        except OSError as exc:
            self.warn(
                "healthcheck could not execute (%s)" % exc.__class__.__name__,
                key="healthcheck-exec",
            )
            return 3
        json_code = None
        try:
            payload = json.loads(proc.stdout.decode("utf-8", "replace"))
            if isinstance(payload, dict):
                candidate = payload.get("exit_code")
                if isinstance(candidate, int) and not isinstance(
                    candidate, bool
                ):
                    json_code = candidate
        except ValueError:
            self.warn(
                "healthcheck --json output was not valid JSON (rc=%d)"
                % proc.returncode,
                key="healthcheck-json",
            )
        if json_code is not None:
            code = json_code
        else:
            code = proc.returncode
        if code not in (0, 1, 2, 3):
            code = 3
        return code

    # -- TLS certificate expiry ------------------------------------------

    def collect_tls(self):
        results = []
        if not self.args.tls_cert:
            return results
        openssl = shutil.which("openssl")
        if not openssl:
            self.warn(
                "openssl not found; configured --tls-cert checks report expiry 0",
                key="tls-openssl",
            )
        env = dict(os.environ)
        env.setdefault("LC_ALL", "C")
        for name, path in self.args.tls_cert:
            expiry = 0.0
            if openssl:
                try:
                    proc = subprocess.run(
                        [
                            openssl,
                            "x509",
                            "-in",
                            os.path.expanduser(path),
                            "-noout",
                            "-enddate",
                        ],
                        stdin=subprocess.DEVNULL,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                        timeout=5,
                        env=env,
                        check=False,
                    )
                    if proc.returncode == 0:
                        text = proc.stdout.decode("utf-8", "replace")
                        match = re.search(r"^notAfter=(.+)$", text, re.M)
                        if match:
                            raw = " ".join(match.group(1).split())
                            try:
                                parsed = time.strptime(
                                    raw, "%b %d %H:%M:%S %Y %Z"
                                )
                                expiry = float(calendar.timegm(parsed))
                            except ValueError:
                                expiry = 0.0
                    if expiry == 0.0:
                        self.warn(
                            "could not parse certificate expiry for %s (%s)"
                            % (name, path),
                            key="tls-parse:" + name,
                        )
                except (OSError, subprocess.TimeoutExpired) as exc:
                    self.warn(
                        "openssl failed for %s (%s)"
                        % (name, exc.__class__.__name__),
                        key="tls-run:" + name,
                    )
            results.append((name, expiry))
        return results

    # -- disk usage -------------------------------------------------------

    def disk_paths(self):
        paths = []
        if self.data_dir:
            paths.append(self.data_dir)
            paths.append(os.path.join(self.data_dir, "pg_wal"))
        if self.log_dir:
            paths.append(self.log_dir)
        if self.artifact_dir:
            paths.append(self.artifact_dir)
        if self.report_dir:
            paths.append(self.report_dir)
        paths.extend(self.args.disk_path)
        ordered = []
        seen = set()
        for path in paths:
            if not path:
                continue
            absolute = os.path.abspath(os.path.expanduser(path))
            if absolute in seen:
                continue
            seen.add(absolute)
            ordered.append(absolute)
        return ordered

    def collect_disk(self):
        results = []
        for path in self.disk_paths():
            present = os.path.exists(path)
            entry = {
                "path": path,
                "present": 1 if present else 0,
                "used_percent": None,
                "free_bytes": None,
                "total_bytes": None,
                "inodes_used_percent": None,
            }
            if present:
                try:
                    stats = os.statvfs(path)
                    frsize = stats.f_frsize or stats.f_bsize or 1
                    total_bytes = stats.f_blocks * frsize
                    free_bytes = stats.f_bavail * frsize
                    used_bytes = (stats.f_blocks - stats.f_bfree) * frsize
                    denom = used_bytes + free_bytes
                    entry["total_bytes"] = total_bytes
                    entry["free_bytes"] = free_bytes
                    entry["used_percent"] = (
                        (100.0 * used_bytes / denom) if denom > 0 else 0.0
                    )
                    if stats.f_files > 0:
                        used_inodes = stats.f_files - stats.f_ffree
                        avail_inodes = getattr(
                            stats, "f_favail", stats.f_ffree
                        )
                        idenom = used_inodes + avail_inodes
                        entry["inodes_used_percent"] = (
                            (100.0 * used_inodes / idenom)
                            if idenom > 0
                            else 0.0
                        )
                except OSError as exc:
                    self.warn(
                        "statvfs failed for %s (%s)"
                        % (path, exc.__class__.__name__),
                        key="disk:" + path,
                    )
            results.append(entry)
        return results

    def add_disk_families(self, families, disk_entries):
        for entry in disk_entries:
            labels = {"path": entry["path"]}
            add_sample(
                families,
                "pgrust_disk_path_present",
                "Whether a configured disk path exists",
                "gauge",
                labels,
                entry["present"],
            )
            if not entry["present"]:
                continue
            if entry["used_percent"] is not None:
                add_sample(
                    families,
                    "pgrust_disk_used_percent",
                    "Filesystem bytes used percent for pgrust path (df-style)",
                    "gauge",
                    labels,
                    entry["used_percent"],
                )
                add_sample(
                    families,
                    "pgrust_disk_free_bytes",
                    "Filesystem bytes available to non-root users for pgrust path",
                    "gauge",
                    labels,
                    entry["free_bytes"],
                )
                add_sample(
                    families,
                    "pgrust_disk_total_bytes",
                    "Filesystem total bytes for pgrust path",
                    "gauge",
                    labels,
                    entry["total_bytes"],
                )
            if entry["inodes_used_percent"] is not None:
                add_sample(
                    families,
                    "pgrust_disk_inodes_used_percent",
                    "Filesystem inodes used percent for pgrust path",
                    "gauge",
                    labels,
                    entry["inodes_used_percent"],
                )

    # -- cycle ------------------------------------------------------------

    def collect(self):
        self.state = self.load_state()
        try:
            ensure_parent(self.state_file)
        except OSError:
            self.warn(
                "cannot create directory for state file %s" % self.state_file,
                key="state-dir",
            )
        self.collect_crash_artifacts()
        self.collect_log_files()
        self.collect_journal()
        self.collect_reports()

        families = {}
        self.add_counter_families(families)
        self.add_report_families(families)
        self.add_admission_families(families)

        healthcheck_code = self.collect_healthcheck()
        if healthcheck_code is not None:
            add_sample(
                families,
                "pgrust_healthcheck_exit_code",
                "healthcheck.sh last exit code (0 healthy, 1 degraded, 2 unhealthy, 3 usage/error)",
                "gauge",
                {},
                healthcheck_code,
            )

        for name, expiry in self.collect_tls():
            add_sample(
                families,
                "pgrust_tls_cert_expiry_timestamp_seconds",
                "TLS certificate notAfter as Unix epoch seconds (0 if unreadable/unparseable)",
                "gauge",
                {"cert": name},
                expiry,
            )

        disk_entries = self.collect_disk()
        self.add_disk_families(families, disk_entries)

        add_sample(
            families,
            "pgrust_watcher_last_run_timestamp_seconds",
            "Unix timestamp when the watcher last rendered metrics",
            "gauge",
            {},
            float(int(time.time())),
        )
        return families

    def run_cycle(self):
        self._pending_warnings = []
        try:
            families = self.collect()
            text = render_prometheus(families)
            write_atomic(self.output, text, mode=0o644)
        except Exception as exc:  # keep daemon alive; report stage only
            self.warn(
                "failed to write output %s (%s)"
                % (self.output, exc.__class__.__name__),
                key=None,
            )
            self.flush_warnings()
            return 1
        try:
            state_text = (
                json.dumps(self.state, sort_keys=True, indent=2) + "\n"
            )
            write_atomic(self.state_file, state_text, mode=0o600)
        except Exception as exc:
            self.warn(
                "failed to write state file %s (%s)"
                % (self.state_file, exc.__class__.__name__),
                key=None,
            )
            self.flush_warnings()
            return 1
        self.flush_warnings()
        return 0


def parse_iso_utc(value):
    try:
        parsed = time.strptime(value.strip(), "%Y-%m-%dT%H:%M:%SZ")
        return float(calendar.timegm(parsed))
    except ValueError:
        return None


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    names = [name for name, _path in args.tls_cert]
    if len(names) != len(set(names)):
        parser.error("duplicate --tls-cert NAME")
    watcher = Watcher(args)
    if args.once:
        return watcher.run_cycle()

    stop = {"requested": False}

    def handle_signal(_signum, _frame):
        stop["requested"] = True

    signal.signal(signal.SIGINT, handle_signal)
    signal.signal(signal.SIGTERM, handle_signal)
    while not stop["requested"]:
        watcher.run_cycle()
        deadline = time.monotonic() + args.interval
        while not stop["requested"]:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            time.sleep(min(0.5, remaining))
    return 0


if __name__ == "__main__":
    sys.exit(main())
