#!/usr/bin/env python3
"""Evaluate a bounded Linux container soak run and write a CI report.

Stdlib only. Reads the artifacts produced by linux_container_soak.sh /
soak_long.sh / connection_soak.sh / soak_report.py:

  RUN_DIR/container-meta.json
  RUN_DIR/container-rc.txt            (optional, written by the CI wrapper)
  RUN_DIR/server.log                  (optional, diagnostic)
  RUN_DIR/soak/{run-meta.json,long-soak-meta.json,summary.json,samples.csv}
  RUN_DIR/soak/checkpoints/checkpoints.log (optional)

Hard gate failures (always exit 1):
  * missing/invalid artifacts or non-completed long-soak metadata,
  * container/driver exit code not 0/1 or inconsistent with summary.json,
  * nonzero client errors, admission timeouts, sampler errors, server errors
    or query cancels (above configured thresholds),
  * server not alive in every sample,
  * incomplete sample cadence (missed sample intervals above the allowed
    limit) or fewer than two samples,
  * run shorter than the requested hold duration or fewer achieved
    connections than the target when the CSV exposes conns_total.

Analyzer threshold failures (e.g. per_connection_memory > --max-mb-per-conn)
are always recorded honestly in the report and JSON. With the default
report-only policy the gate warns instead of failing; with
--enforce-thresholds they fail the gate (exit 1).

Exit codes: 0 gate pass, 1 gate fail, 2 usage/input error.
"""

from __future__ import annotations

import argparse
import csv
import datetime
import json
import os
import sys
import tempfile

SCHEMA = "pgrust-soak-ci-report/1"


def _utcnow():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _load_json(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            value = json.load(handle)
        return value if isinstance(value, dict) else None
    except (OSError, ValueError):
        return None


def _as_int(value, default=None):
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def _as_float(value, default=None):
    try:
        return float(value)
    except (TypeError, ValueError):
        return default


def _read_cadence(csv_path, expected_interval):
    result = {
        "present": os.path.isfile(csv_path),
        "row_count": 0,
        "max_gap_s": None,
        "missed_intervals": None,
        "expected_interval_s": expected_interval,
        "server_alive_all": None,
        "max_conns_total": None,
        "min_conns_total": None,
        "phases": {},
        "parse_error": None,
    }
    if not result["present"]:
        return result
    elapsed_values = []
    conns_values = []
    alive_all = True
    phases = {}
    try:
        with open(csv_path, "r", encoding="utf-8", errors="replace", newline="") as handle:
            reader = csv.DictReader(handle)
            if not reader.fieldnames or "elapsed_s" not in reader.fieldnames:
                result["parse_error"] = "samples.csv missing elapsed_s header"
                return result
            for row in reader:
                result["row_count"] += 1
                phase = (row.get("phase") or "unknown").strip() or "unknown"
                phases[phase] = phases.get(phase, 0) + 1
                elapsed = _as_float(row.get("elapsed_s"))
                # The final "post" sample is taken after the workload stops
                # and client shutdown grace; it is not part of the continuous
                # soak cadence and would otherwise look like a short gap.
                if elapsed is not None and phase != "post":
                    elapsed_values.append(elapsed)
                conns = _as_float(row.get("conns_total"))
                if conns is not None:
                    conns_values.append(conns)
                alive = (row.get("server_alive") or "").strip()
                if alive and alive not in ("1", "true", "True"):
                    alive_all = False
    except OSError as exc:
        result["parse_error"] = str(exc)
        return result
    result["phases"] = phases
    if result["row_count"] > 0:
        result["server_alive_all"] = alive_all
    if conns_values:
        result["max_conns_total"] = max(conns_values)
        result["min_conns_total"] = min(conns_values)
    if len(elapsed_values) >= 2:
        gaps = [b - a for a, b in zip(elapsed_values, elapsed_values[1:]) if b >= a]
        max_gap = max(gaps) if gaps else 0.0
        result["max_gap_s"] = round(max_gap, 3)
        if expected_interval and expected_interval > 0:
            missed = sum(
                max(0, int(round(gap / expected_interval)) - 1) for gap in gaps
            )
            result["missed_intervals"] = missed
        else:
            result["missed_intervals"] = 0
    return result


def analyze_run(run_dir, container_rc=None, enforce_thresholds=False,
                max_missed_intervals=0):
    run_dir = os.path.abspath(run_dir)
    soak_dir = os.path.join(run_dir, "soak")
    paths = {
        "container_meta": os.path.join(run_dir, "container-meta.json"),
        "container_rc": os.path.join(run_dir, "container-rc.txt"),
        "server_log": os.path.join(run_dir, "server.log"),
        "run_meta": os.path.join(soak_dir, "run-meta.json"),
        "long_meta": os.path.join(soak_dir, "long-soak-meta.json"),
        "summary": os.path.join(soak_dir, "summary.json"),
        "samples": os.path.join(soak_dir, "samples.csv"),
        "checkpoints_log": os.path.join(soak_dir, "checkpoints", "checkpoints.log"),
    }
    present = {key: os.path.exists(path) for key, path in paths.items()}
    container_meta = _load_json(paths["container_meta"]) or {}
    run_meta = _load_json(paths["run_meta"]) or {}
    long_meta = _load_json(paths["long_meta"]) or {}
    summary = _load_json(paths["summary"])
    if container_rc is None and present["container_rc"]:
        try:
            with open(paths["container_rc"], "r", encoding="utf-8") as handle:
                container_rc = _as_int(handle.read().strip())
        except OSError:
            container_rc = None
    if container_rc is None:
        container_rc = _as_int(container_meta.get("soak_rc"))
    requested_interval = _as_float(run_meta.get("sample_interval_s"))
    if requested_interval is None:
        requested_interval = _as_float(long_meta.get("sample_interval_s"))
    cadence = _read_cadence(paths["samples"], requested_interval)

    checks = []
    hard_failures = []
    warnings = []

    def add_check(name, passed, detail):
        checks.append({"name": name, "passed": bool(passed), "detail": detail})
        if not passed:
            hard_failures.append(f"{name}: {detail}")
        return bool(passed)

    required = ("run_meta", "long_meta", "summary", "samples", "container_meta")
    missing = [key for key in required if not present[key]]
    if summary is None and present["summary"]:
        missing.append("summary(invalid JSON)")
    add_check(
        "artifacts_present",
        not missing,
        "all required artifacts present" if not missing
        else "missing/invalid: " + ", ".join(missing),
    )

    status = long_meta.get("status")
    driver_rc = _as_int(long_meta.get("driver_rc"))
    duration_requested = _as_int(long_meta.get("duration_requested_s"))
    elapsed_s = _as_float(long_meta.get("elapsed_s"))
    add_check(
        "long_soak_completed",
        status == "completed" and driver_rc in (0, 1),
        f"status={status!r} driver_rc={driver_rc} elapsed_s={elapsed_s}",
    )

    container_status = container_meta.get("status")
    container_meta_rc = _as_int(container_meta.get("soak_rc"))
    container_ok = container_status == "completed"
    detail = f"status={container_status!r} soak_rc={container_meta_rc}"
    if container_rc is not None:
        container_ok = container_ok and container_rc in (0, 1)
        detail += f" container_rc={container_rc}"
    if container_meta_rc is not None and container_rc is not None:
        container_ok = container_ok and container_meta_rc == container_rc
    if driver_rc is not None and container_meta_rc is not None:
        container_ok = container_ok and container_meta_rc == driver_rc
    add_check("container_completed", container_ok, detail)

    if container_rc is not None and container_rc not in (0, 1):
        add_check(
            "container_exit_code",
            False,
            f"container_rc={container_rc} (expected 0 pass or 1 threshold fail; "
            "124=timeout, 137=SIGKILL/OOM, 2/3=runtime error)",
        )
    else:
        add_check("container_exit_code", True, f"container_rc={container_rc}")

    if duration_requested is not None and duration_requested > 0:
        duration_ok = elapsed_s is not None and elapsed_s >= duration_requested - 1
        add_check(
            "requested_duration",
            duration_ok,
            f"elapsed_s={elapsed_s} requested={duration_requested}s",
        )

    threshold_pass = None
    failed_threshold_checks = []
    threshold_enforced = bool(enforce_thresholds)
    summary_errors = {}
    if isinstance(summary, dict):
        threshold_pass = bool(summary.get("pass"))
        for check in summary.get("checks", []) or []:
            if isinstance(check, dict) and not check.get("passed"):
                failed_threshold_checks.append({
                    "name": check.get("name"),
                    "actual": check.get("actual"),
                    "limit": check.get("limit"),
                    "unit": check.get("unit"),
                })
        summary_errors = summary.get("errors") or {}
        if threshold_pass:
            if driver_rc is not None and driver_rc != 0:
                add_check(
                    "summary_rc_consistency",
                    False,
                    f"summary pass=true but driver_rc={driver_rc}",
                )
            else:
                add_check("summary_rc_consistency", True, "summary pass=true driver_rc=0")
        else:
            if driver_rc is not None and driver_rc != 1:
                add_check(
                    "summary_rc_consistency",
                    False,
                    f"summary pass=false but driver_rc={driver_rc}",
                )
            else:
                add_check("summary_rc_consistency", True, "summary pass=false driver_rc=1")
            failed_names = ", ".join(
                str(item.get("name")) for item in failed_threshold_checks
            ) or "unknown"
            if threshold_enforced:
                add_check(
                    "analyzer_thresholds",
                    False,
                    f"threshold policy=enforce; failed checks: {failed_names}",
                )
            else:
                warnings.append(
                    "analyzer thresholds FAIL (honest result; threshold policy="
                    f"report-only): {failed_names}"
                )
        max_errors = _as_int(run_meta.get("max_errors"), 0)
        max_timeouts = _as_int(run_meta.get("max_timeouts"), 0)
        errors_total = _as_int(summary_errors.get("errors_total"), 0)
        timeouts_total = _as_int(summary_errors.get("timeouts_total"), 0)
        sampler_errors = _as_int(summary_errors.get("sampler_errors_total"), 0)
        server_errors = _as_int(summary_errors.get("server_errors_total"), 0)
        cancels = _as_int(summary_errors.get("query_cancels_total"), 0)
        workload_ok = (
            errors_total <= max_errors
            and timeouts_total <= max_timeouts
            and sampler_errors == 0
            and server_errors == 0
            and cancels == 0
        )
        add_check(
            "workload_errors",
            workload_ok,
            f"errors={errors_total}/{max_errors} timeouts={timeouts_total}/{max_timeouts} "
            f"sampler_errors={sampler_errors} server_errors={server_errors} "
            f"query_cancels={cancels}",
        )
    else:
        add_check("summary_rc_consistency", False, "summary.json missing/invalid")
        add_check("workload_errors", False, "summary.json missing/invalid")

    if cadence["parse_error"]:
        add_check("sample_cadence", False, cadence["parse_error"])
    elif cadence["row_count"] < 2:
        add_check(
            "sample_cadence",
            False,
            f"only {cadence['row_count']} complete sample row(s)",
        )
    elif cadence["missed_intervals"] is None:
        add_check(
            "sample_cadence",
            False,
            "unable to compute cadence (missing sample_interval_s or elapsed_s)",
        )
    else:
        missed = cadence["missed_intervals"]
        add_check(
            "sample_cadence",
            missed <= max_missed_intervals,
            f"rows={cadence['row_count']} expected_interval_s={cadence['expected_interval_s']} "
            f"max_gap_s={cadence['max_gap_s']} missed_intervals={missed} "
            f"allowed={max_missed_intervals}",
        )

    if cadence["server_alive_all"] is False:
        add_check("server_alive", False, "server_alive=0 in at least one sample")
    elif cadence["row_count"] > 0 and cadence["server_alive_all"] is True:
        add_check("server_alive", True, "server_alive=1 in every sample")
    else:
        add_check("server_alive", False, "no readable server_alive samples")

    target_conns = _as_int(run_meta.get("target_conns"))
    if target_conns is None and isinstance(summary, dict):
        target_conns = _as_int((summary.get("rss") or {}).get("target_conns"))
    if target_conns is None:
        target_conns = _as_int(long_meta.get("target_conns"))
    if target_conns and cadence["max_conns_total"] is not None:
        achieved = cadence["max_conns_total"]
        add_check(
            "connections_achieved",
            achieved >= target_conns,
            f"max_conns_total={achieved} target={target_conns}",
        )
    elif target_conns:
        add_check(
            "connections_achieved",
            False,
            f"conns_total unavailable in samples.csv; target={target_conns}",
        )

    if isinstance(summary, dict):
        rss = summary.get("rss") or {}
        target_summary = _as_int(rss.get("target_conns"))
        if target_conns and target_summary is not None:
            add_check(
                "summary_target_conns",
                target_summary == target_conns,
                f"summary target_conns={target_summary} run target_conns={target_conns}",
            )

    checkpoints_tail = []
    if present["checkpoints_log"]:
        try:
            with open(paths["checkpoints_log"], "r", encoding="utf-8", errors="replace") as handle:
                checkpoints_tail = [line.rstrip("\n") for line in handle][-5:]
        except OSError:
            checkpoints_tail = []

    server_log_info = {"present": present["server_log"], "size_bytes": None}
    if present["server_log"]:
        try:
            server_log_info["size_bytes"] = os.path.getsize(paths["server_log"])
        except OSError:
            pass

    gate_passed = not hard_failures
    report = {
        "schema": SCHEMA,
        "generated_at": _utcnow(),
        "run_dir": run_dir,
        "policy": {
            "enforce_thresholds": threshold_enforced,
            "threshold_policy": "enforce" if threshold_enforced else "report-only",
            "max_missed_intervals": max_missed_intervals,
            "container_rc": container_rc,
        },
        "gate": {
            "passed": gate_passed,
            "hard_failures": hard_failures,
            "warnings": warnings,
            "threshold_pass": threshold_pass,
            "threshold_enforced": threshold_enforced,
            "failed_threshold_checks": failed_threshold_checks,
        },
        "checks": checks,
        "cadence": cadence,
        "config": {
            "idle_conns": run_meta.get("idle_conns", long_meta.get("idle_conns")),
            "active_conns": run_meta.get("active_conns", long_meta.get("active_conns")),
            "target_conns": target_conns,
            "duration_requested_s": duration_requested,
            "sample_interval_s": requested_interval,
            "checkpoint_interval_s": run_meta.get(
                "checkpoint_interval_s", long_meta.get("checkpoint_interval_s")
            ),
            "max_mb_per_conn": run_meta.get(
                "max_mb_per_conn", long_meta.get("max_mb_per_conn")
            ),
            "max_slope_mb_per_hour": run_meta.get(
                "max_slope_mb_per_hour", long_meta.get("max_slope_mb_per_hour")
            ),
            "max_errors": run_meta.get("max_errors", long_meta.get("max_errors")),
            "max_timeouts": run_meta.get("max_timeouts", long_meta.get("max_timeouts")),
        },
        "container": {
            "status": container_status,
            "soak_rc": container_meta_rc,
            "container_rc": container_rc,
            "commit": container_meta.get("commit"),
            "artifact_sha256": container_meta.get("artifact_sha256"),
            "uname": container_meta.get("uname"),
            "nproc": container_meta.get("nproc"),
            "mem_total": container_meta.get("mem_total"),
            "server_stop": container_meta.get("server_stop"),
        },
        "summary": None,
        "checkpoints_tail": checkpoints_tail,
        "server_log": server_log_info,
        "long_soak_meta": {
            "status": status,
            "driver_rc": driver_rc,
            "elapsed_s": elapsed_s,
            "checkpoints_written": long_meta.get("checkpoints_written"),
            "summary_file": long_meta.get("summary_file"),
        },
    }
    if isinstance(summary, dict):
        report["summary"] = {
            "pass": summary.get("pass"),
            "row_count": summary.get("row_count"),
            "duration_s": summary.get("duration_s"),
            "rss": summary.get("rss"),
            "peak": summary.get("peak"),
            "errors": summary.get("errors"),
            "thresholds": summary.get("thresholds"),
            "checks": summary.get("checks"),
        }
    return report


def _fmt(value, digits=4):
    if value is None:
        return "n/a"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return f"{value:.{digits}f}"
    return str(value)


def render_markdown(report):
    gate = report["gate"]
    policy = report["policy"]
    cadence = report["cadence"]
    summary = report["summary"] or {}
    rss = summary.get("rss") or {}
    errors = summary.get("errors") or {}
    config = report["config"]
    container = report["container"]
    lines = []
    lines.append("# Bounded soak CI report")
    lines.append("")
    lines.append("> **NOT a 24h/72h replacement.** This is a bounded hosted soak")
    lines.append("> lane (default 10m, <=1k idle + <=128 active) that exercises the")
    lines.append("> long-soak wrapper, checkpoints, analyzer and artifacts. It does not")
    lines.append("> establish the G3 72h exit gate or a clean 24h soak.")
    lines.append("")
    lines.append(f"- Generated: `{report['generated_at']}`")
    lines.append(f"- Run dir: `{report['run_dir']}`")
    lines.append(f"- Commit: `{container.get('commit')}`")
    lines.append(
        f"- Workload: idle={config.get('idle_conns')} active={config.get('active_conns')} "
        f"target={config.get('target_conns')} duration={config.get('duration_requested_s')}s "
        f"sample={config.get('sample_interval_s')}s checkpoint={config.get('checkpoint_interval_s')}s"
    )
    lines.append(
        f"- Thresholds: max_mb_per_conn={config.get('max_mb_per_conn')} "
        f"max_slope_mb_per_hour={config.get('max_slope_mb_per_hour')} "
        f"max_errors={config.get('max_errors')} max_timeouts={config.get('max_timeouts')}"
    )
    lines.append(f"- Threshold policy: **{policy.get('threshold_policy')}**")
    lines.append("")
    lines.append(f"## Gate: {'PASS' if gate['passed'] else 'FAIL'}")
    lines.append("")
    if gate["threshold_pass"] is False:
        failed = ", ".join(
            str(item.get("name")) for item in gate["failed_threshold_checks"]
        )
        if policy.get("enforce_thresholds"):
            lines.append(
                f"- Analyzer result: **FAIL** (enforced thresholds; failed checks: {failed})."
            )
        else:
            lines.append(
                f"- Analyzer result: **FAIL** (honest threshold/check failure: {failed}). "
                "Threshold policy is report-only, so this gate does not fail; "
                "this is **not** a green memory/slope result."
            )
    elif gate["threshold_pass"] is True:
        lines.append("- Analyzer result: **PASS** (all configured checks passed).")
    else:
        lines.append("- Analyzer result: unavailable (summary.json missing/invalid).")
    if gate["hard_failures"]:
        lines.append("")
        lines.append("### Hard failures")
        lines.append("")
        for item in gate["hard_failures"]:
            lines.append(f"- {item}")
    if gate["warnings"]:
        lines.append("")
        lines.append("### Warnings")
        lines.append("")
        for item in gate["warnings"]:
            lines.append(f"- {item}")
    lines.append("")
    lines.append("## Checks")
    lines.append("")
    lines.append("| Check | Result | Detail |")
    lines.append("| --- | --- | --- |")
    for check in report["checks"]:
        lines.append(
            f"| {check['name']} | {'PASS' if check['passed'] else 'FAIL'} | "
            f"{str(check['detail']).replace('|', '/')} |"
        )
    if gate["threshold_pass"] is False:
        lines.append("")
        lines.append("### Failed analyzer checks (honest)")
        lines.append("")
        lines.append("| Check | Actual | Limit | Unit |")
        lines.append("| --- | --- | --- | --- |")
        for item in gate["failed_threshold_checks"]:
            lines.append(
                f"| {item.get('name')} | {item.get('actual')} | {item.get('limit')} | "
                f"{item.get('unit') or ''} |"
            )
    lines.append("")
    lines.append("## Analyzer summary")
    lines.append("")
    lines.append("| Metric | Value |")
    lines.append("| --- | --- |")
    lines.append(f"| rows | {summary.get('row_count')} |")
    lines.append(f"| duration_s | {summary.get('duration_s')} |")
    lines.append(f"| baseline RSS MB | {_fmt(rss.get('baseline_mb'), 2)} |")
    lines.append(f"| steady RSS MB | {_fmt(rss.get('steady_mb'), 2)} |")
    lines.append(f"| peak RSS MB | {_fmt(rss.get('peak_mb'), 2)} |")
    lines.append(f"| end RSS MB | {_fmt(rss.get('end_mb'), 2)} |")
    lines.append(f"| MB/conn | {_fmt(rss.get('mb_per_conn'), 4)} |")
    lines.append(f"| MB/conn peak | {_fmt(rss.get('mb_per_conn_peak'), 4)} |")
    lines.append(f"| slope MB/hour | {_fmt(rss.get('slope_mb_per_hour'), 4)} |")
    lines.append(f"| slope R^2 | {_fmt(rss.get('slope_r2'), 4)} |")
    lines.append(f"| errors_total | {errors.get('errors_total')} |")
    lines.append(f"| timeouts_total | {errors.get('timeouts_total')} |")
    lines.append(f"| sampler_errors_total | {errors.get('sampler_errors_total')} |")
    lines.append(f"| server_errors_total | {errors.get('server_errors_total')} |")
    lines.append(f"| query_cancels_total | {errors.get('query_cancels_total')} |")
    lines.append("")
    lines.append("## Cadence and container")
    lines.append("")
    lines.append(
        f"- Cadence: rows={cadence.get('row_count')} "
        f"expected_interval_s={cadence.get('expected_interval_s')} "
        f"max_gap_s={cadence.get('max_gap_s')} "
        f"missed_intervals={cadence.get('missed_intervals')} "
        f"(allowed {policy.get('max_missed_intervals')})"
    )
    lines.append(
        f"- Connections: max_conns_total={cadence.get('max_conns_total')} "
        f"min_conns_total={cadence.get('min_conns_total')} target={config.get('target_conns')}"
    )
    lines.append(
        f"- Container: status={container.get('status')} soak_rc={container.get('soak_rc')} "
        f"container_rc={container.get('container_rc')} nproc={container.get('nproc')} "
        f"mem={container.get('mem_total')}"
    )
    hashes = container.get("artifact_sha256") or {}
    if hashes:
        lines.append(
            "- Artifact SHA-256: "
            + ", ".join(f"{key}={str(value)[:12]}" for key, value in sorted(hashes.items()))
        )
    lines.append(
        f"- Server log: present={report['server_log'].get('present')} "
        f"size_bytes={report['server_log'].get('size_bytes')}"
    )
    if report.get("checkpoints_tail"):
        lines.append("")
        lines.append("## Recent checkpoints")
        lines.append("")
        lines.append("```")
        lines.extend(report["checkpoints_tail"])
        lines.append("```")
    lines.append("")
    lines.append("## Honesty notes")
    lines.append("")
    lines.append("- Analyzer exit 1 is an honest threshold/check FAIL; do not raise")
    lines.append("  `--max-mb-per-conn`/`--max-slope-mb-per-hour` to turn a run green.")
    lines.append("- Early checkpoint slopes include the ramp/burst and are diagnostic.")
    lines.append("- A bounded 10m lane cannot prove 24h/72h stability; the clean 24h")
    lines.append("  and 72h Linux soaks remain separate required evidence.")
    lines.append("")
    return "\n".join(lines)


def _write_json(path, data):
    parent = os.path.dirname(os.path.abspath(path))
    if parent:
        os.makedirs(parent, exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(data, handle, indent=2, sort_keys=True)
        handle.write("\n")


def _self_test():
    header = (
        "timestamp,epoch,elapsed_s,phase,target_idle,target_active,target_conns,"
        "server_alive,rss_kb,pss_kb,threads,conns_total,errors_total,timeouts_total,"
        "sampler_errors_total,server_errors_total,query_cancels_total\n"
    )

    def row(elapsed, phase, rss, conns=100, alive=1, errors=0):
        return (
            f"t,{1000 + elapsed},{elapsed},{phase},100,0,100,{alive},{rss},"
            f"{rss},150,{conns},{errors},0,0,0,0\n"
        )

    def make_case(root, *, threshold_pass=True, errors=0, gap=False,
                  status="completed", missing_summary=False, container_rc=0):
        run = os.path.join(root, "run")
        soak = os.path.join(run, "soak")
        os.makedirs(os.path.join(soak, "checkpoints"), exist_ok=True)
        with open(os.path.join(soak, "run-meta.json"), "w", encoding="utf-8") as handle:
            json.dump({
                "target_conns": 100, "idle_conns": 100, "active_conns": 0,
                "sample_interval_s": 30, "checkpoint_interval_s": 60,
                "max_mb_per_conn": 1.0, "max_slope_mb_per_hour": 1.0,
                "max_errors": 0, "max_timeouts": 0,
            }, handle)
        with open(os.path.join(soak, "long-soak-meta.json"), "w", encoding="utf-8") as handle:
            json.dump({
                "status": status, "driver_rc": container_rc,
                "duration_requested_s": 120, "elapsed_s": 130,
                "target_conns": 100, "sample_interval_s": 30,
            }, handle)
        with open(os.path.join(run, "container-meta.json"), "w", encoding="utf-8") as handle:
            json.dump({
                "status": "completed" if status == "completed" else "aborted",
                "soak_rc": container_rc, "commit": "deadbeef",
                "artifact_sha256": {"postgres": "0" * 64},
            }, handle)
        with open(os.path.join(run, "container-rc.txt"), "w", encoding="utf-8") as handle:
            handle.write(f"{container_rc}\n")
        with open(os.path.join(soak, "samples.csv"), "w", encoding="utf-8") as handle:
            handle.write(header)
            handle.write(row(0, "baseline", 102400))
            handle.write(row(30, "hold", 153600))
            handle.write(row(60, "hold", 153600))
            handle.write(row(120 if gap else 90, "hold", 153600))
        if not missing_summary:
            checks = [
                {"name": "per_connection_memory", "passed": threshold_pass,
                 "actual": 0.5 if threshold_pass else 1.5, "limit": 1.0,
                 "unit": "MB/conn"},
                {"name": "errors", "passed": errors == 0, "actual": errors, "limit": 0},
            ]
            with open(os.path.join(soak, "summary.json"), "w", encoding="utf-8") as handle:
                json.dump({
                    "pass": threshold_pass and errors == 0,
                    "row_count": 4, "duration_s": 120,
                    "rss": {"target_conns": 100, "baseline_mb": 100.0,
                            "steady_mb": 150.0, "peak_mb": 160.0, "end_mb": 150.0,
                            "mb_per_conn": 0.5 if threshold_pass else 1.5,
                            "mb_per_conn_peak": 0.6, "slope_mb_per_hour": 0.1,
                            "slope_r2": 0.9},
                    "errors": {"errors_total": errors, "timeouts_total": 0,
                               "sampler_errors_total": 0, "server_errors_total": 0,
                               "query_cancels_total": 0},
                    "thresholds": {"max_mb_per_conn": 1.0, "max_slope_mb_per_hour": 1.0,
                                   "max_errors": 0, "max_timeouts": 0},
                    "checks": checks,
                }, handle)
        return run

    cases = 0
    with tempfile.TemporaryDirectory(prefix="pgrust-soak-ci-selftest.") as tmp:
        run = make_case(os.path.join(tmp, "pass"))
        report = analyze_run(run)
        assert report["gate"]["passed"] is True, report["gate"]
        assert report["gate"]["threshold_pass"] is True
        md = render_markdown(report)
        assert "NOT a 24h/72h replacement" in md, md
        cases += 1

        run = make_case(os.path.join(tmp, "honest-fail"), threshold_pass=False,
                        container_rc=1)
        report = analyze_run(run)
        assert report["gate"]["passed"] is True, report["gate"]
        assert report["gate"]["threshold_pass"] is False
        assert any("report-only" in item for item in report["gate"]["warnings"])
        assert "honest threshold/check failure" in render_markdown(report)
        report = analyze_run(run, enforce_thresholds=True)
        assert report["gate"]["passed"] is False, report["gate"]
        cases += 1

        run = make_case(os.path.join(tmp, "error"), errors=2, threshold_pass=False,
                        container_rc=1)
        report = analyze_run(run)
        assert report["gate"]["passed"] is False, report["gate"]
        assert any("workload_errors" in item for item in report["gate"]["hard_failures"])
        cases += 1

        run = make_case(os.path.join(tmp, "gap"), gap=True)
        report = analyze_run(run)
        assert report["gate"]["passed"] is False, report["gate"]
        assert any("sample_cadence" in item for item in report["gate"]["hard_failures"])
        cases += 1

        run = make_case(os.path.join(tmp, "missing"), missing_summary=True)
        report = analyze_run(run)
        assert report["gate"]["passed"] is False, report["gate"]
        assert any("artifacts_present" in item for item in report["gate"]["hard_failures"])
        cases += 1

        run = make_case(os.path.join(tmp, "timeout"), status="interrupted",
                        container_rc=124, missing_summary=True)
        report = analyze_run(run, container_rc=124)
        assert report["gate"]["passed"] is False, report["gate"]
        assert any("container_exit_code" in item for item in report["gate"]["hard_failures"])
        cases += 1
    print(f"self-test OK: {cases} cases passed")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Evaluate a bounded container soak run and emit a CI report.",
        epilog="Exit codes: 0 gate pass, 1 gate fail, 2 usage/input error.",
    )
    parser.add_argument("--run-dir", help="container run dir (contains soak/ and container-meta.json)")
    parser.add_argument("--markdown", help="write Markdown report to this path")
    parser.add_argument("--json", dest="json_path", help="write JSON report to this path")
    parser.add_argument("--container-rc", type=int, default=None,
                        help="container process exit code (default: container-rc.txt or container-meta.json)")
    parser.add_argument("--enforce-thresholds", action="store_true",
                        help="fail the gate when analyzer thresholds fail (default: report-only warning)")
    parser.add_argument("--max-missed-intervals", type=int, default=0,
                        help="allowed missed sample intervals before cadence gate fails (default 0)")
    parser.add_argument("--self-test", action="store_true",
                        help="run synthetic report unit tests and exit")
    args = parser.parse_args(argv)

    if args.self_test:
        return _self_test()
    if not args.run_dir:
        parser.error("--run-dir is required (or use --self-test)")
    if args.max_missed_intervals < 0:
        parser.error("--max-missed-intervals must be >= 0")
    if not os.path.isdir(args.run_dir):
        print(f"ERROR: run dir not found: {args.run_dir}", file=sys.stderr)
        return 2

    report = analyze_run(
        args.run_dir,
        container_rc=args.container_rc,
        enforce_thresholds=args.enforce_thresholds,
        max_missed_intervals=args.max_missed_intervals,
    )
    markdown = render_markdown(report)
    if args.markdown:
        parent = os.path.dirname(os.path.abspath(args.markdown))
        if parent:
            os.makedirs(parent, exist_ok=True)
        with open(args.markdown, "w", encoding="utf-8") as handle:
            handle.write(markdown)
    if args.json_path:
        _write_json(args.json_path, report)
    print(markdown)
    return 0 if report["gate"]["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
