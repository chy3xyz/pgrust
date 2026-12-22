#!/usr/bin/env python3
"""Measure first-query reactivation latency on pre-established connections.

Intended for validating idle-memory release/passivation options (for example
pgrust's PGRUST_POOL_IDLE_TAIL, on by default for Linux Hearth since W123 and
opt-out with PGRUST_POOL_IDLE_TAIL=0, and idle_passivate_timeout): open N raw
PostgreSQL v3 wire-protocol connections (trust auth), run one query on all to
arm idle timers, sleep for --idle-seconds, then send one query concurrently on
every connection and record per-connection round-trip latency. Repeat for
--cycles idle periods.

Stdlib only (asyncio). Read-only: only SELECT/SHOW/WITH/VALUES/TABLE queries
are accepted. Does not modify server configuration.
"""

from __future__ import annotations

import argparse
import asyncio
import datetime
import json
import math
import struct
import sys
import time

SCHEMA = "pgrust-reactivation-latency/1"


def percentile(sorted_values, pct):
    """Linear-interpolated percentile (0..100) over a sorted list."""
    if not sorted_values:
        return None
    if len(sorted_values) == 1:
        return float(sorted_values[0])
    rank = (len(sorted_values) - 1) * (pct / 100.0)
    lo = int(math.floor(rank))
    hi = int(math.ceil(rank))
    if lo == hi:
        return float(sorted_values[lo])
    frac = rank - lo
    return sorted_values[lo] + (sorted_values[hi] - sorted_values[lo]) * frac


def summarize(values_ms):
    if not values_ms:
        return {"count": 0}
    ordered = sorted(values_ms)
    return {
        "count": len(ordered),
        "min_ms": round(ordered[0], 3),
        "mean_ms": round(sum(ordered) / len(ordered), 3),
        "p50_ms": round(percentile(ordered, 50), 3),
        "p95_ms": round(percentile(ordered, 95), 3),
        "p99_ms": round(percentile(ordered, 99), 3),
        "max_ms": round(ordered[-1], 3),
    }


def _startup_message(user, database):
    body = struct.pack("!I", 196608)
    body += b"user\x00" + user.encode("utf-8") + b"\x00"
    body += b"database\x00" + database.encode("utf-8") + b"\x00"
    body += b"\x00"
    return struct.pack("!I", len(body) + 4) + body


def _query_message(query):
    body = query.encode("utf-8") + b"\x00"
    return b"Q" + struct.pack("!I", len(body) + 4) + body


async def _read_until_ready(reader, timeout):
    while True:
        header = await reader.readexactly(5)
        msg_type = header[0:1]
        length = struct.unpack("!I", header[1:5])[0]
        payload = await reader.readexactly(length - 4)
        if msg_type == b"E":
            fields = {}
            parts = payload.split(b"\x00")
            for part in parts:
                if not part:
                    continue
                fields[part[0:1]] = part[1:].decode("utf-8", "replace")
            raise RuntimeError(
                "server error: "
                + fields.get(b"C", "?")
                + " "
                + fields.get(b"M", "?")
            )
        if msg_type == b"Z":
            return


async def _connect_one(host, port, user, database, timeout):
    reader, writer = await asyncio.wait_for(
        asyncio.open_connection(host, port), timeout=timeout
    )
    writer.write(_startup_message(user, database))
    await asyncio.wait_for(writer.drain(), timeout=timeout)
    await asyncio.wait_for(_read_until_ready(reader, timeout), timeout=timeout)
    return reader, writer


async def _run_query(reader, writer, query, timeout):
    writer.write(_query_message(query))
    await asyncio.wait_for(writer.drain(), timeout=timeout)
    await asyncio.wait_for(_read_until_ready(reader, timeout), timeout=timeout)


async def _measure_cycle(clients, query, timeout):
    loop = asyncio.get_running_loop()
    start_gate = asyncio.Event()
    latencies = []
    errors = 0

    async def one(reader, writer):
        nonlocal errors
        await start_gate.wait()
        t0 = loop.time()
        try:
            await _run_query(reader, writer, query, timeout)
            latencies.append((loop.time() - t0) * 1000.0)
        except Exception:
            errors += 1

    tasks = [asyncio.create_task(one(r, w)) for r, w in clients]
    await asyncio.sleep(0)
    cycle_start = loop.time()
    start_gate.set()
    await asyncio.gather(*tasks)
    return {
        "elapsed_s": round(loop.time() - cycle_start, 3),
        "errors": errors,
        "latency": summarize(latencies),
    }


async def run_probe(args):
    connect_start = time.monotonic()
    connect_tasks = [
        _connect_one(args.host, args.port, args.user, args.db, args.timeout)
        for _ in range(args.conns)
    ]
    results = await asyncio.gather(*connect_tasks, return_exceptions=True)
    clients = []
    connect_errors = 0
    for result in results:
        if isinstance(result, Exception):
            connect_errors += 1
        else:
            clients.append(result)
    connect_elapsed = time.monotonic() - connect_start
    report = {
        "schema": SCHEMA,
        "generated_at": datetime.datetime.now(datetime.timezone.utc).strftime(
            "%Y-%m-%dT%H:%M:%SZ"
        ),
        "target": {
            "host": args.host,
            "port": args.port,
            "user": args.user,
            "db": args.db,
        },
        "config": {
            "requested_conns": args.conns,
            "connected_conns": len(clients),
            "connect_errors": connect_errors,
            "connect_elapsed_s": round(connect_elapsed, 3),
            "cycles": args.cycles,
            "idle_seconds": args.idle_seconds,
            "timeout_s": args.timeout,
            "query": args.query,
        },
        "cycles": [],
    }
    if connect_errors:
        print(
            f"ERROR: {connect_errors} connection(s) failed",
            file=sys.stderr,
        )
    if not clients:
        return report, 1

    # Warm cycle: one query on every connection, arming the server idle timer.
    warm = await _measure_cycle(clients, args.query, args.timeout)
    report["warm"] = warm
    total_errors = connect_errors + warm["errors"]

    for cycle in range(1, args.cycles + 1):
        await asyncio.sleep(args.idle_seconds)
        measured = await _measure_cycle(clients, args.query, args.timeout)
        measured["cycle"] = cycle
        measured["idle_seconds"] = args.idle_seconds
        total_errors += measured["errors"]
        report["cycles"].append(measured)
        print(
            f"cycle={cycle} idle={args.idle_seconds}s "
            f"p50={measured['latency'].get('p50_ms', 'n/a')}ms "
            f"p95={measured['latency'].get('p95_ms', 'n/a')}ms "
            f"p99={measured['latency'].get('p99_ms', 'n/a')}ms "
            f"max={measured['latency'].get('max_ms', 'n/a')}ms "
            f"errors={measured['errors']}",
            file=sys.stderr,
        )

    for _reader, writer in clients:
        writer.close()
    try:
        await asyncio.gather(
            *(writer.wait_closed() for _reader, writer in clients),
            return_exceptions=True,
        )
    except Exception:
        pass
    report["total_errors"] = total_errors
    report["pass"] = total_errors == 0
    return report, 0 if total_errors == 0 else 1


def validate_query(query):
    stripped = query.strip().rstrip(";").strip()
    if not stripped:
        raise ValueError("--query must not be empty")
    if ";" in stripped:
        raise ValueError("--query must be a single statement (no ';' inside)")
    first = stripped.split(None, 1)[0].lower()
    if first not in ("select", "with", "values", "table", "show"):
        raise ValueError(
            "--query must start with SELECT, WITH, VALUES, TABLE or SHOW"
        )
    return stripped + ";"


def _self_test():
    startup = _startup_message("u", "d")
    assert startup[0:4] == struct.pack("!I", len(startup))
    assert _query_message("SELECT 1;")[0:1] == b"Q"
    assert percentile([1.0, 2.0, 3.0], 50) == 2.0
    assert percentile([1.0, 4.0], 50) == 2.5
    s = summarize([1.0, 2.0, 3.0, 4.0, 100.0])
    assert s["count"] == 5 and s["max_ms"] == 100.0
    assert s["p50_ms"] == 3.0
    assert validate_query("  SELECT 1 ") == "SELECT 1;"
    for bad in ("", "INSERT INTO t VALUES (1)", "SELECT 1; SELECT 2"):
        try:
            validate_query(bad)
        except ValueError:
            pass
        else:
            raise AssertionError(f"expected rejection: {bad!r}")
    print("self-test OK")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(
        description=(
            "Measure per-connection first-query latency after idle periods "
            "on pre-established PostgreSQL wire-protocol connections."
        )
    )
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=5432)
    parser.add_argument("--user", default="postgres")
    parser.add_argument("--db", default="postgres")
    parser.add_argument("--conns", type=int, default=1000)
    parser.add_argument("--cycles", type=int, default=3)
    parser.add_argument("--idle-seconds", type=float, default=15.0)
    parser.add_argument("--timeout", type=float, default=30.0)
    parser.add_argument("--query", default="SELECT 1;")
    parser.add_argument("--output-json", default=None)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args(argv)

    if args.self_test:
        return _self_test()
    if args.conns < 1:
        parser.error("--conns must be >= 1")
    if args.cycles < 1:
        parser.error("--cycles must be >= 1")
    if args.idle_seconds < 0:
        parser.error("--idle-seconds must be >= 0")
    try:
        args.query = validate_query(args.query)
    except ValueError as exc:
        parser.error(str(exc))

    started = time.monotonic()
    report, rc = asyncio.run(run_probe(args))
    report["elapsed_s"] = round(time.monotonic() - started, 3)
    if args.output_json:
        with open(args.output_json, "w", encoding="utf-8") as handle:
            json.dump(report, handle, indent=2, sort_keys=True)
            handle.write("\n")
    print(json.dumps(report, indent=2, sort_keys=True))
    return rc


if __name__ == "__main__":
    sys.exit(main())
