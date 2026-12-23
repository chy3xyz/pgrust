#!/usr/bin/env python3
"""Synthetic raw-run fixtures for scripts/bench/test_bench_gate.sh.

Builds a complete raw runner directory (runner.env + driver metadata/results/
raw files) from the checked-in golden expected results so offline tests can
exercise report generation, baseline comparison, tampering, and failures
without Docker or PostgreSQL.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import shutil
from pathlib import Path
from typing import Any, Dict, List

ANALYTICS = (("analytics_columnar", "columnar"), ("analytics_heap", "heap"))
Q_BASE_MS = {
    "q01_scan_window": 2.0,
    "q02_group_aggregate": 6.0,
    "q03_join_aggregate": 7.0,
    "q04_topn_sort_limit": 4.0,
    "q05_string_expressions": 3.0,
    "q06_date_expressions": 10.0,
    "q07_selective_scan": 2.5,
    "q08_count_distinct_topn": 8.0,
}


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    h.update(path.read_bytes())
    return h.hexdigest()


def nearest_rank(vals: List[float], pct: int) -> float:
    n = len(vals)
    idx = max(1, min(n, (pct * n + 99) // 100))
    return vals[idx - 1]


def compute_stats(samples: List[float]) -> Dict[str, float]:
    vals = sorted(samples)
    n = len(vals)
    mean = sum(vals) / n
    stdev = math.sqrt(sum((x - mean) ** 2 for x in vals) / (n - 1)) if n > 1 else 0.0
    return {
        "min": round(vals[0], 6),
        "mean": round(mean, 6),
        "p50": round(nearest_rank(vals, 50), 6),
        "p95": round(nearest_rank(vals, 95), 6),
        "p99": round(nearest_rank(vals, 99), 6),
        "max": round(vals[-1], 6),
        "stdev": round(stdev, 6),
    }


def write_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def samples_for(base: float, n: int, mode: str) -> List[float]:
    if mode == "slow":
        pattern = [2.0, 2.04, 1.98]
        return [round(base * pattern[i % len(pattern)], 3) for i in range(n)]
    if mode == "noisy":
        # High CV while p50/p95/p99 are ~4x baseline.
        pattern = [2.0, 3.0, 4.0, 6.0, 12.0, 4.0, 9.0]
        return [round(base * pattern[i % len(pattern)], 3) for i in range(n)]
    pattern = [1.0, 1.02, 0.99, 1.01, 0.995]
    return [round(base * pattern[i % len(pattern)], 3) for i in range(n)]


def oltp_samples(base: float, n: int) -> List[float]:
    pattern = [1.0, 1.01, 0.99, 1.005, 0.995]
    return [round(base * pattern[i % len(pattern)], 6) for i in range(n)]


def build_fixture(args: argparse.Namespace) -> None:
    raw = Path(args.raw_dir)
    if raw.exists():
        shutil.rmtree(raw)
    raw.mkdir(parents=True)
    artifact = Path(args.artifact_dir)
    expected = json.loads(Path(args.expected_checksums).read_text(encoding="utf-8"))
    expected_dir = Path(args.expected_results_dir)
    iterations = args.iterations
    warmup = args.warmup
    transactions = args.transactions
    mode = args.mode
    latency_mode = "normal"
    if mode in ("slow", "noisy"):
        latency_mode = mode

    runner_lines = [
        "RUNNER_SCHEMA_VERSION=1",
        "RUNNER_STATUS=ok",
        "RUNNER_FAIL_REASON=",
        "RUNNER_FINISHED_AT_UTC=2026-12-23T00:00:05Z",
        "RUNNER_WALL_SECONDS=5",
        "RUNNER_REQUESTED_ITERATIONS=%d" % iterations,
        "RUNNER_REQUESTED_WARMUP=%d" % warmup,
        "RUNNER_REQUESTED_SCALE=1",
        "RUNNER_REQUESTED_SEED=w11-v1",
        "RUNNER_REQUESTED_TRANSACTIONS=%d" % transactions,
        "ARTIFACT_POSTGRES_SHA256=%s" % sha256_file(artifact / "bin/postgres"),
        "ARTIFACT_INITDB_SHA256=%s" % sha256_file(artifact / "bin/initdb"),
        "ARTIFACT_PSQL_SHA256=%s" % sha256_file(artifact / "bin/psql"),
        "ARTIFACT_SHARE_BKI_SHA256=%s" % sha256_file(artifact / "bin/share/postgres.bki"),
    ]
    build_info = artifact / "BUILD_INFO.json"
    if build_info.is_file():
        runner_lines.append("ARTIFACT_BUILD_INFO_SHA256=%s" % sha256_file(build_info))
    runner_lines += [
        "BUILD_INFO_COMMIT=test-commit-0001",
        "BUILD_INFO_VERSION=0.4-beta",
        "BUILD_INFO_PROFILE=fast-profile",
        "BUILD_INFO_FEATURES=default",
        "BUILD_INFO_TARGET=aarch64-unknown-linux-gnu",
        "BUILD_INFO_DIRTY=false",
        "CONTAINER_ARCH=aarch64",
        "CONTAINER_KERNEL=test-kernel-1",
        "CONTAINER_OS=Debian GNU/Linux 13 (trixie)",
        "CONTAINER_CPU_COUNT=8",
        "CONTAINER_CPU_MODEL=test-cpu",
        "CONTAINER_MEMORY_TOTAL=4194304 kB",
        "CGROUP_CPU_MAX=400000 100000",
        "CGROUP_MEMORY_MAX=4294967296",
        "CGROUP_MEMORY_PEAK_BYTES=123456789",
        "SERVER_VERSION=PostgreSQL 18.6 (pgrust 0.4-beta, build test) on aarch64-unknown-linux-gnu, 64-bit",
        "PSQL_VERSION=psql (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)",
        "PGBENCH_VERSION=pgbench (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)",
        "SERVER_PID=42",
        "SERVER_UPTIME_SECONDS=4",
        "SERVER_RSS_VMHWM_KB=25000",
        "SERVER_RSS_VMRSS_KB=25000",
        "SERVER_THREADS=1",
        "ULIMIT_STACK_KB=65520",
    ]
    # Remove accidental duplicate if edited above (dict-free simple filter).
    seen = set()
    deduped = []
    for line in runner_lines:
        key = line.split("=", 1)[0]
        if key not in seen:
            seen.add(key)
            deduped.append(line)
    (raw / "runner.env").write_text("\n".join(deduped) + "\n", encoding="utf-8")
    (raw / "artifact-build-info.json").write_text(
        json.dumps({"commit": "test-commit-0001", "version": "0.4-beta"}, sort_keys=True) + "\n",
        encoding="utf-8",
    )

    for wname, storage in ANALYTICS:
        wdir = raw / "workloads" / wname
        raw_dir = wdir / "raw"
        raw_dir.mkdir(parents=True)
        metadata = {
            "schema_version": 1,
            "workload": {
                "suite": "analytics",
                "storage": storage,
                "scale": 1,
                "seed": "w11-v1",
                "warmups": warmup,
                "reps": iterations,
            },
        }
        write_json(wdir / "metadata.json", metadata)
        (raw_dir / "fixture.out").write_text(
            " relation |  rows  \n----------+--------\n events   | 200000\n tenants  |   2000\n(2 rows)\n\n",
            encoding="utf-8",
        )
        results: List[Dict[str, Any]] = []
        for qname in sorted(expected["queries"].keys()):
            exp = expected["queries"][qname]
            golden = (expected_dir / f"{qname}.result").read_bytes()
            (raw_dir / f"{qname}.result").write_bytes(golden)
            base = Q_BASE_MS[qname] * (1.5 if storage == "heap" else 1.0)
            samples = samples_for(base, iterations, latency_mode)
            times_lines = "".join(f"{s:.3f}\n" for s in samples)
            (raw_dir / f"{qname}.times").write_text(times_lines, encoding="utf-8")
            timed_lines = []
            for i in range(warmup + iterations):
                tval = samples[i % len(samples)] if i >= warmup else samples[0]
                timed_lines.append(golden.decode("utf-8"))
                timed_lines.append(f"Time: {tval:.3f} ms\n")
            (raw_dir / f"{qname}.timed.out").write_text("".join(timed_lines), encoding="utf-8")
            stats = compute_stats(samples)
            results.append(
                {
                    "suite": "analytics",
                    "workload": qname,
                    "status": "ok",
                    "unit": "ms",
                    "storage": storage,
                    "scale": 1,
                    "seed": "w11-v1",
                    "warmups": warmup,
                    "reps": iterations,
                    "result_sha256": exp["result_sha256"],
                    "rows": exp["rows"],
                    "metrics": {"elapsed_ms": {"samples": samples, "stats": stats}},
                }
            )
        write_json(wdir / "results.json", {"schema_version": 1, "metadata": "metadata.json", "results": results})

    # OLTP workload.
    wdir = raw / "workloads" / "oltp"
    raw_dir = wdir / "raw"
    raw_dir.mkdir(parents=True)
    write_json(
        wdir / "metadata.json",
        {
            "schema_version": 1,
            "workload": {
                "suite": "oltp",
                "storage": "heap",
                "scale": 1,
                "seed": "w11-v1",
                "warmups": warmup,
                "reps": iterations,
                "transactions_per_client": transactions,
                "clients": 1,
                "threads": 1,
                "pgbench_protocol": "simple",
                "oltp_workload": "tpcb-like",
                "pgbench_random_seed": 42,
            },
        },
    )
    tps_samples = oltp_samples(2000.0, iterations)
    metric_defs = (
        ("tps", "tps", "oltp_tps_samples.txt", 6),
        ("latency_avg_ms", "latency_avg_ms", "oltp_latency_avg_samples.txt", 6),
        ("latency_p50_ms", "latency_p50_ms", "oltp_latency_p50_samples.txt", 6),
        ("latency_p95_ms", "latency_p95_ms", "oltp_latency_p95_samples.txt", 6),
        ("latency_p99_ms", "latency_p99_ms", "oltp_latency_p99_samples.txt", 6),
    )
    oltp_bases = {
        "tps": None,
        "latency_avg_ms": 0.5,
        "latency_p50_ms": 0.4,
        "latency_p95_ms": 0.8,
        "latency_p99_ms": 1.2,
    }
    oltp_metrics: Dict[str, Any] = {}
    for key, _label, fname, decimals in metric_defs:
        if key == "tps":
            vals = tps_samples
        else:
            vals = oltp_samples(float(oltp_bases[key]), iterations)
        (raw_dir / fname).write_text(
            "".join(f"{v:.{decimals}f}\n" for v in vals), encoding="utf-8"
        )
        oltp_metrics[key] = {"samples": vals, "stats": compute_stats(vals)}
    for run_idx in range(1, warmup + iterations + 1):
        if run_idx > warmup:
            tps_val = tps_samples[run_idx - warmup - 1]
        else:
            tps_val = 1800.0
        (raw_dir / f"pgbench_run_{run_idx}.out").write_text(
            "pgbench (18.7)\n"
            "transaction type: builtin: tpcb-like\n"
            f"tps = {tps_val:.6f} (without initial connection time)\n"
            "number of failed transactions: 0 (0.000%)\n"
            "latency average = 0.500 ms\n",
            encoding="utf-8",
        )
    write_json(
        wdir / "results.json",
        {
            "schema_version": 1,
            "metadata": "metadata.json",
            "results": [
                {
                    "suite": "oltp",
                    "workload": "pgbench:tpcb-like",
                    "status": "ok",
                    "unit": "mixed",
                    "storage": "heap",
                    "config": {
                        "scale": 1,
                        "clients": 1,
                        "threads": 1,
                        "transactions_per_client": transactions,
                        "protocol": "simple",
                        "random_seed": 42,
                        "warmups": warmup,
                        "reps": iterations,
                    },
                    "metrics": oltp_metrics,
                }
            ],
        },
    )

    # Failure/tamper mutations (all after valid fixture creation).
    if mode == "tamper_result_file":
        p = raw / "workloads/analytics_columnar/raw/q01_scan_window.result"
        p.write_bytes(p.read_bytes() + b"tampered\n")
    elif mode == "tamper_results_digest":
        p = raw / "workloads/analytics_heap/results.json"
        data = json.loads(p.read_text(encoding="utf-8"))
        data["results"][0]["result_sha256"] = "0" * 64
        write_json(p, data)
    elif mode == "tamper_rows":
        p = raw / "workloads/analytics_columnar/results.json"
        data = json.loads(p.read_text(encoding="utf-8"))
        data["results"][0]["rows"] = 999
        write_json(p, data)
    elif mode == "tamper_times":
        p = raw / "workloads/analytics_columnar/raw/q01_scan_window.times"
        lines = p.read_text(encoding="utf-8").splitlines()
        lines[0] = str(float(lines[0]) + 5.0)
        p.write_text("\n".join(lines) + "\n", encoding="utf-8")
    elif mode == "tamper_timed_output":
        p = raw / "workloads/analytics_heap/raw/q02_group_aggregate.timed.out"
        p.write_text("Time: 0.100 ms\n" * (warmup + iterations), encoding="utf-8")
    elif mode == "tamper_fixture":
        p = raw / "workloads/analytics_columnar/raw/fixture.out"
        p.write_text(p.read_text(encoding="utf-8").replace("200000", "1000"), encoding="utf-8")
    elif mode == "missing_query_result":
        (raw / "workloads/analytics_columnar/raw/q03_join_aggregate.result").unlink()
    elif mode == "missing_workload":
        shutil.rmtree(raw / "workloads/analytics_heap")
    elif mode == "runner_fail":
        p = raw / "runner.env"
        txt = p.read_text(encoding="utf-8").replace("RUNNER_STATUS=ok", "RUNNER_STATUS=fail")
        txt = txt.replace("RUNNER_FAIL_REASON=", "RUNNER_FAIL_REASON=simulated server crash")
        p.write_text(txt, encoding="utf-8")
    elif mode == "timeout_failure":
        (raw / "failure.env").write_text(
            "FAILURE_RC=124\nFAILURE_TIMEOUT=true\nFAILURE_MESSAGE=bounded timeout 30s exceeded\n",
            encoding="utf-8",
        )
    elif mode == "failed_tx":
        p = raw / "workloads/oltp/raw/pgbench_run_2.out"
        txt = p.read_text(encoding="utf-8").replace(
            "number of failed transactions: 0 (0.000%)",
            "number of failed transactions: 3 (0.600%)",
        )
        p.write_text(txt, encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--raw-dir", required=True)
    parser.add_argument("--artifact-dir", required=True)
    parser.add_argument("--expected-checksums", required=True)
    parser.add_argument("--expected-results-dir", required=True)
    parser.add_argument("--iterations", type=int, default=3)
    parser.add_argument("--warmup", type=int, default=1)
    parser.add_argument("--transactions", type=int, default=500)
    parser.add_argument("--mode", default="normal")
    args = parser.parse_args()
    build_fixture(args)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
