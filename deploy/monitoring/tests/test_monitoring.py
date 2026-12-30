#!/usr/bin/env python3
"""Regression tests for deploy/monitoring bridge and watcher adapters.

Stdlib-only unittest. The mTLS mock-server tests generate temporary test
certificates with the local `openssl` binary and are skipped if it is absent.
Run: python3 -m unittest discover -s deploy/monitoring/tests -p 'test_*.py' -v
"""

import json
import os
import re
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

MONITORING_DIR = Path(__file__).resolve().parents[1]
BRIDGE = MONITORING_DIR / "pgrust_aux_bridge.py"
WATCHER = MONITORING_DIR / "pgrust_metrics_watcher.py"

SAMPLE_LINE = re.compile(
    r"^([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\{([^}]*)\})?\s+"
    r"([-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?|NaN|[+-]?Inf)$"
)


def parse_prometheus(text):
    samples = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        match = SAMPLE_LINE.match(line)
        if not match:
            raise AssertionError("unparseable metric line: %r" % line)
        name, labels, value = match.groups()
        key = name
        if labels:
            parsed = []
            for part in re.findall(r'([A-Za-z_][A-Za-z0-9_]*)="((?:\\.|[^"\\])*)"', labels):
                parsed.append((part[0], part[1]))
            key = (name, tuple(sorted(parsed)))
        samples[key] = float(value)
    return samples


def metric(samples, name, **labels):
    if labels:
        return samples[(name, tuple(sorted(labels.items())))]
    return samples[name]


def healthy_status(**overrides):
    data = {
        "schema": "pgrust.instance_aux.status/v1",
        "identity": {
            "cluster": "prod-main",
            "instance": "prod-main-1",
            "incarnation": "1",
            "system_identifier": "12345",
            "version": "0.4",
        },
        "role": "primary",
        "server_state": "running",
        "crash_restart": False,
        "fenced": False,
        "fence_reason": None,
        "epoch": 7,
        "term": 3,
        "timeline": 2,
        "lsn": {"insert": "0/16B3748", "replay": "0/16B3748"},
        "lag": {"bytes": None, "ms": None},
        "liveness": {
            "source": "local",
            "seq": 12,
            "lsn": "0/16B3748",
            "commit_age_ms": 120,
            "write_wedged": False,
        },
        "probes": {
            "startup": {"ok": True, "reason": None},
            "ready": {"ok": True, "reason": None},
            "live": {"ok": True, "reason": None},
        },
        "config": {"applied_hash": None, "pending_restart": [], "decreased_sensitive": [], "restart_ready": True},
        "disk": {
            "data": {"total_bytes": 1000000, "avail_bytes": 400000},
            "wal": {"total_bytes": 500000, "avail_bytes": 100000},
            "wal_budget_bytes": 1048576,
        },
        "connections": {"current": 12, "max": 100},
        "tls": {
            "aux": {"serial": "01", "not_after": 1893456000},
            "server": {"serial": "02", "not_after": 1893456000},
        },
        "sample_age_ms": 42,
        "ext": {},
    }
    data.update(overrides)
    return data


class BridgeFixtureTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.out_dir = self.dir / "out"
        self.output = self.out_dir / "pgrust_aux_bridge.prom"
        self.state = self.dir / "state.json"
        self.fixture = self.dir / "status.json"

    def tearDown(self):
        self.tmp.cleanup()

    def write_fixture(self, payload):
        if isinstance(payload, str):
            self.fixture.write_text(payload, encoding="utf-8")
        else:
            self.fixture.write_text(json.dumps(payload), encoding="utf-8")

    def run_bridge(self, *extra):
        command = [
            sys.executable,
            str(BRIDGE),
            "--once",
            "--input-fixture",
            str(self.fixture),
            "--output",
            str(self.output),
            "--state-file",
            str(self.state),
        ]
        command.extend(extra)
        return subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def test_healthy_status_metrics_and_atomic_output(self):
        self.write_fixture(healthy_status())
        result = self.run_bridge()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertEqual(metric(samples, "pgrust_instance_aux_up"), 1)
        self.assertEqual(metric(samples, "pgrust_instance_aux_ready"), 1)
        self.assertEqual(metric(samples, "pgrust_instance_aux_fenced"), 0)
        self.assertEqual(metric(samples, "pgrust_instance_aux_crash_restart"), 0)
        self.assertEqual(metric(samples, "pgrust_instance_aux_role_info", role="primary"), 1)
        self.assertEqual(
            metric(samples, "pgrust_instance_aux_server_state_info", server_state="running"), 1
        )
        self.assertEqual(metric(samples, "pgrust_instance_aux_probe_startup_ok"), 1)
        self.assertEqual(metric(samples, "pgrust_instance_aux_probe_live_ok"), 1)
        self.assertEqual(metric(samples, "pgrust_instance_aux_write_wedged"), 0)
        self.assertEqual(metric(samples, "pgrust_instance_aux_liveness_commit_age_ms"), 120)
        self.assertEqual(metric(samples, "pgrust_instance_aux_sample_age_ms"), 42)
        self.assertEqual(metric(samples, "pgrust_instance_aux_epoch"), 7)
        self.assertEqual(metric(samples, "pgrust_instance_aux_term"), 3)
        self.assertEqual(metric(samples, "pgrust_instance_aux_timeline"), 2)
        self.assertEqual(metric(samples, "pgrust_instance_aux_disk_data_total_bytes"), 1000000)
        self.assertEqual(metric(samples, "pgrust_instance_aux_disk_data_avail_bytes"), 400000)
        self.assertEqual(metric(samples, "pgrust_instance_aux_disk_data_used_bytes"), 600000)
        self.assertEqual(metric(samples, "pgrust_instance_aux_disk_wal_total_bytes"), 500000)
        self.assertEqual(metric(samples, "pgrust_instance_aux_disk_wal_avail_bytes"), 100000)
        self.assertEqual(metric(samples, "pgrust_instance_aux_disk_wal_used_bytes"), 400000)
        self.assertEqual(metric(samples, "pgrust_instance_aux_wal_budget_bytes"), 1048576)
        self.assertEqual(metric(samples, "pgrust_instance_aux_connections_current"), 12)
        self.assertEqual(metric(samples, "pgrust_instance_aux_connections_max"), 100)
        self.assertEqual(
            metric(samples, "pgrust_instance_aux_tls_not_after_timestamp_seconds", cert="aux"),
            1893456000,
        )
        self.assertEqual(
            metric(samples, "pgrust_instance_aux_tls_not_after_timestamp_seconds", cert="server"),
            1893456000,
        )
        self.assertGreater(
            metric(samples, "pgrust_instance_aux_last_success_timestamp_seconds"), 0
        )
        self.assertGreater(metric(samples, "pgrust_instance_aux_scrape_timestamp_seconds"), 0)
        # Null lag fields are omitted rather than emitted as 0/NaN.
        self.assertFalse(
            any(
                (key[0] if isinstance(key, tuple) else key)
                == "pgrust_instance_aux_lag_bytes"
                for key in samples
            )
        )
        self.assertFalse(
            any(
                (key[0] if isinstance(key, tuple) else key)
                == "pgrust_instance_aux_lag_ms"
                for key in samples
            )
        )
        state = json.loads(self.state.read_text(encoding="utf-8"))
        self.assertGreater(state["last_success_timestamp_seconds"], 0)
        # Atomic write leaves no temp files in the output directory.
        self.assertEqual(sorted(p.name for p in self.out_dir.iterdir()), [self.output.name])
        self.assertEqual(self.state.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o644)

    def test_ha_lease_ext_metrics_and_absent_when_unconfigured(self):
        self.write_fixture(healthy_status())
        result = self.run_bridge()
        self.assertEqual(result.returncode, 0, result.stderr)
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertFalse(
            any(
                (key if isinstance(key, str) else key[0]).startswith(
                    "pgrust_instance_aux_ha_lease"
                )
                for key in samples
            )
        )

        ext = {
            "ha_lease_valid": True,
            "ha_lease_block": "ok",
            "ha_lease_role": "primary",
            "ha_lease_term": 12,
            "ha_lease_epoch": 9,
            "ha_lease_remaining_ms": 12345,
            "ha_lease_wall_remaining_ms": 13000,
        }
        self.write_fixture(healthy_status(ext=ext))
        result = self.run_bridge()
        self.assertEqual(result.returncode, 0, result.stderr)
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertEqual(metric(samples, "pgrust_instance_aux_ha_lease_valid"), 1)
        self.assertEqual(metric(samples, "pgrust_instance_aux_ha_lease_remaining_ms"), 12345)
        self.assertEqual(metric(samples, "pgrust_instance_aux_ha_lease_wall_remaining_ms"), 13000)
        self.assertEqual(metric(samples, "pgrust_instance_aux_ha_lease_term"), 12)
        self.assertEqual(metric(samples, "pgrust_instance_aux_ha_lease_epoch"), 9)
        self.assertEqual(
            metric(samples, "pgrust_instance_aux_ha_lease_role_info", role="primary"), 1
        )
        self.assertEqual(
            metric(samples, "pgrust_instance_aux_ha_lease_block_info", block="ok"), 1
        )

        ext_invalid = {
            "ha_lease_valid": False,
            "ha_lease_block": "ha_lease_expired",
            "ha_lease_role": "none",
            "ha_lease_term": 12,
            "ha_lease_epoch": 9,
            "ha_lease_remaining_ms": 0,
            "ha_lease_wall_remaining_ms": 0,
        }
        self.write_fixture(healthy_status(ext=ext_invalid))
        result = self.run_bridge()
        self.assertEqual(result.returncode, 0, result.stderr)
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertEqual(metric(samples, "pgrust_instance_aux_ha_lease_valid"), 0)
        self.assertEqual(
            metric(samples, "pgrust_instance_aux_ha_lease_block_info", block="ha_lease_expired"),
            1,
        )

    def test_fenced_crash_not_ready_and_https_style_failure_fields(self):
        payload = healthy_status(
            fenced=True,
            fence_reason="fenced by controller",
            crash_restart=True,
            role="recovering",
            server_state="stopping",
            lag={"bytes": 2048, "ms": 1500},
            liveness={"source": "local", "seq": 13, "commit_age_ms": None, "write_wedged": True},
            probes={
                "startup": {"ok": True, "reason": None},
                "ready": {"ok": False, "reason": "the instance is fenced"},
                "live": {"ok": True, "reason": None},
            },
            tls={"aux": {"serial": "01", "not_after": 1893456000}, "server": None},
        )
        self.write_fixture(payload)
        result = self.run_bridge()
        self.assertEqual(result.returncode, 0, result.stderr)
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertEqual(metric(samples, "pgrust_instance_aux_up"), 1)
        self.assertEqual(metric(samples, "pgrust_instance_aux_ready"), 0)
        self.assertEqual(metric(samples, "pgrust_instance_aux_fenced"), 1)
        self.assertEqual(metric(samples, "pgrust_instance_aux_crash_restart"), 1)
        self.assertEqual(metric(samples, "pgrust_instance_aux_write_wedged"), 1)
        self.assertEqual(metric(samples, "pgrust_instance_aux_lag_bytes"), 2048)
        self.assertEqual(metric(samples, "pgrust_instance_aux_lag_ms"), 1500)
        self.assertFalse(
            any(
                (key[0] if isinstance(key, tuple) else key)
                == "pgrust_instance_aux_liveness_commit_age_ms"
                for key in samples
            )
        )
        self.assertEqual(
            metric(samples, "pgrust_instance_aux_tls_not_after_timestamp_seconds", cert="aux"),
            1893456000,
        )
        self.assertFalse(
            any(
                isinstance(key, tuple)
                and key[0] == "pgrust_instance_aux_tls_not_after_timestamp_seconds"
                and key[1] == (("cert", "server"),)
                for key in samples
            )
        )

    def test_bad_json_writes_failure_metrics_preserves_last_success(self):
        self.write_fixture(healthy_status())
        first = self.run_bridge()
        self.assertEqual(first.returncode, 0, first.stderr)
        last_success = json.loads(self.state.read_text(encoding="utf-8"))[
            "last_success_timestamp_seconds"
        ]
        secret_text = "super-secret-password-should-not-leak"
        self.write_fixture('{"broken": "%s"' % secret_text)
        result = self.run_bridge()
        self.assertEqual(result.returncode, 1)
        self.assertIn("pgrust_aux_bridge: warning: scrape failed: stage=parse", result.stderr)
        self.assertNotIn(secret_text, result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertEqual(metric(samples, "pgrust_instance_aux_up"), 0)
        self.assertEqual(metric(samples, "pgrust_instance_aux_ready"), 0)
        self.assertEqual(
            metric(samples, "pgrust_instance_aux_last_success_timestamp_seconds"),
            float(last_success),
        )
        self.assertFalse(
            any(
                (key[0] if isinstance(key, tuple) else key)
                == "pgrust_instance_aux_fenced"
                for key in samples
            )
        )
        self.assertFalse(
            any(
                (key[0] if isinstance(key, tuple) else key)
                == "pgrust_instance_aux_crash_restart"
                for key in samples
            )
        )
        self.assertEqual(sorted(p.name for p in self.out_dir.iterdir()), [self.output.name])

    def test_missing_required_ready_field_is_parse_failure(self):
        self.write_fixture({"schema": "pgrust.instance_aux.status/v1", "probes": {}})
        result = self.run_bridge()
        self.assertEqual(result.returncode, 1)
        self.assertIn("missing_probes_ready_ok", result.stderr)
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertEqual(metric(samples, "pgrust_instance_aux_up"), 0)
        self.assertEqual(metric(samples, "pgrust_instance_aux_ready"), 0)

    def test_connection_refused_failure_metrics(self):
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
        sock.close()
        result = subprocess.run(
            [
                sys.executable,
                str(BRIDGE),
                "--once",
                "--url",
                "https://127.0.0.1:%d/v1/status" % port,
                "--insecure",
                "--timeout",
                "1",
                "--output",
                str(self.output),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("stage=connection", result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertEqual(metric(samples, "pgrust_instance_aux_up"), 0)
        self.assertEqual(metric(samples, "pgrust_instance_aux_ready"), 0)

    def test_rejects_plain_http_url(self):
        result = subprocess.run(
            [
                sys.executable,
                str(BRIDGE),
                "--once",
                "--url",
                "http://127.0.0.1:9432/v1/status",
                "--output",
                str(self.output),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must be an https://", result.stderr)


@unittest.skipUnless(shutil.which("openssl"), "openssl not installed")
class BridgeHttpsMockTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.dir = Path(cls.tmp.name)
        cls._make_certs()
        cls.server_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        cls.server_context.load_cert_chain(
            certfile=str(cls.dir / "server.crt"), keyfile=str(cls.dir / "server.key")
        )
        cls.server_context.load_verify_locations(cafile=str(cls.dir / "ca.crt"))
        cls.server_context.verify_mode = ssl.CERT_REQUIRED

        state = {
            "status": 200,
            "body": json.dumps(healthy_status()).encode("utf-8"),
        }

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path == "/v1/status":
                    self.send_response(state["status"])
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(state["body"])))
                    self.end_headers()
                    self.wfile.write(state["body"])
                else:
                    self.send_response(404)
                    self.end_headers()

            def log_message(self, fmt, *args):
                pass

        class QuietServer(ThreadingHTTPServer):
            daemon_threads = True

            def handle_error(self, request, client_address):
                pass

        cls.state = state
        cls.httpd = QuietServer(("127.0.0.1", 0), Handler)
        cls.port = cls.httpd.server_address[1]
        cls.httpd.socket = cls.server_context.wrap_socket(cls.httpd.socket, server_side=True)
        cls.thread = threading.Thread(target=cls.httpd.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()
        cls.tmp.cleanup()

    @classmethod
    def run_openssl(cls, args):
        result = subprocess.run(
            ["openssl"] + args,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        if result.returncode != 0:
            raise unittest.SkipTest("openssl test cert generation failed: %s" % result.stderr)

    @classmethod
    def _make_certs(cls):
        d = str(cls.dir)
        cls.run_openssl(
            [
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-keyout",
                os.path.join(d, "ca.key"),
                "-out",
                os.path.join(d, "ca.crt"),
                "-days",
                "2",
                "-subj",
                "/CN=pgrust-test-ca",
            ]
        )
        with open(os.path.join(d, "server.ext"), "w", encoding="utf-8") as handle:
            handle.write("subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\n")
        with open(os.path.join(d, "client.ext"), "w", encoding="utf-8") as handle:
            handle.write("extendedKeyUsage=clientAuth\n")
        for name, ext in (("server", "server.ext"), ("client", "client.ext")):
            cls.run_openssl(
                [
                    "req",
                    "-newkey",
                    "rsa:2048",
                    "-nodes",
                    "-keyout",
                    os.path.join(d, name + ".key"),
                    "-out",
                    os.path.join(d, name + ".csr"),
                    "-subj",
                    "/CN=localhost" if name == "server" else "/CN=pgrust-monitor",
                ]
            )
            cls.run_openssl(
                [
                    "x509",
                    "-req",
                    "-in",
                    os.path.join(d, name + ".csr"),
                    "-CA",
                    os.path.join(d, "ca.crt"),
                    "-CAkey",
                    os.path.join(d, "ca.key"),
                    "-CAcreateserial",
                    "-out",
                    os.path.join(d, name + ".crt"),
                    "-days",
                    "2",
                    "-extfile",
                    os.path.join(d, ext),
                ]
            )

    def setUp(self):
        self.out_dir = Path(tempfile.mkdtemp(dir=str(self.dir)))
        self.output = self.out_dir / "aux.prom"
        self.state = self.out_dir / "state.json"
        type(self).state["status"] = 200
        type(self).state["body"] = json.dumps(healthy_status()).encode("utf-8")

    def tearDown(self):
        shutil.rmtree(str(self.out_dir), ignore_errors=True)

    def run_bridge(self, *extra):
        command = [
            sys.executable,
            str(BRIDGE),
            "--once",
            "--url",
            "https://127.0.0.1:%d/v1/status" % self.port,
            "--output",
            str(self.output),
            "--state-file",
            str(self.state),
            "--timeout",
            "3",
        ]
        command.extend(extra)
        return subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def test_mtls_success(self):
        result = self.run_bridge(
            "--ca-file",
            str(self.dir / "ca.crt"),
            "--cert-file",
            str(self.dir / "client.crt"),
            "--key-file",
            str(self.dir / "client.key"),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertEqual(metric(samples, "pgrust_instance_aux_up"), 1)
        self.assertEqual(metric(samples, "pgrust_instance_aux_ready"), 1)
        self.assertEqual(metric(samples, "pgrust_instance_aux_fenced"), 0)

    def test_http_503_writes_failure_metrics(self):
        type(self).state["status"] = 503
        type(self).state["body"] = b'{"ok": false, "reason": "not ready"}'
        result = self.run_bridge(
            "--ca-file",
            str(self.dir / "ca.crt"),
            "--cert-file",
            str(self.dir / "client.crt"),
            "--key-file",
            str(self.dir / "client.key"),
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("stage=http_status", result.stderr)
        self.assertIn("error=503", result.stderr)
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertEqual(metric(samples, "pgrust_instance_aux_up"), 0)
        self.assertEqual(metric(samples, "pgrust_instance_aux_ready"), 0)

    def test_untrusted_ca_and_missing_client_cert_fail(self):
        # No CA/client cert: server certificate is untrusted.
        result = self.run_bridge()
        self.assertEqual(result.returncode, 1)
        self.assertIn("stage=connection", result.stderr)
        # Trusted CA but no client cert: mTLS handshake fails (server rejects).
        result = self.run_bridge("--ca-file", str(self.dir / "ca.crt"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("stage=connection", result.stderr)
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertEqual(metric(samples, "pgrust_instance_aux_up"), 0)
        self.assertEqual(metric(samples, "pgrust_instance_aux_ready"), 0)


class WatcherAdmissionStatsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.logs = self.dir / "logs"
        self.crash = self.dir / "crash"
        self.logs.mkdir()
        self.crash.mkdir()
        self.output = self.dir / "pgrust_watcher.prom"
        self.state = self.dir / "state.json"
        self.log = self.logs / "supervisor.log"

    def tearDown(self):
        self.tmp.cleanup()

    def run_watcher(self):
        return subprocess.run(
            [
                sys.executable,
                str(WATCHER),
                "--once",
                "--output",
                str(self.output),
                "--state-file",
                str(self.state),
                "--data-dir",
                str(self.dir),
                "--log-dir",
                str(self.logs),
                "--artifact-dir",
                str(self.crash),
                "--no-healthcheck",
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )

    def admission_line(self, active, queued, waiters=0, total_waits=0, total_wait_ms=0, total_queued=0, served=0, timeouts=0, hangups=0):
        return (
            "2026-12-22 00:00:00.000 UTC [123] NOTICE:  admission stats: "
            "max_active_queries active=%d waiters=%d total_waits=%d total_wait_ms=%d | "
            "connection_queue queued=%d total_queued=%d served=%d timeouts=%d hangups=%d"
            % (active, waiters, total_waits, total_wait_ms, queued, total_queued, served, timeouts, hangups)
        )

    def test_admission_stats_parsed_and_persisted(self):
        self.log.write_text(
            self.admission_line(3, 4, waiters=2, total_waits=5, total_wait_ms=1234) + "\n",
            encoding="utf-8",
        )
        result = self.run_watcher()
        self.assertEqual(result.returncode, 0, result.stderr)
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertEqual(metric(samples, "pgrust_connection_queue_depth"), 4)
        self.assertEqual(metric(samples, "pgrust_admission_queue_depth"), 4)
        self.assertEqual(metric(samples, "pgrust_admission_active_queries"), 3)
        self.assertEqual(metric(samples, "pgrust_admission_stats_waiters"), 2)
        self.assertEqual(metric(samples, "pgrust_admission_stats_total_wait_ms"), 1234)
        observed = metric(samples, "pgrust_admission_stats_observed_timestamp_seconds")
        self.assertGreater(observed, 0)
        # Malformed/non-matching lines are ignored.
        with self.log.open("a", encoding="utf-8") as handle:
            handle.write("NOTICE: admission stats: max_active_queries active=oops\n")
        result = self.run_watcher()
        self.assertEqual(result.returncode, 0, result.stderr)
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertEqual(metric(samples, "pgrust_connection_queue_depth"), 4)
        self.assertEqual(metric(samples, "pgrust_admission_active_queries"), 3)
        # A new NOTICE updates the gauges.
        with self.log.open("a", encoding="utf-8") as handle:
            handle.write(self.admission_line(1, 0, waiters=0, total_waits=5, total_wait_ms=1250) + "\n")
        result = self.run_watcher()
        self.assertEqual(result.returncode, 0, result.stderr)
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertEqual(metric(samples, "pgrust_connection_queue_depth"), 0)
        self.assertEqual(metric(samples, "pgrust_admission_active_queries"), 1)
        self.assertEqual(metric(samples, "pgrust_admission_stats_total_wait_ms"), 1250)

    def test_no_admission_stats_metric_absent(self):
        self.log.write_text("2026-12-22 00:00:00.000 UTC [123] LOG:  database system is ready to accept connections\n", encoding="utf-8")
        result = self.run_watcher()
        self.assertEqual(result.returncode, 0, result.stderr)
        samples = parse_prometheus(self.output.read_text(encoding="utf-8"))
        self.assertFalse(
            any(
                (key[0] if isinstance(key, tuple) else key)
                == "pgrust_connection_queue_depth"
                for key in samples
            )
        )


class HealthcheckProcessSelectionTests(unittest.TestCase):
    """healthcheck.sh must skip unusable/stale pgrep hits and wrapper PIDs."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.fakebin = self.dir / "bin"
        self.fakebin.mkdir()
        self.data = self.dir / "data"
        self.data.mkdir()
        self.sock_dir = self.dir / "run"
        self.sock_dir.mkdir()
        self.sock_path = self.sock_dir / ".s.PGSQL.5432"
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(str(self.sock_path))
        self.sock.listen(1)
        pgrep = self.fakebin / "pgrep"
        pgrep.write_text(
            "#!/bin/sh\nprintf '999999\\n%%d\\n' %d\n" % os.getpid(),
            encoding="utf-8",
        )
        ps = self.fakebin / "ps"
        ps.write_text(
            "#!/bin/sh\ncase \"$*\" in\n  *stat=*) echo S ;;\n  *comm=*) echo postgres ;;\n  *) echo S ;;\nesac\n",
            encoding="utf-8",
        )
        psql = self.fakebin / "psql"
        psql.write_text("#!/bin/sh\nprintf '1\\n'\n", encoding="utf-8")
        for path in (pgrep, ps, psql):
            path.chmod(0o755)

    def tearDown(self):
        self.sock.close()
        self.tmp.cleanup()

    def test_skips_unusable_first_pgrep_candidate(self):
        env = dict(os.environ)
        env["PATH"] = str(self.fakebin) + os.pathsep + env.get("PATH", "")
        result = subprocess.run(
            [
                "bash",
                str(MONITORING_DIR / "healthcheck.sh"),
                "--json",
                "--data-dir",
                str(self.data),
                "--socket-dir",
                str(self.sock_dir),
                "--port",
                "5432",
                "--user",
                "postgres",
                "--database",
                "postgres",
                "--psql",
                str(self.fakebin / "psql"),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        data = json.loads(result.stdout)
        self.assertEqual(data["status"], "healthy")
        process = [c for c in data["checks"] if c["name"] == "process"][0]
        self.assertEqual(process["status"], "ok")
        self.assertIn("pid %d alive" % os.getpid(), process["detail"])


if __name__ == "__main__":
    unittest.main()
