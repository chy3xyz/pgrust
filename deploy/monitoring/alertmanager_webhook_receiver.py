#!/usr/bin/env python3
"""Local Alertmanager webhook receiver for the disposable observability drill.

Stdlib-only HTTP server. Alertmanager posts webhook notifications to
``POST /hook``; each payload is appended as one JSON line
``{"received_at": ..., "payload": ...}`` to the output file (opened per
request so a reader polling the shared evidence file sees complete lines).
``GET /healthz`` returns 200 for readiness checks. This is drill/test
tooling only: it binds loopback by default, stores no secrets, and is not a
production notification receiver (use a real webhook/PagerDuty/Slack/etc.
receiver in production; see docs/runbooks/observability.md).
"""

import argparse
import json
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def make_handler(output_path):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):  # keep drill logs compact
            sys.stderr.write("webhook-receiver: %s\n" % (fmt % args))

        def _reply(self, code, body):
            data = body.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path == "/healthz":
                self._reply(200, "ok\n")
            else:
                self._reply(404, "not found\n")

        def do_POST(self):
            if self.path != "/hook":
                self._reply(404, "not found\n")
                return
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            raw = self.rfile.read(length) if length > 0 else b""
            try:
                payload = json.loads(raw.decode("utf-8", "replace"))
            except ValueError:
                self._reply(400, "invalid json\n")
                return
            if not isinstance(payload, dict):
                self._reply(400, "invalid payload\n")
                return
            record = {"received_at": int(time.time()), "payload": payload}
            line = json.dumps(record, sort_keys=True) + "\n"
            parent = os.path.dirname(os.path.abspath(output_path))
            os.makedirs(parent, exist_ok=True)
            with open(output_path, "a", encoding="utf-8") as handle:
                handle.write(line)
                handle.flush()
                os.fsync(handle.fileno())
            self._reply(200, "ok\n")

    return Handler


def main(argv=None):
    parser = argparse.ArgumentParser(prog="alertmanager_webhook_receiver.py")
    parser.add_argument("--host", default=os.environ.get("WEBHOOK_HOST", "127.0.0.1"))
    parser.add_argument(
        "--port",
        type=int,
        default=int(os.environ.get("WEBHOOK_PORT", "19094")),
    )
    parser.add_argument(
        "--output",
        default=os.environ.get(
            "WEBHOOK_OUTPUT", "/out/evidence/alertmanager-webhook-payloads.jsonl"
        ),
    )
    args = parser.parse_args(argv)
    server = ThreadingHTTPServer((args.host, args.port), make_handler(args.output))
    # One readiness line on stdout so callers/tests can learn the bound port
    # (relevant when --port 0 is used).
    print(
        json.dumps(
            {"ready": True, "host": args.host, "port": server.server_address[1]}
        ),
        flush=True,
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
