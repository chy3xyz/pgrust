#!/usr/bin/env python3
"""bench_gate_report.py — validation, report generation, and baseline comparison
for scripts/bench/bench_gate.sh (pgrust-bench-gate-report-v1).

Stdlib only. Used on the host (never inside the postgres:18 container, which
does not ship Python). Exit codes: 0 pass, 1 gate/validation failure, 2 usage.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import re
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

REPORT_TYPE = "pgrust-bench-gate-report-v1"
BASELINE_KIND = "pgrust-bench-gate-baseline-v1"
ANALYTICS_WORKLOADS = (
    ("analytics_columnar", "columnar"),
    ("analytics_heap", "heap"),
)
OLTP_WORKLOAD = "oltp"
WORKLOAD_NAMES = ("analytics_columnar", "analytics_heap", "oltp")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
HASH_CHUNK = 1024 * 1024


class GateError(Exception):
    """Fail-closed validation error."""


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(HASH_CHUNK)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def rnd(value: float, digits: int = 6) -> float:
    if value is None or math.isnan(value) or math.isinf(value):
        return 0.0
    return round(float(value), digits)


def read_json(path: Path, label: str) -> Any:
    try:
        with path.open("r", encoding="utf-8") as fh:
            return json.load(fh)
    except FileNotFoundError as exc:
        raise GateError(f"{label}: missing file {path}") from exc
    except (OSError, json.JSONDecodeError) as exc:
        raise GateError(f"{label}: invalid JSON ({exc})") from exc


def write_json(path: Path, data: Any) -> None:
    path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def parse_env_file(path: Path, label: str) -> Dict[str, str]:
    if not path.is_file():
        raise GateError(f"{label}: missing file {path}")
    out: Dict[str, str] = {}
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        raise GateError(f"{label}: cannot read {path}: {exc}") from exc
    for lineno, line in enumerate(text.splitlines(), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if "=" not in line:
            raise GateError(f"{label}: malformed line {lineno} (expected KEY=VALUE)")
        key, value = line.split("=", 1)
        key = key.strip()
        if not re.fullmatch(r"[A-Za-z0-9_]+", key):
            raise GateError(f"{label}: unsafe key on line {lineno}: {key!r}")
        out[key] = value.strip()
    return out


def nearest_rank(sorted_values: List[float], pct: int) -> float:
    n = len(sorted_values)
    if n == 0:
        raise GateError("cannot compute percentile of empty sample set")
    idx = (pct * n + 99) // 100
    idx = max(1, min(n, idx))
    return sorted_values[idx - 1]


def stat_block(samples: List[float], unit: str, noise_cv_pct: float) -> Dict[str, Any]:
    if not samples:
        raise GateError("empty metric samples")
    vals = sorted(float(x) for x in samples)
    n = len(vals)
    mean = sum(vals) / n
    if n > 1:
        var = sum((x - mean) ** 2 for x in vals) / (n - 1)
        stdev = math.sqrt(var)
    else:
        stdev = 0.0
    cv_pct = (stdev / mean * 100.0) if mean > 0 else 0.0
    return {
        "unit": unit,
        "samples": [rnd(x) for x in samples],
        "min": rnd(vals[0]),
        "avg": rnd(mean),
        "p50": rnd(nearest_rank(vals, 50)),
        "p95": rnd(nearest_rank(vals, 95)),
        "p99": rnd(nearest_rank(vals, 99)),
        "max": rnd(vals[-1]),
        "stdev": rnd(stdev),
        "cv_pct": rnd(cv_pct),
        "noisy": cv_pct > noise_cv_pct,
    }


def expected_query_names(expected: Dict[str, Any]) -> List[str]:
    return sorted(expected["queries"].keys())


def validate_expected_checksums(errors: List[str], path: Path, expected_dir: Optional[Path]) -> Optional[Dict[str, Any]]:
    try:
        expected = read_json(path, "expected-checksums")
    except GateError as exc:
        errors.append(str(exc))
        return None
    if not isinstance(expected, dict):
        errors.append("expected-checksums: top-level must be an object")
        return None
    if expected.get("schema_version") != 1:
        errors.append("expected-checksums: schema_version must be 1")
    if expected.get("scale") != 1 or expected.get("seed") != "w11-v1":
        errors.append("expected-checksums: fixed workload must be scale=1 seed=w11-v1")
    fixture = expected.get("fixture")
    if not isinstance(fixture, dict):
        errors.append("expected-checksums: fixture object missing")
        fixture = {}
    for key in ("events_rows", "tenants_rows"):
        val = fixture.get(key)
        if not isinstance(val, int) or isinstance(val, bool) or val < 1:
            errors.append(f"expected-checksums: fixture.{key} must be a positive integer")
    queries = expected.get("queries")
    if not isinstance(queries, dict) or not queries:
        errors.append("expected-checksums: queries object missing/empty")
        queries = {}
    for name in sorted(queries.keys()):
        entry = queries[name]
        if not isinstance(entry, dict):
            errors.append(f"expected-checksums: query {name} entry must be an object")
            continue
        digest = entry.get("result_sha256")
        rows = entry.get("rows")
        if not isinstance(digest, str) or not SHA256_RE.match(digest):
            errors.append(f"expected-checksums: query {name} invalid result_sha256")
        if not isinstance(rows, int) or isinstance(rows, bool) or rows < 0:
            errors.append(f"expected-checksums: query {name} invalid rows")
        if expected_dir is not None:
            golden = expected_dir / f"{name}.result"
            if not golden.is_file():
                errors.append(f"expected-results: missing golden file {golden.name}")
                continue
            data = golden.read_bytes()
            if sha256_bytes(data) != digest:
                errors.append(f"expected-results: {golden.name} sha256 does not match expected-checksums.json")
            if len(data.splitlines()) != rows:
                errors.append(f"expected-results: {golden.name} row count does not match expected-checksums.json")
    return expected


def validate_baseline_basic(baseline: Any, expected: Dict[str, Any]) -> List[str]:
    errors: List[str] = []
    if not isinstance(baseline, dict):
        return ["baseline: top-level must be an object"]
    if baseline.get("schema_version") != 1:
        errors.append("baseline: schema_version must be 1")
    if baseline.get("kind") != BASELINE_KIND:
        errors.append(f"baseline: kind must be {BASELINE_KIND}")
    env = baseline.get("environment")
    if not isinstance(env, dict):
        errors.append("baseline: environment object missing")
        env = {}
    for key in ("container_arch", "container_kernel", "docker_image_ref", "artifact_primary_sha256"):
        val = env.get(key)
        if not isinstance(val, str) or not val:
            errors.append(f"baseline: environment.{key} missing/non-string")
    if isinstance(env.get("artifact_primary_sha256"), str) and not SHA256_RE.match(env["artifact_primary_sha256"]):
        errors.append("baseline: environment.artifact_primary_sha256 is not a sha256")
    wl = baseline.get("workload")
    if not isinstance(wl, dict):
        errors.append("baseline: workload object missing")
        wl = {}
    if wl.get("scale") != expected["scale"]:
        errors.append(f"baseline: workload.scale must equal {expected['scale']}")
    if wl.get("seed") != expected["seed"]:
        errors.append(f"baseline: workload.seed must equal {expected['seed']}")
    bqueries = wl.get("queries")
    if not isinstance(bqueries, dict):
        errors.append("baseline: workload.queries object missing")
    else:
        if sorted(bqueries.keys()) != expected_query_names(expected):
            errors.append("baseline: workload.queries set does not match expected query set")
        for name in expected_query_names(expected):
            bentry = bqueries.get(name)
            exp_entry = expected["queries"][name]
            if not isinstance(bentry, dict):
                errors.append(f"baseline: workload.queries.{name} missing/not object")
                continue
            if bentry.get("result_sha256") != exp_entry["result_sha256"]:
                errors.append(f"baseline: workload.queries.{name}.result_sha256 does not match golden expected digest")
            if bentry.get("rows") != exp_entry["rows"]:
                errors.append(f"baseline: workload.queries.{name}.rows does not match golden expected rows")
    metrics = baseline.get("metrics")
    if not isinstance(metrics, dict):
        errors.append("baseline: metrics object missing")
        metrics = {}
    for wname, _storage in ANALYTICS_WORKLOADS:
        wentry = metrics.get(wname)
        if not isinstance(wentry, dict):
            errors.append(f"baseline: metrics.{wname} missing")
            continue
        qmap = wentry.get("queries")
        if not isinstance(qmap, dict):
            errors.append(f"baseline: metrics.{wname}.queries missing")
            continue
        if sorted(qmap.keys()) != expected_query_names(expected):
            errors.append(f"baseline: metrics.{wname}.queries set does not match expected query set")
        for qname in expected_query_names(expected):
            stats = qmap.get(qname)
            if not isinstance(stats, dict):
                errors.append(f"baseline: metrics.{wname}.queries.{qname} missing")
                continue
            for key in ("p50", "p95", "p99", "avg", "cv_pct"):
                val = stats.get(key)
                if not isinstance(val, (int, float)) or isinstance(val, bool) or val < 0:
                    errors.append(f"baseline: metrics.{wname}.queries.{qname}.{key} invalid")
    oltp = metrics.get(OLTP_WORKLOAD)
    if not isinstance(oltp, dict):
        errors.append("baseline: metrics.oltp missing")
    else:
        for key in ("throughput_tps", "latency_avg_ms", "latency_p50_ms", "latency_p95_ms", "latency_p99_ms"):
            block = oltp.get(key)
            if not isinstance(block, dict):
                errors.append(f"baseline: metrics.oltp.{key} missing")
                continue
            for stat in ("p50", "p95", "p99", "avg", "cv_pct"):
                val = block.get(stat)
                if not isinstance(val, (int, float)) or isinstance(val, bool) or val < 0:
                    errors.append(f"baseline: metrics.oltp.{key}.{stat} invalid")
    return errors


def load_expected_for_report(expected_path: Path, expected_dir: Path) -> Dict[str, Any]:
    errors: List[str] = []
    expected = validate_expected_checksums(errors, expected_path, expected_dir)
    if errors or expected is None:
        raise GateError("; ".join(errors) if errors else "expected checksums invalid")
    return expected


def fixture_rows_from_output(text: str) -> Dict[str, int]:
    rows: Dict[str, int] = {}
    for line in text.splitlines():
        match = re.match(r"^\s*(events|tenants)\s*\|\s*([0-9]+)\s*$", line)
        if match:
            rows[match.group(1)] = int(match.group(2))
    return rows


def parse_numeric_lines(path: Path, label: str) -> List[float]:
    if not path.is_file():
        raise GateError(f"{label}: missing file {path.name}")
    vals: List[float] = []
    for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        s = line.strip()
        if not s:
            continue
        try:
            v = float(s)
        except ValueError as exc:
            raise GateError(f"{label}: non-numeric line {lineno} in {path.name}") from exc
        if math.isnan(v) or math.isinf(v) or v < 0:
            raise GateError(f"{label}: invalid numeric value on line {lineno} in {path.name}")
        vals.append(v)
    return vals


def compare_numeric_lists(a: List[float], b: List[float], tol: float = 0.0006) -> bool:
    if len(a) != len(b):
        return False
    return all(abs(float(x) - float(y)) <= tol + 1e-12 for x, y in zip(a, b))


def validate_timed_output(
    work_raw: Path,
    qname: str,
    golden_path: Path,
    total_runs: int,
) -> Tuple[bool, Optional[str]]:
    timed_path = work_raw / f"{qname}.timed.out"
    if not timed_path.is_file():
        return False, f"{qname}: missing raw/{qname}.timed.out"
    try:
        timed_bytes = timed_path.read_bytes()
    except OSError as exc:
        return False, f"{qname}: cannot read timed.out ({exc})"
    lines = timed_bytes.splitlines(keepends=True)
    stripped = b"".join(line for line in lines if not line.startswith(b"Time: "))
    golden = golden_path.read_bytes()
    expected = golden * total_runs
    if stripped != expected:
        return False, f"{qname}: timed output (after stripping Time: lines) does not equal {total_runs} copies of golden result"
    return True, None


def evaluate_analytics_workload(
    raw: Path,
    wname: str,
    storage: str,
    expected: Dict[str, Any],
    expected_dir: Path,
    config: Dict[str, Any],
    noise_cv_pct: float,
) -> Tuple[Optional[Dict[str, Any]], Dict[str, Any], List[str], List[str]]:
    """Returns (workload_report, query_correctness, reasons, warnings)."""
    reasons: List[str] = []
    warnings: List[str] = []
    correctness: Dict[str, Any] = {}
    wdir = raw / "workloads" / wname
    metadata_path = wdir / "metadata.json"
    results_path = wdir / "results.json"
    payload: Dict[str, Any] = {"suite": "analytics", "storage": storage, "status": "error"}
    try:
        metadata = read_json(metadata_path, f"{wname}.metadata.json")
        results = read_json(results_path, f"{wname}.results.json")
    except GateError as exc:
        reasons.append(f"{wname}: {exc}")
        correctness["workload_error"] = str(exc)
        return None, correctness, reasons, warnings
    if not isinstance(metadata, dict) or not isinstance(results, dict):
        reasons.append(f"{wname}: metadata/results top-level must be objects")
        correctness["workload_error"] = "metadata/results top-level must be objects"
        return None, correctness, reasons, warnings
    wl_meta = metadata.get("workload") or {}
    if wl_meta.get("suite") != "analytics":
        reasons.append(f"{wname}: metadata workload.suite is {wl_meta.get('suite')!r}, expected 'analytics'")
    if wl_meta.get("storage") != storage:
        reasons.append(f"{wname}: metadata workload.storage is {wl_meta.get('storage')!r}, expected {storage!r}")
    if wl_meta.get("scale") != config["scale"] or wl_meta.get("seed") != config["seed"]:
        reasons.append(f"{wname}: metadata scale/seed mismatch")
    if wl_meta.get("warmups") != config["warmup"] or wl_meta.get("reps") != config["iterations"]:
        reasons.append(f"{wname}: metadata warmups/reps mismatch with config")
    items = results.get("results")
    if not isinstance(items, list):
        reasons.append(f"{wname}: results.results missing/not list")
        correctness["workload_error"] = "results.results missing/not list"
        return None, correctness, reasons, warnings
    by_workload: Dict[str, Dict[str, Any]] = {}
    for item in items:
        if not isinstance(item, dict):
            reasons.append(f"{wname}: non-object result item")
            continue
        key = item.get("workload")
        if isinstance(key, str):
            if key in by_workload:
                reasons.append(f"{wname}: duplicate result item for workload {key}")
            by_workload[key] = item
    expected_names = expected_query_names(expected)
    if sorted(by_workload.keys()) != expected_names:
        reasons.append(
            f"{wname}: result workload set mismatch (got {sorted(by_workload.keys())}, expected {expected_names})"
        )
    raw_dir = wdir / "raw"
    fixture_out = raw_dir / "fixture.out"
    fixture_observed: Dict[str, int] = {}
    if not fixture_out.is_file():
        reasons.append(f"{wname}: missing raw/fixture.out (fixture row counts unverifiable)")
    else:
        fixture_observed = fixture_rows_from_output(fixture_out.read_text(encoding="utf-8", errors="replace"))
        if fixture_observed.get("events") != expected["fixture"]["events_rows"]:
            reasons.append(
                f"{wname}: fixture events rows {fixture_observed.get('events')} != expected {expected['fixture']['events_rows']}"
            )
        if fixture_observed.get("tenants") != expected["fixture"]["tenants_rows"]:
            reasons.append(
                f"{wname}: fixture tenants rows {fixture_observed.get('tenants')} != expected {expected['fixture']['tenants_rows']}"
            )
    total_runs = int(config["warmup"]) + int(config["iterations"])
    queries_out: Dict[str, Any] = {}
    query_correctness: Dict[str, Any] = {}
    total_samples_ms = 0.0
    total_execs = 0
    for qname in expected_names:
        exp = expected["queries"][qname]
        qc: Dict[str, Any] = {
            "expected_sha256": exp["result_sha256"],
            "expected_rows": exp["rows"],
            "digest_ok": False,
            "rows_ok": False,
            "raw_ok": False,
            "timed_output_ok": False,
            "times_ok": False,
        }
        item = by_workload.get(qname)
        if item is None:
            reasons.append(f"{wname}/{qname}: result item missing")
            query_correctness[qname] = qc
            continue
        if item.get("suite") != "analytics" or item.get("status") != "ok":
            reasons.append(f"{wname}/{qname}: suite/status not analytics/ok")
        observed_digest = item.get("result_sha256")
        qc["observed_sha256"] = observed_digest
        if observed_digest == exp["result_sha256"]:
            qc["digest_ok"] = True
        else:
            reasons.append(f"{wname}/{qname}: result_sha256 {observed_digest!r} != expected {exp['result_sha256']}")
        result_file = raw_dir / f"{qname}.result"
        if result_file.is_file():
            raw_bytes = result_file.read_bytes()
            qc["raw_sha256"] = sha256_bytes(raw_bytes)
            qc["observed_rows"] = len(raw_bytes.splitlines())
            qc["raw_rows"] = len(raw_bytes.splitlines())
            if qc["raw_sha256"] == exp["result_sha256"] and qc["raw_sha256"] == observed_digest:
                qc["raw_ok"] = True
            else:
                reasons.append(f"{wname}/{qname}: raw/{qname}.result sha256 does not match results.json/expected")
            if len(raw_bytes.splitlines()) == exp["rows"]:
                qc["rows_ok"] = True
            else:
                reasons.append(f"{wname}/{qname}: raw row count {len(raw_bytes.splitlines())} != expected {exp['rows']}")
            item_rows = item.get("rows")
            if item_rows is not None and item_rows != exp["rows"]:
                reasons.append(f"{wname}/{qname}: results.json rows {item_rows} != expected {exp['rows']}")
        else:
            reasons.append(f"{wname}/{qname}: missing raw/{qname}.result")
        golden_path = expected_dir / f"{qname}.result"
        if golden_path.is_file():
            timed_ok, timed_err = validate_timed_output(raw_dir, qname, golden_path, total_runs)
            qc["timed_output_ok"] = timed_ok
            if not timed_ok and timed_err:
                reasons.append(f"{wname}: {timed_err}")
        else:
            reasons.append(f"{wname}/{qname}: missing golden expected result file {golden_path.name}")

        metrics = item.get("metrics") or {}
        elapsed = metrics.get("elapsed_ms") if isinstance(metrics, dict) else None
        samples_raw = elapsed.get("samples") if isinstance(elapsed, dict) else None
        if not isinstance(samples_raw, list) or not samples_raw:
            reasons.append(f"{wname}/{qname}: missing elapsed_ms.samples")
            query_correctness[qname] = qc
            continue
        try:
            samples = [float(x) for x in samples_raw]
        except (TypeError, ValueError):
            reasons.append(f"{wname}/{qname}: non-numeric elapsed_ms.samples")
            query_correctness[qname] = qc
            continue
        if any(math.isnan(x) or math.isinf(x) or x < 0 for x in samples):
            reasons.append(f"{wname}/{qname}: invalid elapsed_ms sample value")
            query_correctness[qname] = qc
            continue
        if len(samples) != int(config["iterations"]):
            reasons.append(
                f"{wname}/{qname}: sample count {len(samples)} != iterations {config['iterations']}"
            )
        try:
            times_file_vals = parse_numeric_lines(raw_dir / f"{qname}.times", f"{wname}/{qname}.times")
            if compare_numeric_lists(times_file_vals, samples):
                qc["times_ok"] = True
            else:
                reasons.append(f"{wname}/{qname}: raw/{qname}.times samples differ from results.json samples")
        except GateError as exc:
            reasons.append(f"{wname}: {exc}")
        block = stat_block(samples, "ms", noise_cv_pct)
        driver_stats = elapsed.get("stats") if isinstance(elapsed, dict) else None
        if not isinstance(driver_stats, dict):
            reasons.append(f"{wname}/{qname}: elapsed_ms.stats missing")
        else:
            for key in ("p50", "p95", "p99"):
                if key not in driver_stats:
                    reasons.append(f"{wname}/{qname}: driver stats missing {key} (reproducible_bench.sh v1.1+ required)")
                    continue
                try:
                    dv = float(driver_stats[key])
                except (TypeError, ValueError):
                    reasons.append(f"{wname}/{qname}: driver stats.{key} non-numeric")
                    continue
                if abs(dv - float(block[key])) > 0.01:
                    reasons.append(
                        f"{wname}/{qname}: driver stats.{key}={dv} differs from recomputed {block[key]}"
                    )
            # driver stats.avg is "mean"; accept either key in raw fixtures.
            davg = driver_stats.get("avg", driver_stats.get("mean"))
            if davg is not None:
                try:
                    if abs(float(davg) - float(block["avg"])) > 0.01:
                        reasons.append(f"{wname}/{qname}: driver stats avg/mean differs from recomputed avg")
                except (TypeError, ValueError):
                    reasons.append(f"{wname}/{qname}: driver stats avg/mean non-numeric")
        avg_ms = block["avg"]
        block["throughput_qps_avg"] = rnd(1000.0 / avg_ms) if avg_ms > 0 else 0.0
        block["result_sha256"] = observed_digest
        block["rows"] = exp["rows"]
        queries_out[qname] = block
        query_correctness[qname] = qc
        total_samples_ms += sum(samples)
        total_execs += len(samples)
    payload["queries"] = queries_out
    payload["queries_per_second"] = rnd(total_execs / (total_samples_ms / 1000.0)) if total_samples_ms > 0 else 0.0
    payload["errors"] = 0
    if not reasons:
        payload["status"] = "ok"
    correctness["queries"] = query_correctness
    correctness["fixture_observed"] = fixture_observed
    return payload, correctness, reasons, warnings


def evaluate_oltp_workload(
    raw: Path,
    expected: Dict[str, Any],
    config: Dict[str, Any],
    noise_cv_pct: float,
) -> Tuple[Optional[Dict[str, Any]], Dict[str, Any], List[str], List[str]]:
    reasons: List[str] = []
    warnings: List[str] = []
    correctness: Dict[str, Any] = {"failed_transactions": None}
    wdir = raw / "workloads" / OLTP_WORKLOAD
    try:
        metadata = read_json(wdir / "metadata.json", "oltp.metadata.json")
        results = read_json(wdir / "results.json", "oltp.results.json")
    except GateError as exc:
        reasons.append(f"oltp: {exc}")
        correctness["workload_error"] = str(exc)
        return None, correctness, reasons, warnings
    if not isinstance(metadata, dict) or not isinstance(results, dict):
        reasons.append("oltp: metadata/results top-level must be objects")
        correctness["workload_error"] = "metadata/results top-level must be objects"
        return None, correctness, reasons, warnings
    wl_meta = metadata.get("workload") or {}
    if wl_meta.get("suite") != "oltp":
        reasons.append(f"oltp: metadata workload.suite is {wl_meta.get('suite')!r}, expected 'oltp'")
    if wl_meta.get("scale") != config["scale"]:
        reasons.append("oltp: metadata scale mismatch")
    if wl_meta.get("transactions_per_client") != config["transactions_per_client"]:
        reasons.append("oltp: metadata transactions_per_client mismatch with config")
    if wl_meta.get("warmups") != config["warmup"] or wl_meta.get("reps") != config["iterations"]:
        reasons.append("oltp: metadata warmups/reps mismatch with config")
    items = results.get("results")
    if not isinstance(items, list) or len(items) != 1 or not isinstance(items[0], dict):
        reasons.append("oltp: results.results must contain exactly one result item")
        correctness["workload_error"] = "results.results must contain exactly one result item"
        return None, correctness, reasons, warnings
    item = items[0]
    if item.get("suite") != "oltp" or item.get("status") != "ok" or item.get("workload") != "pgbench:tpcb-like":
        reasons.append("oltp: result item suite/status/workload mismatch")
    metrics = item.get("metrics")
    if not isinstance(metrics, dict):
        reasons.append("oltp: metrics object missing")
        return None, correctness, reasons, warnings
    metric_units = {
        "throughput_tps": "transactions/s",
        "latency_avg_ms": "ms",
        "latency_p50_ms": "ms",
        "latency_p95_ms": "ms",
        "latency_p99_ms": "ms",
    }
    raw = raw
    raw_dir = wdir / "raw"
    out: Dict[str, Any] = {"workload": "pgbench:tpcb-like", "status": "error"}
    total_runs = int(config["warmup"]) + int(config["iterations"])
    for key, unit in metric_units.items():
        driver_key = "tps" if key == "throughput_tps" else key
        entry = metrics.get(driver_key)
        if not isinstance(entry, dict) or not isinstance(entry.get("samples"), list) or not entry["samples"]:
            reasons.append(f"oltp: metric {key} missing samples")
            continue
        try:
            samples = [float(x) for x in entry["samples"]]
        except (TypeError, ValueError):
            reasons.append(f"oltp: metric {key} non-numeric samples")
            continue
        if any(math.isnan(x) or math.isinf(x) or x < 0 for x in samples):
            reasons.append(f"oltp: metric {key} invalid sample")
            continue
        if len(samples) != int(config["iterations"]):
            reasons.append(f"oltp: metric {key} sample count {len(samples)} != iterations {config['iterations']}")
        block = stat_block(samples, unit, noise_cv_pct)
        out[key] = block
        # Verify sample text files produced by reproducible_bench.sh match results.json.
        fname = {
            "throughput_tps": "oltp_tps_samples.txt",
            "latency_avg_ms": "oltp_latency_avg_samples.txt",
            "latency_p50_ms": "oltp_latency_p50_samples.txt",
            "latency_p95_ms": "oltp_latency_p95_samples.txt",
            "latency_p99_ms": "oltp_latency_p99_samples.txt",
        }[key]
        try:
            file_vals = parse_numeric_lines(raw_dir / fname, f"oltp.{key}")
            if not compare_numeric_lists(file_vals, samples):
                reasons.append(f"oltp: raw/{fname} samples differ from results.json")
        except GateError as exc:
            reasons.append(f"oltp: {exc}")
        driver_stats = entry.get("stats")
        if not isinstance(driver_stats, dict):
            reasons.append(f"oltp: metric {key} stats missing")
        else:
            for stat in ("p50", "p95", "p99"):
                if stat not in driver_stats:
                    reasons.append(f"oltp: metric {key} driver stats missing {stat}")
                    continue
                try:
                    if abs(float(driver_stats[stat]) - float(block[stat])) > 0.01:
                        reasons.append(f"oltp: metric {key} driver stats.{stat} differs from recomputed")
                except (TypeError, ValueError):
                    reasons.append(f"oltp: metric {key} driver stats.{stat} non-numeric")
    failed_total = 0
    found_runs = 0
    for run_idx in range(1, total_runs + 1):
        run_out = raw_dir / f"pgbench_run_{run_idx}.out"
        if not run_out.is_file():
            reasons.append(f"oltp: missing raw/pgbench_run_{run_idx}.out")
            continue
        found_runs += 1
        text = run_out.read_text(encoding="utf-8", errors="replace")
        match = re.search(r"^number of failed transactions:\s*([0-9]+)\b", text, re.MULTILINE)
        if not match:
            reasons.append(f"oltp: raw/pgbench_run_{run_idx}.out missing failed-transactions line")
            continue
        failed = int(match.group(1))
        failed_total += failed
        if failed != 0:
            reasons.append(f"oltp: raw/pgbench_run_{run_idx}.out reports {failed} failed transactions")
        if run_idx > int(config["warmup"]):
            tps_match = re.search(r"^tps = ([0-9.]+)", text, re.MULTILINE)
            if not tps_match:
                reasons.append(f"oltp: raw/pgbench_run_{run_idx}.out missing tps line")
            else:
                try:
                    tps_val = float(tps_match.group(1))
                except ValueError:
                    tps_val = None
                if tps_val is not None and "throughput_tps" in out:
                    expected_tps = out["throughput_tps"]["samples"][run_idx - int(config["warmup"]) - 1]
                    if abs(tps_val - expected_tps) > 0.01:
                        reasons.append(
                            f"oltp: raw/pgbench_run_{run_idx}.out tps {tps_val} differs from results.json sample {expected_tps}"
                        )
    if found_runs != total_runs and total_runs > 0:
        reasons.append(f"oltp: found {found_runs} raw pgbench outputs, expected {total_runs}")
    out["failed_transactions"] = failed_total
    out["client_errors"] = 0
    correctness["failed_transactions"] = failed_total
    if not reasons:
        out["status"] = "ok"
    return out, correctness, reasons, warnings


def normalize_arch(arch: str) -> str:
    a = (arch or "").strip().lower()
    if a in ("aarch64", "arm64"):
        return "arm64"
    if a in ("x86_64", "amd64"):
        return "x86_64"
    return a


def baseline_comparability(baseline: Dict[str, Any], report_env: Dict[str, Any], config: Dict[str, Any]) -> Tuple[bool, List[str]]:
    reasons: List[str] = []
    benv = baseline.get("environment") or {}
    container = report_env.get("container") or {}
    image = report_env.get("image") or {}
    if normalize_arch(str(benv.get("container_arch", ""))) != normalize_arch(str(container.get("arch", ""))):
        reasons.append(
            f"container arch mismatch (baseline {benv.get('container_arch')!r}, candidate {container.get('arch')!r})"
        )
    if benv.get("docker_image_ref") and image.get("ref") and benv.get("docker_image_ref") != image.get("ref"):
        reasons.append(
            f"docker image ref mismatch (baseline {benv.get('docker_image_ref')!r}, candidate {image.get('ref')!r})"
        )
    if benv.get("container_kernel") and container.get("kernel") and benv.get("container_kernel") != container.get("kernel"):
        reasons.append(
            f"container kernel mismatch (baseline {benv.get('container_kernel')!r}, candidate {container.get('kernel')!r})"
        )
    if benv.get("container_cpu_count") and container.get("cpu_count") and str(benv.get("container_cpu_count")) != str(container.get("cpu_count")):
        reasons.append(
            f"container cpu count mismatch (baseline {benv.get('container_cpu_count')!r}, candidate {container.get('cpu_count')!r})"
        )
    return len(reasons) == 0, reasons


def compare_performance(
    report: Dict[str, Any],
    baseline: Dict[str, Any],
    config: Dict[str, Any],
) -> Tuple[Dict[str, Any], List[str], List[str]]:
    warnings: List[str] = []
    reasons: List[str] = []
    comp_cfg = config["comparison"]
    max_pct = float(comp_cfg["max_regression_pct"])
    enforce = bool(comp_cfg["enforce_regression"])
    noise_cv = float(comp_cfg["noise_cv_pct"])
    lat_floor = float(comp_cfg["latency_floor_ms"])
    p95_floor = float(comp_cfg["p95_floor_ms"])
    tps_floor = float(comp_cfg["throughput_floor_tps"])
    comparable, incomparable_reasons = baseline_comparability(baseline, report["environment"], config)
    if not comparable:
        warnings.append("baseline performance comparison skipped as incomparable: " + "; ".join(incomparable_reasons))
    results: List[Dict[str, Any]] = []
    regressions: List[Dict[str, Any]] = []
    enforced_failures: List[Dict[str, Any]] = []

    def eval_one(
        workload: str,
        metric: str,
        stat: str,
        direction: str,
        base_value: float,
        cand_value: float,
        floor: float,
        noisy: bool,
        base_cv: Optional[float] = None,
        cand_cv: Optional[float] = None,
    ) -> None:
        entry: Dict[str, Any] = {
            "workload": workload,
            "metric": metric,
            "stat": stat,
            "direction": direction,
            "baseline": rnd(base_value),
            "candidate": rnd(cand_value),
            "floor": rnd(floor),
            "baseline_cv_pct": rnd(base_cv) if base_cv is not None else None,
            "candidate_cv_pct": rnd(cand_cv) if cand_cv is not None else None,
            "noisy": bool(noisy),
            "max_regression_pct": max_pct,
            "enforced": False,
            "regression": False,
        }
        if direction == "higher_is_better":
            if base_value <= 0:
                entry["delta_pct"] = 0.0
                entry["verdict"] = "skipped-invalid-baseline"
                results.append(entry)
                return
            delta_pct = (base_value - cand_value) / base_value * 100.0
            abs_delta = base_value - cand_value
        else:
            if base_value <= 0:
                entry["delta_pct"] = 0.0
                entry["verdict"] = "skipped-invalid-baseline"
                results.append(entry)
                return
            delta_pct = (cand_value - base_value) / base_value * 100.0
            abs_delta = cand_value - base_value
        entry["delta_pct"] = rnd(delta_pct)
        entry["abs_delta"] = rnd(abs_delta)
        if not comparable:
            entry["verdict"] = "skipped-incomparable"
            results.append(entry)
            return
        if noisy:
            entry["verdict"] = "inconclusive-noisy"
            warnings.append(
                f"noisy comparison skipped for {workload}/{metric}/{stat} "
                f"(baseline CV={entry['baseline_cv_pct']}%, candidate CV={entry['candidate_cv_pct']}%)"
            )
            results.append(entry)
            return
        is_regression = delta_pct > max_pct and abs_delta > floor
        entry["regression"] = is_regression
        if is_regression:
            entry["enforced"] = enforce
            entry["verdict"] = "regression-enforced" if enforce else "regression-report-only"
            regressions.append(entry)
            msg = (
                f"performance regression {workload}/{metric}.{stat}: {entry['delta_pct']}% "
                f"(baseline {entry['baseline']}, candidate {entry['candidate']}, floor {entry['floor']})"
            )
            if enforce:
                enforced_failures.append(entry)
                reasons.append(msg)
            else:
                warnings.append(msg + " [report-only; pass --enforce-regression to fail]")
        else:
            entry["verdict"] = "ok"
        results.append(entry)

    bmetrics = baseline.get("metrics") or {}
    workload_rep = report.get("workloads") or {}
    for wname, _storage in ANALYTICS_WORKLOADS:
        cand_w = workload_rep.get(wname) or {}
        cand_queries = cand_w.get("queries") or {}
        base_queries = (bmetrics.get(wname) or {}).get("queries") or {}
        for qname in expected_query_names(report["expected_queries"]):
            bq = base_queries.get(qname) or {}
            cq = cand_queries.get(qname) or {}
            if not bq or not cq:
                warnings.append(f"cannot compare missing query {wname}/{qname}")
                continue
            noisy = bool(bq.get("noisy")) or bool(cq.get("noisy"))
            eval_one(
                wname, f"query:{qname}", "p50", "higher_is_worse",
                float(bq.get("p50", 0.0)), float(cq.get("p50", 0.0)), lat_floor,
                noisy, bq.get("cv_pct"), cq.get("cv_pct"),
            )
            eval_one(
                wname, f"query:{qname}", "p95", "higher_is_worse",
                float(bq.get("p95", 0.0)), float(cq.get("p95", 0.0)), p95_floor,
                noisy, bq.get("cv_pct"), cq.get("cv_pct"),
            )
            eval_one(
                wname, f"query:{qname}", "p99", "higher_is_worse",
                float(bq.get("p99", 0.0)), float(cq.get("p99", 0.0)), p95_floor,
                noisy, bq.get("cv_pct"), cq.get("cv_pct"),
            )
    botlp = bmetrics.get(OLTP_WORKLOAD) or {}
    coltp = workload_rep.get(OLTP_WORKLOAD) or {}
    for metric, direction, floor in (
        ("throughput_tps", "higher_is_better", tps_floor),
        ("latency_avg_ms", "higher_is_worse", lat_floor),
        ("latency_p50_ms", "higher_is_worse", lat_floor),
        ("latency_p95_ms", "higher_is_worse", p95_floor),
        ("latency_p99_ms", "higher_is_worse", p95_floor),
    ):
        bblock = botlp.get(metric) or {}
        cblock = coltp.get(metric) or {}
        if not bblock or not cblock:
            warnings.append(f"cannot compare missing oltp metric {metric}")
            continue
        noisy = bool(bblock.get("noisy")) or bool(cblock.get("noisy"))
        eval_one(
            OLTP_WORKLOAD, metric, "p50", direction,
            float(bblock.get("p50", 0.0)), float(cblock.get("p50", 0.0)), floor,
            noisy, bblock.get("cv_pct"), cblock.get("cv_pct"),
        )
    comparison = {
        "baseline": {
            "provided": True,
            "name": baseline.get("name", ""),
            "kind": baseline.get("kind", ""),
            "status": baseline.get("status", ""),
            "comparable": comparable,
            "incomparable_reasons": incomparable_reasons,
            "checksums_ok": True,
        },
        "thresholds": comp_cfg,
        "results": results,
        "regressions": regressions,
        "enforced_failures": enforced_failures,
        "ok": len(reasons) == 0,
    }
    return comparison, reasons, warnings


def build_report(raw: Path, config: Dict[str, Any]) -> Dict[str, Any]:
    reasons: List[str] = []
    warnings: List[str] = []
    expected = load_expected_for_report(
        Path(config["expected_checksums"]), Path(config["expected_results_dir"])
    )
    noise_cv = float(config["comparison"]["noise_cv_pct"])
    runner_env: Dict[str, str] = {}
    failure_env: Dict[str, str] = {}
    try:
        runner_env = parse_env_file(raw / "runner.env", "runner.env")
    except GateError as exc:
        reasons.append(str(exc))
    if (raw / "failure.env").is_file():
        try:
            failure_env = parse_env_file(raw / "failure.env", "failure.env")
        except GateError as exc:
            reasons.append(str(exc))
    if failure_env:
        msg = failure_env.get("FAILURE_MESSAGE", "container run failed")
        if failure_env.get("FAILURE_TIMEOUT", "false") == "true":
            msg = "container run timed out: " + msg
        reasons.append("runner failure: " + msg)
    if runner_env:
        if runner_env.get("RUNNER_STATUS") != "ok":
            detail = runner_env.get("RUNNER_FAIL_REASON", "runner reported non-ok status")
            reasons.append(f"runner status {runner_env.get('RUNNER_STATUS')!r}: {detail}")
        if runner_env.get("RUNNER_SCHEMA_VERSION") != "1":
            reasons.append("runner.env: unsupported RUNNER_SCHEMA_VERSION")

    artifact = dict(config["artifact"])
    # Cross-check container-computed artifact hashes against host-computed facts.
    hash_pairs = (
        ("ARTIFACT_POSTGRES_SHA256", "postgres_sha256"),
        ("ARTIFACT_INITDB_SHA256", "initdb_sha256"),
        ("ARTIFACT_PSQL_SHA256", "psql_sha256"),
        ("ARTIFACT_SHARE_BKI_SHA256", "share_postgres_bki_sha256"),
    )
    if runner_env:
        bins = artifact.get("binaries") or {}
        for env_key, art_key in hash_pairs:
            rv = runner_env.get(env_key, "")
            hv = str(bins.get(art_key, ""))
            if rv and hv and rv != hv:
                reasons.append(f"artifact hash mismatch for {env_key}: container {rv} != host {hv}")

    report: Dict[str, Any] = {
        "schema_version": 1,
        "report_type": REPORT_TYPE,
        "gate": {"name": "bench-gate", "version": "1.0"},
        "run": {
            "run_id": config.get("run_id", "unknown"),
            "generated_at_utc": config.get("generated_at_utc", ""),
            "status": "pass",
            "reasons": [],
            "warnings": [],
        },
        "source": config["source"],
        "artifact": artifact,
        "environment": {
            "host": config["host"],
            "image": config["image"],
            "container": {
                "arch": runner_env.get("CONTAINER_ARCH", "unknown"),
                "kernel": runner_env.get("CONTAINER_KERNEL", "unknown"),
                "os": runner_env.get("CONTAINER_OS", "unknown"),
                "cpu_count": runner_env.get("CONTAINER_CPU_COUNT", "unknown"),
                "cpu_model": runner_env.get("CONTAINER_CPU_MODEL", "unknown"),
                "memory_total": runner_env.get("CONTAINER_MEMORY_TOTAL", "unknown"),
                "cgroup_cpu_max": runner_env.get("CGROUP_CPU_MAX", "unknown"),
                "cgroup_memory_max": runner_env.get("CGROUP_MEMORY_MAX", "unknown"),
                "cgroup_memory_peak_bytes": runner_env.get("CGROUP_MEMORY_PEAK_BYTES", "unknown"),
                "ulimit_stack_kb": runner_env.get("ULIMIT_STACK_KB", "unknown"),
            },
            "server": {
                "version": runner_env.get("SERVER_VERSION", ""),
                "psql_version": runner_env.get("PSQL_VERSION", ""),
                "pgbench_version": runner_env.get("PGBENCH_VERSION", ""),
                "pid": runner_env.get("SERVER_PID", ""),
                "uptime_seconds": runner_env.get("SERVER_UPTIME_SECONDS", "unknown"),
                "rss_vmhwm_kb": runner_env.get("SERVER_RSS_VMHWM_KB", "unknown"),
                "rss_vmrss_kb": runner_env.get("SERVER_RSS_VMRSS_KB", "unknown"),
                "threads": runner_env.get("SERVER_THREADS", "unknown"),
            },
            "runner": {
                "finished_at_utc": runner_env.get("RUNNER_FINISHED_AT_UTC", ""),
                "wall_seconds": runner_env.get("RUNNER_WALL_SECONDS", "unknown"),
                "requested_iterations": runner_env.get("RUNNER_REQUESTED_ITERATIONS", ""),
                "requested_warmup": runner_env.get("RUNNER_REQUESTED_WARMUP", ""),
                "requested_scale": runner_env.get("RUNNER_REQUESTED_SCALE", ""),
                "requested_seed": runner_env.get("RUNNER_REQUESTED_SEED", ""),
                "requested_transactions": runner_env.get("RUNNER_REQUESTED_TRANSACTIONS", ""),
            },
        },
        "config": config["config"],
        "expected_queries": expected,
        "correctness": {
            "ok": True,
            "fixture": {
                "expected": expected["fixture"],
                "observed": {},
                "ok": True,
            },
            "queries": {},
            "client_errors": 0,
            "failed_transactions": None,
        },
        "workloads": {},
        "comparison": {
            "baseline": {
                "provided": False,
                "required": bool(config.get("baseline_required", False)),
                "path": config.get("baseline_path_basename", ""),
                "comparable": False,
                "incomparable_reasons": [],
                "checksums_ok": False,
            },
            "thresholds": config["comparison"],
            "results": [],
            "regressions": [],
            "enforced_failures": [],
            "ok": True,
        },
        "artifacts": {"report_json": "report.json", "report_markdown": "report.md", "raw_dir": "raw"},
    }
    if not runner_env or runner_env.get("RUNNER_STATUS") != "ok" or failure_env:
        # Still attempt workload validation if raw dirs exist for diagnostics,
        # but the run already fails closed on runner status.
        pass
    workloads: Dict[str, Any] = {}
    run_cfg = config["config"]
    for wname, storage in ANALYTICS_WORKLOADS:
        wl, qc, wreasons, wwarnings = evaluate_analytics_workload(
            raw, wname, storage, expected, Path(config["expected_results_dir"]), run_cfg, noise_cv
        )
        reasons.extend(wreasons)
        warnings.extend(wwarnings)
        if wl is not None:
            workloads[wname] = wl
        else:
            workloads[wname] = {"suite": "analytics", "storage": storage, "status": "error"}
        report["correctness"]["queries"][wname] = qc.get("queries", {})
        if "fixture_observed" in qc:
            report["correctness"]["fixture"]["observed"][wname] = qc["fixture_observed"]
        if "workload_error" in qc:
            report["correctness"]["queries"][wname] = {"error": qc["workload_error"]}
        else:
            report["correctness"]["queries"][wname] = qc.get("queries", {})
    oltp_wl, oltp_qc, oreasons, owarnings = evaluate_oltp_workload(raw, expected, run_cfg, noise_cv)
    reasons.extend(oreasons)
    warnings.extend(owarnings)
    if oltp_wl is not None:
        workloads[OLTP_WORKLOAD] = oltp_wl
        report["correctness"]["failed_transactions"] = oltp_wl.get("failed_transactions")
    else:
        workloads[OLTP_WORKLOAD] = {"workload": "pgbench:tpcb-like", "status": "error"}
        if "workload_error" in oltp_qc:
            report["correctness"]["queries"][OLTP_WORKLOAD] = {"error": oltp_qc["workload_error"]}
        else:
            report["correctness"]["queries"][OLTP_WORKLOAD] = {"failed_transactions": oltp_qc.get("failed_transactions")}
    report["workloads"] = workloads
    fixture_ok = True
    obs_fixture = report["correctness"]["fixture"]["observed"]
    for wname, _storage in ANALYTICS_WORKLOADS:
        obs = obs_fixture.get(wname) or {}
        if obs.get("events") != expected["fixture"]["events_rows"] or obs.get("tenants") != expected["fixture"]["tenants_rows"]:
            fixture_ok = False
    report["correctness"]["fixture"]["ok"] = fixture_ok
    correctness_ok = fixture_ok and all(w.get("status") == "ok" for w in workloads.values())
    report["correctness"]["ok"] = correctness_ok

    # Baseline validation + comparison (always fail-closed on format/checksum).
    baseline_path_raw = config.get("baseline_path")
    if baseline_path_raw:
        baseline_path = Path(baseline_path_raw)
        baseline: Optional[Dict[str, Any]] = None
        try:
            baseline = read_json(baseline_path, "baseline")
        except GateError as exc:
            reasons.append(str(exc))
            report["comparison"]["baseline"].update({"provided": True, "validation_error": str(exc)})
        if baseline is not None:
            berrors = validate_baseline_basic(baseline, expected)
            if berrors:
                reasons.extend(berrors)
                report["comparison"]["baseline"].update({"provided": True, "validation_error": "; ".join(berrors)})
            else:
                # Cross-check observed query digests against baseline digests.
                checksums_ok = True
                for wname, _storage in ANALYTICS_WORKLOADS:
                    wrep = report["workloads"].get(wname) or {}
                    qmap = wrep.get("queries") or {}
                    bq = ((baseline.get("metrics") or {}).get(wname) or {}).get("queries") or {}
                    for qname in expected_query_names(expected):
                        b_digest = (bq.get(qname) or {}).get("result_sha256", expected["queries"][qname]["result_sha256"])
                        c_digest = (qmap.get(qname) or {}).get("result_sha256")
                        if c_digest is not None and c_digest != b_digest:
                            checksums_ok = False
                            reasons.append(f"baseline checksum mismatch for {wname}/{qname}")
                report["comparison"]["baseline"]["checksums_ok"] = checksums_ok
                comparison, creasons, cwarnings = compare_performance(report, baseline, config)
                reasons.extend(creasons)
                warnings.extend(cwarnings)
                report["comparison"] = comparison
                report["comparison"]["baseline"]["provided"] = True
                report["comparison"]["baseline"]["name"] = baseline.get("name", "")
                report["comparison"]["baseline"]["path"] = config.get("baseline_path_basename", "")
                report["comparison"]["baseline"]["required"] = bool(config.get("baseline_required", False))
    elif config.get("baseline_required"):
        reasons.append("baseline required (--require-baseline) but no --baseline file was provided")

    # Deduplicate reasons while preserving order.
    seen = set()
    deduped: List[str] = []
    for msg in reasons:
        if msg not in seen:
            seen.add(msg)
            deduped.append(msg)
    wseen = set()
    wdeduped: List[str] = []
    for msg in warnings:
        if msg not in wseen:
            wseen.add(msg)
            wdeduped.append(msg)
    report["run"]["reasons"] = deduped
    report["run"]["warnings"] = wdeduped
    report["run"]["status"] = "pass" if not deduped else "fail"
    report["comparison"]["ok"] = not any(
        msg.startswith("performance regression") or "baseline:" in msg or "baseline " in msg or "baseline required" in msg
        for msg in deduped
    ) and len(report["comparison"].get("enforced_failures", [])) == 0
    if not report["comparison"].get("baseline", {}).get("provided"):
        report["comparison"]["ok"] = not any("baseline" in msg for msg in deduped)
    return report


def render_markdown(report: Dict[str, Any]) -> str:
    run = report["run"]
    env = report["environment"]
    container = env["container"]
    server = env["server"]
    image = env["image"]
    lines: List[str] = []
    lines.append("# pgrust benchmark gate report")
    lines.append("")
    lines.append(f"- Status: **{run['status'].upper()}**")
    lines.append(f"- Run ID: `{run['run_id']}`")
    lines.append(f"- Generated: `{run['generated_at_utc']}`")
    lines.append(f"- Report type: `{report['report_type']}`")
    lines.append("")
    lines.append("## Environment and artifact")
    lines.append("")
    lines.append(f"- Source commit: `{report['source'].get('commit', 'unknown')}` (dirty tracked files: `{report['source'].get('dirty_tracked_files')}`)")
    lines.append(f"- Artifact primary SHA-256: `{report['artifact'].get('primary_sha256', 'unknown')}` (kind: `{report['artifact'].get('kind', 'unknown')}`)")
    bins = report["artifact"].get("binaries") or {}
    if bins.get("postgres_sha256"):
        lines.append(f"- Artifact postgres SHA-256: `{bins.get('postgres_sha256')}`")
    build_commit = (report["artifact"].get("build_info") or {}).get("commit") if isinstance(report["artifact"].get("build_info"), dict) else None
    if build_commit:
        lines.append(f"- Artifact BUILD_INFO commit: `{build_commit}`")
    lines.append(f"- Docker image: `{image.get('ref', 'unknown')}`")
    lines.append(f"- Container: arch `{container.get('arch')}`, kernel `{container.get('kernel')}`, OS `{container.get('os')}`, CPUs `{container.get('cpu_count')}`, cgroup cpu.max `{container.get('cgroup_cpu_max')}`")
    lines.append(f"- Server: `{server.get('version', '')}`")
    lines.append(f"- Client tools: `{server.get('psql_version', '')}` / `{server.get('pgbench_version', '')}`")
    lines.append(f"- Server peak RSS (VmHWM): `{server.get('rss_vmhwm_kb')}` kB; cgroup memory.peak: `{container.get('cgroup_memory_peak_bytes')}` bytes")
    lines.append(f"- Workload config: iterations `{report['config'].get('iterations')}`, warmup `{report['config'].get('warmup')}`, scale `{report['config'].get('scale')}`, seed `{report['config'].get('seed')}`, transactions `{report['config'].get('transactions_per_client')}`")
    lines.append("")
    if run["reasons"]:
        lines.append("## Failures")
        lines.append("")
        for msg in run["reasons"]:
            lines.append(f"- FAIL: {msg}")
        lines.append("")
    if run["warnings"]:
        lines.append("## Warnings")
        lines.append("")
        for msg in run["warnings"]:
            lines.append(f"- WARN: {msg}")
        lines.append("")
    lines.append("## Correctness")
    lines.append("")
    corr = report["correctness"]
    lines.append(f"- Correctness gate: `{'ok' if corr.get('ok') else 'FAILED'}`")
    lines.append(f"- Fixture row counts: `{json.dumps(corr.get('fixture', {}).get('observed', {}), sort_keys=True)}`")
    lines.append(f"- Client errors: `{corr.get('client_errors')}`; failed transactions: `{corr.get('failed_transactions')}`")
    lines.append("")
    lines.append("| Workload | Query | Rows | SHA-256 | Digest ok | Timed output ok |")
    lines.append("|---|---|---:|---|---|---|")
    for wname, _storage in ANALYTICS_WORKLOADS:
        qmap = corr.get("queries", {}).get(wname) or {}
        for qname in sorted(qmap.keys()):
            q = qmap[qname]
            if not isinstance(q, dict) or "expected_sha256" not in q:
                continue
            lines.append(
                f"| {wname} | `{qname}` | {q.get('observed_rows', '?')} | `{str(q.get('observed_sha256', ''))[:16]}...` | {q.get('digest_ok')} | {q.get('timed_output_ok')} |"
            )
    lines.append("")
    lines.append("## Latency and throughput (client-observed wall time)")
    lines.append("")
    for wname, _storage in ANALYTICS_WORKLOADS:
        wl = report["workloads"].get(wname) or {}
        lines.append(f"### {wname} (`{wl.get('status')}`, {wl.get('queries_per_second', 0)} queries/s aggregate)")
        lines.append("")
        lines.append("| Query | min ms | avg ms | p50 ms | p95 ms | p99 ms | max ms | stdev | CV % | q/s (avg) |")
        lines.append("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
        qmap = wl.get("queries") or {}
        for qname in sorted(qmap.keys()):
            q = qmap[qname]
            lines.append(
                f"| `{qname}` | {q.get('min')} | {q.get('avg')} | {q.get('p50')} | {q.get('p95')} | {q.get('p99')} | {q.get('max')} | {q.get('stdev')} | {q.get('cv_pct')} | {q.get('throughput_qps_avg')} |"
            )
        lines.append("")
    oltp = report["workloads"].get(OLTP_WORKLOAD) or {}
    lines.append(f"### oltp (`{oltp.get('status')}`, failed transactions {oltp.get('failed_transactions')})")
    lines.append("")
    lines.append("| Metric | unit | min | avg | p50 | p95 | p99 | max | stdev | CV % |")
    lines.append("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|")
    for key in ("throughput_tps", "latency_avg_ms", "latency_p50_ms", "latency_p95_ms", "latency_p99_ms"):
        b = oltp.get(key) or {}
        lines.append(
            f"| `{key}` | {b.get('unit', '')} | {b.get('min')} | {b.get('avg')} | {b.get('p50')} | {b.get('p95')} | {b.get('p99')} | {b.get('max')} | {b.get('stdev')} | {b.get('cv_pct')} |"
        )
    lines.append("")
    comp = report.get("comparison") or {}
    bl = comp.get("baseline") or {}
    lines.append("## Baseline comparison")
    lines.append("")
    if not bl.get("provided"):
        lines.append("- No baseline supplied (correctness/completeness/report-only gate).")
    else:
        lines.append(f"- Baseline: `{bl.get('name', '')}` ({bl.get('kind', '')}), comparable hardware: `{bl.get('comparable')}`, checksums ok: `{bl.get('checksums_ok')}`")
        if bl.get("incomparable_reasons"):
            lines.append("- Incomparable reasons: " + "; ".join(bl["incomparable_reasons"]))
        lines.append(f"- Thresholds: {json.dumps(comp.get('thresholds', {}), sort_keys=True)}")
        if comp.get("regressions"):
            lines.append(f"- Regressions detected: {len(comp['regressions'])} (enforced failures: {len(comp.get('enforced_failures', []))})")
            for reg in comp["regressions"]:
                lines.append(
                    f"  - {reg['workload']}/{reg['metric']}.{reg['stat']}: {reg['delta_pct']}% ({reg['verdict']}), baseline {reg['baseline']} vs candidate {reg['candidate']}"
                )
        else:
            lines.append("- No performance regressions exceeded thresholds (or comparisons were noisy/incomparable and skipped).")
    lines.append("")
    lines.append("## Limits")
    lines.append("")
    lines.append("- This is the small synthetic `benchmarks/queries` fixture + official pgbench tpcb-like scale 1; it is NOT ClickBench, TPC-H/TPC-DS/TPC-C, or a production SLA.")
    lines.append("- Local baselines are advisory `local-observed-reference` evidence on a shared host, not universal thresholds; enforce regressions only on a dedicated pinned runner.")
    lines.append("- Client-observed psql wall time includes client overhead; sub-millisecond/unstable samples (CV > threshold) are reported and skipped for regression gating.")
    lines.append("")
    return "\n".join(lines)


def emit_baseline(report: Dict[str, Any], name: str, notes: str) -> Dict[str, Any]:
    if report.get("run", {}).get("status") != "pass":
        raise GateError("refusing to emit baseline from a failed report")
    corr = report["correctness"]
    if not corr.get("ok"):
        raise GateError("refusing to emit baseline from a report with failed correctness")
    fixture_expected = corr["fixture"]["expected"]
    reference_queries = report["workloads"]["analytics_columnar"]["queries"]
    qmeta = {
        q: {
            "result_sha256": reference_queries[q]["result_sha256"],
            "rows": reference_queries[q]["rows"],
        }
        for q in sorted(reference_queries.keys())
    }
    metrics: Dict[str, Any] = {}
    for wname, _storage in ANALYTICS_WORKLOADS:
        wl = report["workloads"][wname]
        qmap = {}
        for q in sorted(wl.get("queries", {}).keys()):
            entry = wl["queries"][q]
            qmap[q] = {
                "unit": entry["unit"],
                "samples": entry["samples"],
                "min": entry["min"],
                "avg": entry["avg"],
                "p50": entry["p50"],
                "p95": entry["p95"],
                "p99": entry["p99"],
                "max": entry["max"],
                "stdev": entry["stdev"],
                "cv_pct": entry["cv_pct"],
                "noisy": entry["noisy"],
                "throughput_qps_avg": entry["throughput_qps_avg"],
                "result_sha256": entry["result_sha256"],
                "rows": entry["rows"],
            }
        metrics[wname] = {
            "queries": qmap,
            "queries_per_second": wl.get("queries_per_second", 0.0),
        }
    oltp = report["workloads"][OLTP_WORKLOAD]
    oltp_metrics = {}
    for key in ("throughput_tps", "latency_avg_ms", "latency_p50_ms", "latency_p95_ms", "latency_p99_ms"):
        block = oltp[key]
        oltp_metrics[key] = {
            "unit": block["unit"],
            "samples": block["samples"],
            "min": block["min"],
            "avg": block["avg"],
            "p50": block["p50"],
            "p95": block["p95"],
            "p99": block["p99"],
            "max": block["max"],
            "stdev": block["stdev"],
            "cv_pct": block["cv_pct"],
            "noisy": block["noisy"],
        }
    env = report["environment"]
    container = env["container"]
    artifact = report["artifact"]
    build_info = artifact.get("build_info") if isinstance(artifact.get("build_info"), dict) else {}
    baseline = {
        "schema_version": 1,
        "kind": BASELINE_KIND,
        "name": name,
        "status": "local-observed-reference",
        "notes": notes,
        "environment": {
            "container_arch": container.get("arch"),
            "container_kernel": container.get("kernel"),
            "container_cpu_count": container.get("cpu_count"),
            "container_cpu_model": container.get("cpu_model"),
            "docker_image_ref": env["image"].get("ref"),
            "artifact_primary_sha256": artifact.get("primary_sha256"),
            "artifact_build_commit": build_info.get("commit", ""),
            "artifact_tarball_sha256": artifact.get("tarball_sha256"),
            "host_arch": env["host"].get("machine"),
            "host_cpu_model": env["host"].get("cpu_model"),
        },
        "workload": {
            "name": report["config"].get("workload_name", "w11-synthetic-smoke-v1"),
            "scale": report["config"].get("scale"),
            "seed": report["config"].get("seed"),
            "iterations": report["config"].get("iterations"),
            "warmup": report["config"].get("warmup"),
            "transactions_per_client": report["config"].get("transactions_per_client"),
            "fixture": fixture_expected,
            "queries": qmeta,
            "workloads": list(WORKLOAD_NAMES),
        },
        "thresholds": {
            "max_regression_pct": 25.0,
            "latency_floor_ms": 1.0,
            "p95_floor_ms": 2.0,
            "throughput_floor_tps": 100.0,
            "noise_cv_pct": 10.0,
            "default_enforcement": "report-only; use --enforce-regression on a dedicated runner",
        },
        "metrics": dict(metrics, oltp=oltp_metrics),
    }
    return baseline


def cmd_check_assets(args: argparse.Namespace) -> int:
    errors: List[str] = []
    expected = validate_expected_checksums(errors, Path(args.expected_checksums), Path(args.expected_dir))
    if args.baseline:
        bpath = Path(args.baseline)
        if not bpath.is_file():
            errors.append(f"baseline: missing file {args.baseline}")
        else:
            try:
                baseline = read_json(bpath, "baseline")
                if expected is not None:
                    errors.extend(validate_baseline_basic(baseline, expected))
            except GateError as exc:
                errors.append(str(exc))
    elif args.require_baseline:
        errors.append("baseline required (--require-baseline) but no --baseline file was provided")
    if errors:
        for msg in errors:
            print(f"bench_gate_report: error: {msg}", file=sys.stderr)
        return 1
    print("bench_gate_report: assets OK")
    return 0


def cmd_report(args: argparse.Namespace) -> int:
    config_path = Path(args.config)
    raw = Path(args.raw_dir)
    evidence = Path(args.evidence_dir)
    try:
        config = read_json(config_path, "config")
    except GateError as exc:
        print(f"bench_gate_report: error: {exc}", file=sys.stderr)
        return 1
    if not raw.is_dir():
        print(f"bench_gate_report: error: raw dir missing: {raw}", file=sys.stderr)
        return 1
    evidence.mkdir(parents=True, exist_ok=True)
    try:
        report = build_report(raw, config)
    except GateError as exc:
        report = {
            "schema_version": 1,
            "report_type": REPORT_TYPE,
            "gate": {"name": "bench-gate", "version": "1.0"},
            "run": {
                "run_id": config.get("run_id", "unknown"),
                "generated_at_utc": config.get("generated_at_utc", ""),
                "status": "fail",
                "reasons": [str(exc)],
                "warnings": [],
            },
            "source": config.get("source", {}),
            "artifact": config.get("artifact", {}),
            "environment": {},
            "config": config.get("config", {}),
            "correctness": {"ok": False},
            "workloads": {},
            "comparison": {"ok": False},
            "artifacts": {"report_json": "report.json", "report_markdown": "report.md", "raw_dir": "raw"},
        }
    # Remove bulky duplicated expected-query payload from the JSON report.
    report.pop("expected_queries", None)
    write_json(evidence / "report.json", report)
    md = render_markdown(report)
    (evidence / "report.md").write_text(md, encoding="utf-8")
    if args.history:
        hist = Path(args.history)
        hist.parent.mkdir(parents=True, exist_ok=True)
        record = {
            "run_id": report["run"]["run_id"],
            "generated_at_utc": report["run"]["generated_at_utc"],
            "status": report["run"]["status"],
            "source_commit": (report.get("source") or {}).get("commit", "unknown"),
            "artifact_primary_sha256": (report.get("artifact") or {}).get("primary_sha256", "unknown"),
            "report_sha256": sha256_file(evidence / "report.json"),
            "reasons_count": len(report["run"]["reasons"]),
        }
        with hist.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(record, sort_keys=True) + "\n")
    print(f"bench_gate_report: {report['run']['status'].upper()} -> {evidence / 'report.json'}")
    for msg in report["run"]["reasons"]:
        print(f"bench_gate_report: FAIL: {msg}", file=sys.stderr)
    for msg in report["run"]["warnings"]:
        print(f"bench_gate_report: WARN: {msg}", file=sys.stderr)
    return 0 if report["run"]["status"] == "pass" else 1


def cmd_emit_baseline(args: argparse.Namespace) -> int:
    try:
        report = read_json(Path(args.report), "report")
        baseline = emit_baseline(report, args.name, args.notes)
    except GateError as exc:
        print(f"bench_gate_report: error: {exc}", file=sys.stderr)
        return 1
    write_json(Path(args.out), baseline)
    print(f"bench_gate_report: wrote baseline {args.out} (local-observed-reference)")
    return 0


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    p_check = sub.add_parser("check-assets", help="validate expected checksums/goldens and optional baseline")
    p_check.add_argument("--expected-checksums", required=True)
    p_check.add_argument("--expected-dir", required=True)
    p_check.add_argument("--baseline", default="")
    p_check.add_argument("--require-baseline", action="store_true")
    p_check.set_defaults(func=cmd_check_assets)

    p_report = sub.add_parser("report", help="validate raw runner output and write report.json/report.md")
    p_report.add_argument("--raw-dir", required=True)
    p_report.add_argument("--evidence-dir", required=True)
    p_report.add_argument("--config", required=True)
    p_report.add_argument("--history", default="")
    p_report.set_defaults(func=cmd_report)

    p_emit = sub.add_parser("emit-baseline", help="emit a baseline JSON from a passing report")
    p_emit.add_argument("--report", required=True)
    p_emit.add_argument("--out", required=True)
    p_emit.add_argument("--name", required=True)
    p_emit.add_argument("--notes", default="")
    p_emit.set_defaults(func=cmd_emit_baseline)

    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except GateError as exc:
        print(f"bench_gate_report: error: {exc}", file=sys.stderr)
        sys.exit(1)
