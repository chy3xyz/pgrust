#!/usr/bin/env python3
"""Analyze connection_soak.sh CSV samples and write a summary JSON.

Stdlib only. The analyzer computes:

  * baseline / peak / end RSS (and PSS when present),
  * steady-state (hold phase) RSS and MB-per-connection estimate,
  * linear RSS slope over the hold phase (MB/hour, R^2),
  * sample cadence (expected interval from --metadata sample_interval_s or
    --expected-sample-interval; missed intervals above --max-missed-intervals
    fail sample_cadence, excluding the final post-workload sample),
  * client errors / admission timeouts / query cancels when recorded,
  * pass/fail against configurable thresholds.

Exit codes: 0 pass, 1 threshold/validation failure, 2 usage/input error.
"""

from __future__ import annotations

import argparse
import csv
import datetime
import json
import math
import os
import statistics
import sys
import tempfile

SCHEMA = "pgrust-soak-summary/1"

REQUIRED_COLUMNS = ("elapsed_s", "phase", "rss_kb")

# Columns parsed as numbers when present. Counts are converted to ints when
# they are whole numbers; measurements stay floats.
NUMERIC_COLUMNS = (
    "epoch",
    "elapsed_s",
    "target_idle",
    "target_active",
    "target_conns",
    "server_processes",
    "server_alive",
    "rss_kb",
    "pss_kb",
    "threads",
    "conns_total",
    "conns_active",
    "conns_idle",
    "conns_idle_in_tx",
    "conns_admission_waiting",
    "admission_active",
    "admission_waiters",
    "admission_total_waits",
    "admission_total_wait_ms",
    "connqueue_queued",
    "connqueue_total_queued",
    "connqueue_served",
    "connqueue_timeouts",
    "connqueue_hangups",
    "activity_ok",
    "admission_stats_ok",
    "errors_delta",
    "errors_total",
    "timeouts_delta",
    "timeouts_total",
    "sampler_errors_total",
    "server_errors_total",
    "query_cancels_total",
    "disk_used_kb",
    "disk_avail_kb",
    "disk_used_pct",
    "data_dir_kb",
)

INT_COLUMNS = {
    "epoch",
    "target_idle",
    "target_active",
    "target_conns",
    "server_processes",
    "server_alive",
    "rss_kb",
    "pss_kb",
    "threads",
    "conns_total",
    "conns_active",
    "conns_idle",
    "conns_idle_in_tx",
    "conns_admission_waiting",
    "admission_active",
    "admission_waiters",
    "admission_total_waits",
    "admission_total_wait_ms",
    "connqueue_queued",
    "connqueue_total_queued",
    "connqueue_served",
    "connqueue_timeouts",
    "connqueue_hangups",
    "activity_ok",
    "admission_stats_ok",
    "errors_delta",
    "errors_total",
    "timeouts_delta",
    "timeouts_total",
    "sampler_errors_total",
    "server_errors_total",
    "query_cancels_total",
    "disk_used_kb",
    "disk_avail_kb",
    "data_dir_kb",
}


def _to_number(value):
    """Parse a CSV field as a finite number; empty/NA/None -> None."""
    if value is None:
        return None
    if isinstance(value, bool):
        return float(value)
    if isinstance(value, (int, float)):
        if isinstance(value, float) and (math.isnan(value) or math.isinf(value)):
            return None
        return float(value)
    text = str(value).strip()
    if not text or text.lower() in ("na", "n/a", "none", "null", "nan", "-"):
        return None
    try:
        number = float(text)
    except ValueError:
        return None
    if math.isnan(number) or math.isinf(number):
        return None
    return number


def _normalize_value(column, raw):
    number = _to_number(raw)
    if number is None:
        return None
    if column in INT_COLUMNS and number == int(number):
        return int(number)
    return number


def _fmt(value, digits=3):
    if value is None:
        return "n/a"
    if isinstance(value, str):
        return value
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        return f"{value:.{digits}f}"
    return str(value)


def _round(value, digits=4):
    if value is None:
        return None
    rounded = round(float(value), digits)
    if rounded == 0.0:
        return 0.0
    return rounded


def read_samples(path):
    with open(path, "r", encoding="utf-8", newline="") as handle:
        reader = csv.DictReader(handle)
        if reader.fieldnames is None:
            raise ValueError("CSV has no header row")
        missing = [c for c in REQUIRED_COLUMNS if c not in reader.fieldnames]
        if missing:
            raise ValueError(f"CSV is missing required columns: {', '.join(missing)}")
        rows = []
        first_epoch = None
        for index, raw_row in enumerate(reader):
            row = dict(raw_row)
            for column in NUMERIC_COLUMNS:
                if column in raw_row:
                    row[column] = _normalize_value(column, raw_row.get(column))
                else:
                    row[column] = None
            if row.get("epoch") is not None and first_epoch is None:
                first_epoch = row["epoch"]
            if row.get("elapsed_s") is None:
                if row.get("epoch") is not None and first_epoch is not None:
                    row["elapsed_s"] = row["epoch"] - first_epoch
                else:
                    row["elapsed_s"] = index
            row["phase"] = (row.get("phase") or "").strip().lower()
            row["_row"] = index + 2  # 1-based file line (header is line 1)
            rows.append(row)
    return rows


def _last_non_null(rows, column):
    value = None
    for row in rows:
        if row.get(column) is not None:
            value = row[column]
    return value


def _sample_summary(row):
    if row is None:
        return None
    rss_kb = row.get("rss_kb")
    return {
        "timestamp": row.get("timestamp"),
        "elapsed_s": row.get("elapsed_s"),
        "phase": row.get("phase"),
        "rss_kb": rss_kb,
        "rss_mb": _round(rss_kb / 1024.0, 4) if rss_kb is not None else None,
        "pss_kb": row.get("pss_kb"),
        "pss_mb": _round(row["pss_kb"] / 1024.0, 4) if row.get("pss_kb") is not None else None,
        "threads": row.get("threads"),
        "server_processes": row.get("server_processes"),
        "server_alive": row.get("server_alive"),
        "conns_total": row.get("conns_total"),
        "conns_active": row.get("conns_active"),
        "conns_idle": row.get("conns_idle"),
        "conns_admission_waiting": row.get("conns_admission_waiting"),
        "admission_active": row.get("admission_active"),
        "admission_waiters": row.get("admission_waiters"),
        "connqueue_queued": row.get("connqueue_queued"),
        "connqueue_timeouts": row.get("connqueue_timeouts"),
        "errors_total": row.get("errors_total"),
    }


def linear_slope(points):
    """OLS fit of RSS (MB) against elapsed hours.

    points: list of (elapsed_seconds, rss_kb).
    Returns (slope_mb_per_hour, r2, n) or None when fewer than two distinct
    elapsed times are available.
    """
    if len(points) < 2:
        return None
    xs = [float(t) / 3600.0 for t, _ in points]
    ys = [float(kb) / 1024.0 for _, kb in points]
    n = len(points)
    mean_x = sum(xs) / n
    mean_y = sum(ys) / n
    sxx = sum((x - mean_x) ** 2 for x in xs)
    if sxx <= 0.0:
        return None
    sxy = sum((x - mean_x) * (y - mean_y) for x, y in zip(xs, ys))
    slope = sxy / sxx
    intercept = mean_y - slope * mean_x
    ss_tot = sum((y - mean_y) ** 2 for y in ys)
    ss_res = sum((y - (intercept + slope * x)) ** 2 for x, y in zip(xs, ys))
    if ss_tot <= 0.0:
        r2 = 1.0
    else:
        r2 = 1.0 - (ss_res / ss_tot)
    return slope, r2, n


def _positive_number(value):
    number = _to_number(value)
    if number is None or number <= 0:
        return None
    return number


def _derive_expected_interval(expected_sample_interval, metadata):
    """Resolve the expected sample interval (explicit arg > metadata)."""
    if expected_sample_interval is not None:
        explicit = _positive_number(expected_sample_interval)
        if explicit is not None:
            return explicit, "arg"
    if isinstance(metadata, dict):
        from_meta = _positive_number(metadata.get("sample_interval_s"))
        if from_meta is not None:
            return from_meta, "metadata"
    return None, "missing"


def analyze(rows, target_conns_override=None, max_mb_per_conn=1.0,
            max_slope_mb_per_hour=1.0, max_errors=0, max_timeouts=0,
            metadata=None, expected_sample_interval=None,
            max_missed_intervals=0):
    if not rows:
        raise ValueError("CSV contains no data rows")

    rss_rows = [r for r in rows if r.get("rss_kb") is not None and r["rss_kb"] >= 0]
    if not rss_rows:
        raise ValueError("CSV contains no valid rss_kb samples")

    notes = []

    baseline_row = next((r for r in rss_rows if r.get("phase") == "baseline"), None)
    if baseline_row is None:
        baseline_row = rss_rows[0]
        notes.append("no baseline-phase sample found; using the first RSS sample as baseline")

    peak_row = max(rss_rows, key=lambda r: r["rss_kb"])
    end_row = rss_rows[-1]

    hold_rows = [r for r in rss_rows if r.get("phase") == "hold"]
    load_rows = [r for r in rss_rows if r.get("phase") not in ("baseline", "post")]
    if hold_rows:
        steady_rows = hold_rows
        steady_basis = "hold"
    elif load_rows:
        steady_rows = load_rows
        steady_basis = "load"
    else:
        steady_rows = rss_rows
        steady_basis = "all"

    slope_rows = hold_rows if len(hold_rows) >= 2 else load_rows if len(load_rows) >= 2 else rss_rows
    if len(hold_rows) >= 2:
        slope_basis = "hold"
    elif len(load_rows) >= 2:
        slope_basis = "load"
    else:
        slope_basis = "all"

    baseline_kb = baseline_row["rss_kb"]
    peak_kb = peak_row["rss_kb"]
    end_kb = end_row["rss_kb"]
    steady_kb = statistics.median([r["rss_kb"] for r in steady_rows])

    target_conns = target_conns_override
    if target_conns is None or target_conns <= 0:
        last_target = _last_non_null(rows, "target_conns")
        if last_target is not None and last_target > 0:
            target_conns = int(last_target)
        else:
            idle = _last_non_null(rows, "target_idle") or 0
            active = _last_non_null(rows, "target_active") or 0
            if idle + active > 0:
                target_conns = int(idle + active)
    if target_conns is not None and target_conns <= 0:
        target_conns = None

    delta_steady_kb = max(0.0, float(steady_kb) - float(baseline_kb))
    delta_peak_kb = max(0.0, float(peak_kb) - float(baseline_kb))
    mb_per_conn = None
    mb_per_conn_peak = None
    if target_conns:
        mb_per_conn = delta_steady_kb / 1024.0 / float(target_conns)
        mb_per_conn_peak = delta_peak_kb / 1024.0 / float(target_conns)
    else:
        notes.append("target connection count is unknown/zero; MB-per-connection could not be computed")

    slope_points = [(r["elapsed_s"], r["rss_kb"]) for r in slope_rows
                    if r.get("elapsed_s") is not None]
    slope_result = linear_slope(slope_points)
    if slope_result is None:
        slope_mb_per_hour = None
        slope_mb_per_day = None
        slope_r2 = None
        slope_n = len(slope_points)
        notes.append("insufficient distinct elapsed samples for a linear RSS slope")
    else:
        slope_mb_per_hour, slope_r2, slope_n = slope_result
        slope_mb_per_day = slope_mb_per_hour * 24.0

    # Optional stats availability notes.
    if not any(r.get("pss_kb") is not None for r in rows):
        notes.append("PSS not available in CSV (macOS or unreadable smaps_rollup); RSS only")
    admission_ok_values = [r.get("admission_stats_ok") for r in rows if r.get("admission_stats_ok") is not None]
    if not admission_ok_values or not any(v > 0 for v in admission_ok_values):
        notes.append("admission stats unavailable (C PostgreSQL or pgrust command not present); admission/queue columns empty")
    activity_ok_values = [r.get("activity_ok") for r in rows if r.get("activity_ok") is not None]
    if not activity_ok_values or not any(v > 0 for v in activity_ok_values):
        notes.append("pg_stat_activity sampling unavailable; connection counts empty")
    if not any(r.get("server_errors_total") is not None for r in rows):
        notes.append("server log not sampled (--server-log not provided); query cancel/server error counts unavailable")

    errors_total = _last_non_null(rows, "errors_total")
    if errors_total is None:
        deltas = [r.get("errors_delta") for r in rows if r.get("errors_delta") is not None]
        errors_total = sum(deltas) if deltas else 0
    timeouts_total = _last_non_null(rows, "timeouts_total")
    if timeouts_total is None:
        timeouts_total = 0
    sampler_errors_total = _last_non_null(rows, "sampler_errors_total") or 0
    server_errors_total = _last_non_null(rows, "server_errors_total")
    query_cancels_total = _last_non_null(rows, "query_cancels_total")

    alive_values = [r.get("server_alive") for r in rows if r.get("server_alive") is not None]
    server_alive_ok = not any(v == 0 for v in alive_values)
    if not alive_values:
        notes.append("server_alive column missing; server liveness assumed from RSS samples")

    rss_sample_count = len(rss_rows)
    checks = []

    expected_interval, expected_source = _derive_expected_interval(
        expected_sample_interval, metadata
    )
    cadence_elapsed = []
    cadence_non_monotonic = 0
    for row in rows:
        if row.get("phase") == "post":
            # The post sample is taken after workload shutdown/grace and is not
            # part of the continuous soak cadence (same policy as bounded CI).
            continue
        elapsed = _to_number(row.get("elapsed_s"))
        if elapsed is not None:
            cadence_elapsed.append(elapsed)

    cadence = {
        "expected_interval_s": _round(expected_interval, 4) if expected_interval is not None else None,
        "max_gap_s": None,
        "missed_intervals": None,
        "gap_count": None,
        "row_count": len(rows),
        "elapsed_row_count": len(cadence_elapsed),
        "allowed_missed_intervals": max_missed_intervals,
        "expected_interval_source": expected_source,
    }
    if len(cadence_elapsed) >= 2:
        deltas = [b - a for a, b in zip(cadence_elapsed, cadence_elapsed[1:])]
        cadence_non_monotonic = sum(1 for delta in deltas if delta < 0)
        nonneg_gaps = [delta for delta in deltas if delta >= 0]
        max_gap = max(nonneg_gaps) if nonneg_gaps else 0.0
        cadence["max_gap_s"] = round(max_gap, 3)
        if expected_interval is not None:
            missed_by_gap = [
                max(0, int(round(gap / expected_interval)) - 1)
                for gap in nonneg_gaps
            ]
            cadence["missed_intervals"] = sum(missed_by_gap)
            cadence["gap_count"] = sum(1 for missed in missed_by_gap if missed > 0)

    cadence_passed = False
    cadence_detail = ""
    if len(cadence_elapsed) < 2:
        cadence_detail = (
            "insufficient elapsed samples for cadence check "
            f"(need >=2 non-post rows, got {len(cadence_elapsed)})"
        )
        notes.append("sample cadence not verified: " + cadence_detail)
    elif expected_interval is None:
        cadence_detail = (
            "missing expected sample interval (provide --expected-sample-interval "
            "or metadata sample_interval_s)"
        )
        notes.append("sample cadence not verified: " + cadence_detail)
    elif cadence_non_monotonic > 0:
        cadence_detail = (
            f"non-monotonic elapsed_s in {cadence_non_monotonic} adjacent sample pair(s)"
        )
        notes.append("sample cadence check failed: " + cadence_detail)
    else:
        missed = cadence["missed_intervals"]
        cadence_passed = missed <= max_missed_intervals
        cadence_detail = (
            f"rows={cadence['row_count']} elapsed_rows={len(cadence_elapsed)} "
            f"expected_interval_s={_fmt(expected_interval)} "
            f"max_gap_s={_fmt(cadence['max_gap_s'])} "
            f"missed_intervals={missed} allowed={max_missed_intervals} "
            f"gaps={cadence['gap_count']}"
        )
        if not cadence_passed:
            notes.append(
                "sample cadence gap detected: "
                f"missed_intervals={missed} exceeds allowed={max_missed_intervals} "
                f"(expected_interval_s={_fmt(expected_interval)}, "
                f"max_gap_s={_fmt(cadence['max_gap_s'])}, "
                f"gaps={cadence['gap_count']})"
            )

    checks.append({
        "name": "samples",
        "passed": rss_sample_count >= 2,
        "actual": rss_sample_count,
        "limit": 2,
        "detail": "at least two RSS samples are required to assess stability",
    })
    checks.append({
        "name": "sample_cadence",
        "passed": cadence_passed,
        "actual": cadence["missed_intervals"],
        "limit": max_missed_intervals,
        "unit": "missed intervals",
        "detail": cadence_detail,
    })
    checks.append({
        "name": "server_alive",
        "passed": server_alive_ok,
        "actual": "alive" if server_alive_ok else "exited",
        "limit": "alive",
    })
    checks.append({
        "name": "per_connection_memory",
        "passed": mb_per_conn is not None and mb_per_conn <= max_mb_per_conn,
        "actual": _round(mb_per_conn, 4),
        "limit": max_mb_per_conn,
        "unit": "MB/conn",
        "detail": "steady-state RSS delta over baseline divided by target connections",
    })
    checks.append({
        "name": "rss_slope",
        "passed": slope_mb_per_hour is not None and slope_mb_per_hour <= max_slope_mb_per_hour,
        "actual": _round(slope_mb_per_hour, 4),
        "limit": max_slope_mb_per_hour,
        "unit": "MB/hour",
        "detail": "linear RSS slope over the hold phase (or fallback rows)",
    })
    checks.append({
        "name": "errors",
        "passed": errors_total <= max_errors,
        "actual": errors_total,
        "limit": max_errors,
    })
    checks.append({
        "name": "timeouts",
        "passed": timeouts_total <= max_timeouts,
        "actual": timeouts_total,
        "limit": max_timeouts,
    })

    passed = all(check["passed"] for check in checks)
    phases = {}
    for row in rows:
        phase = row.get("phase") or "unknown"
        phases[phase] = phases.get(phase, 0) + 1
    first_elapsed = next((r["elapsed_s"] for r in rows if r.get("elapsed_s") is not None), None)
    last_elapsed = next((r["elapsed_s"] for r in reversed(rows) if r.get("elapsed_s") is not None), None)
    duration_s = None
    if first_elapsed is not None and last_elapsed is not None:
        duration_s = last_elapsed - first_elapsed

    summary = {
        "schema": SCHEMA,
        "generated_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "row_count": len(rows),
        "rss_sample_count": rss_sample_count,
        "duration_s": duration_s,
        "phases": phases,
        "baseline": _sample_summary(baseline_row),
        "peak": _sample_summary(peak_row),
        "end": _sample_summary(end_row),
        "rss": {
            "baseline_kb": baseline_kb,
            "peak_kb": peak_kb,
            "end_kb": end_kb,
            "steady_kb": steady_kb,
            "steady_phase": steady_basis,
            "baseline_mb": _round(baseline_kb / 1024.0, 4),
            "peak_mb": _round(peak_kb / 1024.0, 4),
            "end_mb": _round(end_kb / 1024.0, 4),
            "steady_mb": _round(steady_kb / 1024.0, 4),
            "delta_steady_kb": _round(delta_steady_kb, 2),
            "delta_peak_kb": _round(delta_peak_kb, 2),
            "target_conns": target_conns,
            "mb_per_conn": _round(mb_per_conn, 4),
            "mb_per_conn_peak": _round(mb_per_conn_peak, 4),
            "slope_mb_per_hour": _round(slope_mb_per_hour, 4),
            "slope_mb_per_day": _round(slope_mb_per_day, 4),
            "slope_r2": _round(slope_r2, 6),
            "slope_points": slope_n,
            "slope_basis": slope_basis,
        },
        "errors": {
            "errors_total": errors_total,
            "timeouts_total": timeouts_total,
            "sampler_errors_total": sampler_errors_total,
            "server_errors_total": server_errors_total,
            "query_cancels_total": query_cancels_total,
        },
        "thresholds": {
            "max_mb_per_conn": max_mb_per_conn,
            "max_slope_mb_per_hour": max_slope_mb_per_hour,
            "max_errors": max_errors,
            "max_timeouts": max_timeouts,
            "max_missed_intervals": max_missed_intervals,
        },
        "cadence": cadence,
        "checks": checks,
        "pass": passed,
        "notes": notes,
    }
    if metadata is not None:
        summary["metadata"] = metadata
    return summary


def print_human(summary, stream=sys.stdout):
    rss = summary["rss"]
    errors = summary["errors"]
    verdict = "PASS" if summary["pass"] else "FAIL"
    print(f"SOAK RESULT: {verdict}", file=stream)
    print(f"  rows={summary['row_count']} rss_samples={summary['rss_sample_count']} "
          f"duration_s={summary['duration_s']}", file=stream)
    print(f"  RSS baseline={_fmt(rss['baseline_mb'])} MB peak={_fmt(rss['peak_mb'])} MB "
          f"end={_fmt(rss['end_mb'])} MB steady({rss['steady_phase']})={_fmt(rss['steady_mb'])} MB",
          file=stream)
    print(f"  MB/conn={_fmt(rss['mb_per_conn'])} (peak-delta {_fmt(rss['mb_per_conn_peak'])}; "
          f"target_conns={_fmt(rss['target_conns'])})", file=stream)
    print(f"  RSS slope={_fmt(rss['slope_mb_per_hour'])} MB/h "
          f"(r2={_fmt(rss['slope_r2'], 4)}, points={rss['slope_points']}, basis={rss['slope_basis']})",
          file=stream)
    print(f"  errors={errors['errors_total']} timeouts={errors['timeouts_total']} "
          f"sampler_errors={errors['sampler_errors_total']} "
          f"server_errors={_fmt(errors['server_errors_total'])} "
          f"query_cancels={_fmt(errors['query_cancels_total'])}", file=stream)
    for check in summary["checks"]:
        mark = "PASS" if check["passed"] else "FAIL"
        unit = f" {check['unit']}" if check.get("unit") else ""
        print(f"  [{mark}] {check['name']}: actual={_fmt(check['actual'])} "
              f"limit={_fmt(check['limit'])}{unit}", file=stream)
    if summary.get("notes"):
        print("  notes:", file=stream)
        for note in summary["notes"]:
            print(f"    - {note}", file=stream)


def _write_csv(path, fieldnames, rows):
    with open(path, "w", encoding="utf-8", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=fieldnames)
        writer.writeheader()
        for row in rows:
            writer.writerow(row)


def _self_test():
    base_fields = [
        "timestamp", "epoch", "elapsed_s", "phase", "target_idle", "target_active",
        "target_conns", "server_alive", "rss_kb", "pss_kb", "threads", "conns_total",
        "conns_active", "activity_ok", "admission_stats_ok", "admission_active",
        "admission_waiters", "connqueue_queued", "connqueue_timeouts", "errors_total",
        "timeouts_total", "sampler_errors_total", "server_errors_total",
        "query_cancels_total",
    ]

    def make_row(elapsed, phase, rss_kb, **overrides):
        row = {
            "timestamp": "2026-12-22T00:00:00Z",
            "epoch": 1000 + elapsed,
            "elapsed_s": elapsed,
            "phase": phase,
            "target_idle": 100,
            "target_active": 0,
            "target_conns": 100,
            "server_alive": 1,
            "rss_kb": rss_kb,
            "pss_kb": "",
            "threads": 110,
            "conns_total": 100,
            "conns_active": 0,
            "activity_ok": 1,
            "admission_stats_ok": 1,
            "admission_active": 0,
            "admission_waiters": 0,
            "connqueue_queued": 0,
            "connqueue_timeouts": 0,
            "errors_total": 0,
            "timeouts_total": 0,
            "sampler_errors_total": 0,
            "server_errors_total": 0,
            "query_cancels_total": 0,
        }
        row.update(overrides)
        return row

    with tempfile.TemporaryDirectory(prefix="soak-report-selftest-") as tmp:
        # Case 1: stable memory, all checks pass.
        path1 = os.path.join(tmp, "stable.csv")
        _write_csv(path1, base_fields, [
            make_row(0, "baseline", 100000),
            make_row(10, "hold", 150000),
            make_row(3610, "hold", 150000),
            make_row(7210, "hold", 150000),
            make_row(7211, "post", 149000),
        ])
        s1 = analyze(read_samples(path1), target_conns_override=100,
                     max_mb_per_conn=1.0, max_slope_mb_per_hour=1.0,
                     expected_sample_interval=3600)
        assert s1["pass"] is True, s1
        assert s1["rss"]["slope_mb_per_hour"] == 0.0, s1["rss"]
        expected_mb = (150000 - 100000) / 1024.0 / 100.0
        assert abs(s1["rss"]["mb_per_conn"] - expected_mb) < 1e-3, s1["rss"]
        assert all(c["passed"] for c in s1["checks"]), s1["checks"]
        assert s1["cadence"]["missed_intervals"] == 0, s1["cadence"]
        assert s1["cadence"]["expected_interval_s"] == 3600.0, s1["cadence"]
        # The post-workload row is excluded from continuous cadence.
        assert s1["cadence"]["row_count"] == 5, s1["cadence"]
        assert s1["cadence"]["elapsed_row_count"] == 4, s1["cadence"]

        # Case 2: RSS creep over the hold phase fails the slope threshold.
        path2 = os.path.join(tmp, "leak.csv")
        _write_csv(path2, base_fields, [
            make_row(0, "baseline", 100000),
            make_row(10, "hold", 150000),
            make_row(3610, "hold", 175000),
            make_row(7210, "hold", 200000),
        ])
        s2 = analyze(read_samples(path2), target_conns_override=100,
                     max_mb_per_conn=1.0, max_slope_mb_per_hour=1.0,
                     expected_sample_interval=3600)
        assert s2["pass"] is False, s2
        checks2 = {c["name"]: c for c in s2["checks"]}
        assert checks2["rss_slope"]["passed"] is False, checks2["rss_slope"]
        assert checks2["per_connection_memory"]["passed"] is True, checks2["per_connection_memory"]
        # 50 MB over 2 hours = 25 MB/hour (200000-150000 kB = 48.83 MB / 2h)
        assert 24.0 < s2["rss"]["slope_mb_per_hour"] < 25.0, s2["rss"]
        assert s2["rss"]["slope_r2"] > 0.99, s2["rss"]

        # Case 3: per-connection memory above threshold fails.
        path3 = os.path.join(tmp, "fat.csv")
        _write_csv(path3, base_fields, [
            make_row(0, "baseline", 100000),
            make_row(10, "hold", 300000),
            make_row(3610, "hold", 300000),
        ])
        s3 = analyze(read_samples(path3), target_conns_override=100,
                     max_mb_per_conn=1.0, max_slope_mb_per_hour=1.0,
                     expected_sample_interval=3600)
        assert s3["pass"] is False, s3
        checks3 = {c["name"]: c for c in s3["checks"]}
        assert checks3["per_connection_memory"]["passed"] is False, checks3["per_connection_memory"]
        assert s3["rss"]["mb_per_conn"] > 1.9, s3["rss"]

        # Case 4: errors and admission timeouts breach thresholds.
        path4 = os.path.join(tmp, "errors.csv")
        _write_csv(path4, base_fields, [
            make_row(0, "baseline", 100000),
            make_row(10, "hold", 150000, errors_total=3, timeouts_total=2),
            make_row(3610, "hold", 150000, errors_total=3, timeouts_total=2),
        ])
        s4 = analyze(read_samples(path4), target_conns_override=100,
                     max_mb_per_conn=1.0, max_slope_mb_per_hour=1.0,
                     max_errors=0, max_timeouts=0,
                     expected_sample_interval=3600)
        assert s4["pass"] is False, s4
        checks4 = {c["name"]: c for c in s4["checks"]}
        assert checks4["errors"]["passed"] is False, checks4["errors"]
        assert checks4["timeouts"]["passed"] is False, checks4["timeouts"]
        assert s4["errors"]["errors_total"] == 3
        assert s4["errors"]["timeouts_total"] == 2

        # Case 5: optional columns missing and server exit detected.
        minimal_fields = ["timestamp", "elapsed_s", "phase", "rss_kb", "target_conns", "server_alive"]
        path5 = os.path.join(tmp, "minimal.csv")
        _write_csv(path5, minimal_fields, [
            {"timestamp": "t0", "elapsed_s": 0, "phase": "baseline", "rss_kb": 100000,
             "target_conns": 100, "server_alive": 1},
            {"timestamp": "t1", "elapsed_s": 10, "phase": "hold", "rss_kb": 120000,
             "target_conns": 100, "server_alive": 1},
            {"timestamp": "t2", "elapsed_s": 3610, "phase": "hold", "rss_kb": 120000,
             "target_conns": 100, "server_alive": 0},
        ])
        s5 = analyze(read_samples(path5), max_mb_per_conn=1.0,
                     max_slope_mb_per_hour=1.0, expected_sample_interval=3600)
        assert s5["pass"] is False, s5
        checks5 = {c["name"]: c for c in s5["checks"]}
        assert checks5["server_alive"]["passed"] is False, checks5["server_alive"]
        assert checks5["per_connection_memory"]["passed"] is True, checks5["per_connection_memory"]
        assert any("PSS not available" in note for note in s5["notes"]), s5["notes"]
        assert any("admission stats unavailable" in note for note in s5["notes"]), s5["notes"]

        # Case 6: metadata embedding and JSON serializability.
        summary = analyze(read_samples(path1), target_conns_override=100,
                          metadata={"host": "127.0.0.1", "db": "postgres"},
                          expected_sample_interval=3600)
        encoded = json.dumps(summary, allow_nan=False)
        assert '"metadata"' in encoded and '"pass": true' in encoded
        assert summary["cadence"]["missed_intervals"] == 0, summary["cadence"]

        # Case 7: metadata-derived string sample_interval_s, regular non-post
        # cadence, and a large excluded post sample pass.
        path7 = os.path.join(tmp, "cadence-clean.csv")
        _write_csv(path7, base_fields, [
            make_row(0, "baseline", 100000),
            make_row(30, "hold", 150000),
            make_row(60, "hold", 150000),
            make_row(90, "hold", 150000),
            make_row(120, "hold", 150000),
            make_row(900, "post", 149000),
        ])
        s7 = analyze(read_samples(path7), target_conns_override=100,
                     metadata={"sample_interval_s": "30"})
        assert s7["pass"] is True, s7
        assert s7["cadence"]["expected_interval_s"] == 30.0, s7["cadence"]
        assert s7["cadence"]["expected_interval_source"] == "metadata", s7["cadence"]
        assert s7["cadence"]["missed_intervals"] == 0, s7["cadence"]
        assert s7["cadence"]["max_gap_s"] == 30.0, s7["cadence"]
        assert s7["cadence"]["row_count"] == 6, s7["cadence"]
        assert s7["cadence"]["elapsed_row_count"] == 5, s7["cadence"]
        checks7 = {c["name"]: c for c in s7["checks"]}
        assert checks7["sample_cadence"]["passed"] is True, checks7["sample_cadence"]

        # Case 8: a wall-time gap fails sample_cadence while memory/slope/error
        # checks still pass. 150s gap at 30s interval misses 4 intervals.
        path8 = os.path.join(tmp, "cadence-gap.csv")
        _write_csv(path8, base_fields, [
            make_row(0, "baseline", 100000),
            make_row(30, "hold", 150000),
            make_row(60, "hold", 150000),
            make_row(210, "hold", 150000),
            make_row(215, "post", 149000),
        ])
        s8 = analyze(read_samples(path8), target_conns_override=100,
                     metadata={"sample_interval_s": 30})
        assert s8["pass"] is False, s8
        checks8 = {c["name"]: c for c in s8["checks"]}
        assert checks8["sample_cadence"]["passed"] is False, checks8["sample_cadence"]
        assert checks8["sample_cadence"]["actual"] == 4, checks8["sample_cadence"]
        assert checks8["sample_cadence"]["limit"] == 0, checks8["sample_cadence"]
        assert checks8["sample_cadence"]["unit"] == "missed intervals", checks8["sample_cadence"]
        assert checks8["per_connection_memory"]["passed"] is True, checks8["per_connection_memory"]
        assert checks8["rss_slope"]["passed"] is True, checks8["rss_slope"]
        assert checks8["errors"]["passed"] is True, checks8["errors"]
        assert s8["cadence"]["expected_interval_s"] == 30.0, s8["cadence"]
        assert s8["cadence"]["max_gap_s"] == 150.0, s8["cadence"]
        assert s8["cadence"]["missed_intervals"] == 4, s8["cadence"]
        assert s8["cadence"]["gap_count"] == 1, s8["cadence"]
        assert s8["cadence"]["row_count"] == 5, s8["cadence"]
        assert s8["cadence"]["elapsed_row_count"] == 4, s8["cadence"]
        assert any("sample cadence gap detected" in note for note in s8["notes"]), s8["notes"]
        # Explicit diagnostic override can allow known gaps only when asked;
        # default remains zero missed intervals.
        s8_allowed = analyze(read_samples(path8), target_conns_override=100,
                             metadata={"sample_interval_s": 30},
                             max_missed_intervals=4)
        checks8a = {c["name"]: c for c in s8_allowed["checks"]}
        assert checks8a["sample_cadence"]["passed"] is True, checks8a["sample_cadence"]
        assert checks8a["sample_cadence"]["limit"] == 4, checks8a["sample_cadence"]
        assert s8_allowed["thresholds"]["max_missed_intervals"] == 4

        # Case 9: missing expected sample interval fails closed, not pass.
        path9 = os.path.join(tmp, "cadence-missing-interval.csv")
        _write_csv(path9, base_fields, [
            make_row(0, "baseline", 100000),
            make_row(30, "hold", 150000),
            make_row(60, "hold", 150000),
        ])
        s9 = analyze(read_samples(path9), target_conns_override=100)
        assert s9["pass"] is False, s9
        checks9 = {c["name"]: c for c in s9["checks"]}
        assert checks9["sample_cadence"]["passed"] is False, checks9["sample_cadence"]
        assert s9["cadence"]["expected_interval_s"] is None, s9["cadence"]
        assert s9["cadence"]["expected_interval_source"] == "missing", s9["cadence"]
        assert s9["cadence"]["missed_intervals"] is None, s9["cadence"]
        assert any("missing expected sample interval" in note for note in s9["notes"]), s9["notes"]

        # Case 10: fewer than two non-post cadence samples fails closed.
        path10 = os.path.join(tmp, "cadence-short.csv")
        _write_csv(path10, base_fields, [
            make_row(0, "baseline", 100000),
        ])
        s10 = analyze(read_samples(path10), target_conns_override=100,
                      metadata={"sample_interval_s": 30})
        assert s10["pass"] is False, s10
        checks10 = {c["name"]: c for c in s10["checks"]}
        assert checks10["sample_cadence"]["passed"] is False, checks10["sample_cadence"]
        assert checks10["samples"]["passed"] is False, checks10["samples"]
        assert s10["cadence"]["elapsed_row_count"] == 1, s10["cadence"]
        assert s10["cadence"]["missed_intervals"] is None, s10["cadence"]
        assert any("insufficient elapsed samples" in note for note in s10["notes"]), s10["notes"]
        print("self-test OK: 10 cases passed")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Analyze connection_soak.sh samples.csv and emit a summary JSON.",
        epilog="Exit codes: 0 pass, 1 threshold/validation failure, 2 usage/input error.",
    )
    parser.add_argument("--csv", help="samples CSV produced by connection_soak.sh")
    parser.add_argument("--summary-json", help="write summary JSON to this path")
    parser.add_argument("--metadata", help="optional JSON file embedded under summary.metadata")
    parser.add_argument("--target-conns", type=int, default=None,
                        help="override target connection count (default: CSV target_conns column)")
    parser.add_argument("--max-mb-per-conn", type=float, default=1.0,
                        help="maximum allowed steady-state MB/connection (default: 1.0)")
    parser.add_argument("--max-slope-mb-per-hour", type=float, default=1.0,
                        help="maximum allowed linear RSS slope in MB/hour (default: 1.0)")
    parser.add_argument("--max-errors", type=int, default=0,
                        help="maximum allowed client error count (default: 0)")
    parser.add_argument("--max-timeouts", type=int, default=0,
                        help="maximum allowed admission queue timeout count (default: 0)")
    parser.add_argument("--expected-sample-interval", type=float, default=None,
                        help="expected sample interval in seconds (default: metadata sample_interval_s; required for sample_cadence)")
    parser.add_argument("--max-missed-intervals", type=int, default=0,
                        help="maximum allowed missed sample intervals before sample_cadence fails (default: 0)")
    parser.add_argument("--self-test", action="store_true",
                        help="run synthetic CSV unit tests and exit")
    args = parser.parse_args(argv)

    if args.self_test:
        return _self_test()
    if not args.csv:
        parser.error("--csv is required (or use --self-test)")
    if args.expected_sample_interval is not None and (
            not math.isfinite(args.expected_sample_interval)
            or args.expected_sample_interval <= 0):
        parser.error("--expected-sample-interval must be a positive number")
    if args.max_missed_intervals < 0:
        parser.error("--max-missed-intervals must be >= 0")

    metadata = None
    if args.metadata:
        try:
            with open(args.metadata, "r", encoding="utf-8") as handle:
                metadata = json.load(handle)
        except (OSError, ValueError) as exc:
            print(f"ERROR: cannot read metadata {args.metadata}: {exc}", file=sys.stderr)
            return 2

    try:
        rows = read_samples(args.csv)
        summary = analyze(
            rows,
            target_conns_override=args.target_conns,
            max_mb_per_conn=args.max_mb_per_conn,
            max_slope_mb_per_hour=args.max_slope_mb_per_hour,
            max_errors=args.max_errors,
            max_timeouts=args.max_timeouts,
            metadata=metadata,
            expected_sample_interval=args.expected_sample_interval,
            max_missed_intervals=args.max_missed_intervals,
        )
    except (OSError, ValueError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    if args.summary_json:
        try:
            parent = os.path.dirname(os.path.abspath(args.summary_json))
            if parent:
                os.makedirs(parent, exist_ok=True)
            with open(args.summary_json, "w", encoding="utf-8") as handle:
                json.dump(summary, handle, indent=2, sort_keys=True, allow_nan=False)
                handle.write("\n")
        except OSError as exc:
            print(f"ERROR: cannot write summary JSON {args.summary_json}: {exc}", file=sys.stderr)
            return 2

    print_human(summary)
    return 0 if summary["pass"] else 1


if __name__ == "__main__":
    sys.exit(main())
