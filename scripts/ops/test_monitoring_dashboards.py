#!/usr/bin/env python3
"""Deterministic static validator for deploy/monitoring dashboards (W217).

Stdlib-only. Validates the Grafana dashboard JSON artifact(s) against the
metric contracts shipped in this repository:

  * deploy/monitoring/alerts.yml            (PromQL alert expressions and node_*/up)
  * deploy/monitoring/postgres_exporter.yml (SQL-backed pgrust_* metric names,
    including W229 diagnostic pgrust_memory_pool_* gauges)
  * deploy/monitoring/metrics_queries.sql   (manual copy cross-check)
  * crates/backend/postmaster/instaux/src/metrics.rs (native /metrics gauges)
  * deploy/monitoring/pgrust_aux_bridge.py  (bridge-only aux timestamps)
  * deploy/monitoring/pgrust_metrics_watcher.py (textfile watcher metrics)

It fails closed on bad JSON, duplicate/missing panel ids, invalid grid
positions, missing/misnamed contract metrics, unknown metric identifiers in
PromQL expressions, undefined template variables, hardcoded datasource uids,
obvious embedded credentials/secrets, and (when a local `promtool` binary is
available) invalid PromQL syntax via `promtool check rules` on a generated
temporary rule file. If `promtool` is absent the check is explicitly skipped
with a SKIP line, not silently ignored.

Run:
  python3 scripts/ops/test_monitoring_dashboards.py
  python3 scripts/ops/test_monitoring_dashboards.py --self-test
  python3 scripts/ops/test_monitoring_dashboards.py --json

When run from an unpacked release tarball (BUILD_INFO.json at the root, no
Cargo.toml), the native Rust metric source
(crates/backend/postmaster/instaux/src/metrics.rs) is absent by design: normal
validation emits an explicit repo-only SKIP (exit 77, JSON status SKIP with
--json), while --self-test still runs offline against the packaged dashboard.
In a source checkout, missing inputs remain a hard failure (exit 1).
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
MONITORING = ROOT / "deploy" / "monitoring"
DASHBOARD_DIR = MONITORING / "dashboards"
DEFAULT_DASHBOARD = DASHBOARD_DIR / "pgrust-overview.json"
NATIVE_METRICS_RS = ROOT / "crates" / "backend" / "postmaster" / "instaux" / "src" / "metrics.rs"
REPO_ONLY_INPUTS = (NATIVE_METRICS_RS,)

# Explicit contract checklists. The parser derives the live sets from source;
# equality against these lists makes source/parser drift fail closed instead
# of silently widening the allowlist. Keep in sync with the repository files
# named in each comment.
EXPECTED_SQL_METRICS = {
    # deploy/monitoring/postgres_exporter.yml + metrics_queries.sql
    "pgrust_connections_current",
    "pgrust_connections_max",
    "pgrust_admission_gate_waiters",
    "pgrust_active_queries_over_60s",
    "pgrust_checksum_failures_total",
    "pgrust_replication_lag_seconds",
    "pgrust_replication_streaming_standbys",
    "pgrust_replication_expected_standbys",
    "pgrust_wal_receiver_connected",
    "pgrust_wal_archiver_failing",
    # W229 diagnostic Hearth page-pool accounting (optional pgrust_memory_pool
    # view; W223 schema kind/name/value/source/note). These are dashboard/export
    # gauges, not alert-contract metrics.
    "pgrust_memory_pool_pool_allocates",
    "pgrust_memory_pool_pool_on",
    "pgrust_memory_pool_hearth_default",
    "pgrust_memory_pool_global_build",
    "pgrust_memory_pool_claimed_bytes",
    "pgrust_memory_pool_warm_free_bytes",
    "pgrust_memory_pool_lazy_committed_bytes",
    "pgrust_memory_pool_in_use_total_bytes",
    "pgrust_memory_pool_moved_vmas_bytes",
    "pgrust_memory_pool_warm_target_bytes",
    "pgrust_memory_pool_idle_tail_default",
    "pgrust_memory_pool_idle_tail_switch",
    "pgrust_memory_pool_idle_tail_active",
    "pgrust_memory_pool_idle_tail_cuts_total",
    "pgrust_memory_pool_idle_tail_runs_total",
    "pgrust_memory_pool_idle_tail_bytes_total",
    "pgrust_memory_pool_idle_tail_defers_total",
    "pgrust_memory_pool_idle_tail_splits_total",
    "pgrust_memory_pool_idle_tail_stops_total",
    "pgrust_memory_pool_idle_tail_ns_total",
    "pgrust_memory_pool_idle_tail_max_ns",
    "pgrust_memory_pool_resident_bytes",
    "pgrust_memory_pool_resident_age_ms",
    "pgrust_memory_pool_warm_bytes",
    "pgrust_memory_pool_in_use_bytes",
    "pgrust_memory_pool_allocator_info",
}

EXPECTED_SQL_ALERT_METRICS = {
    # The 10 original alert-contract SQL metrics must remain referenced by
    # alerts.yml. The W229 pgrust_memory_pool_* diagnostics are dashboard/export
    # only (no new alert rule or threshold is shipped).
    "pgrust_connections_current",
    "pgrust_connections_max",
    "pgrust_admission_gate_waiters",
    "pgrust_active_queries_over_60s",
    "pgrust_checksum_failures_total",
    "pgrust_replication_lag_seconds",
    "pgrust_replication_streaming_standbys",
    "pgrust_replication_expected_standbys",
    "pgrust_wal_receiver_connected",
    "pgrust_wal_archiver_failing",
}

EXPECTED_NATIVE_AUX_METRICS = {
    # crates/backend/postmaster/instaux/src/metrics.rs (36 gauges; W195
    # live scrape emitted the 26 always/usually-present families; W257 adds
    # 7 optional HA lease gauges emitted only when pgrust.ha_lease_file is set)
    "pgrust_instance_aux_up",
    "pgrust_instance_aux_ready",
    "pgrust_instance_aux_probe_startup_ok",
    "pgrust_instance_aux_probe_live_ok",
    "pgrust_instance_aux_fenced",
    "pgrust_instance_aux_crash_restart",
    "pgrust_instance_aux_role_info",
    "pgrust_instance_aux_server_state_info",
    "pgrust_instance_aux_epoch",
    "pgrust_instance_aux_identity_info",
    "pgrust_instance_aux_timeline",
    "pgrust_instance_aux_sample_age_ms",
    "pgrust_instance_aux_liveness_seq",
    "pgrust_instance_aux_liveness_source_info",
    "pgrust_instance_aux_wal_budget_bytes",
    "pgrust_instance_aux_connections_current",
    "pgrust_instance_aux_connections_max",
    "pgrust_instance_aux_term",
    "pgrust_instance_aux_write_wedged",
    "pgrust_instance_aux_liveness_commit_age_ms",
    "pgrust_instance_aux_disk_data_total_bytes",
    "pgrust_instance_aux_disk_data_avail_bytes",
    "pgrust_instance_aux_disk_data_used_bytes",
    "pgrust_instance_aux_disk_wal_total_bytes",
    "pgrust_instance_aux_disk_wal_avail_bytes",
    "pgrust_instance_aux_disk_wal_used_bytes",
    "pgrust_instance_aux_lag_bytes",
    "pgrust_instance_aux_lag_ms",
    "pgrust_instance_aux_tls_not_after_timestamp_seconds",
    "pgrust_instance_aux_ha_lease_valid",
    "pgrust_instance_aux_ha_lease_remaining_ms",
    "pgrust_instance_aux_ha_lease_wall_remaining_ms",
    "pgrust_instance_aux_ha_lease_term",
    "pgrust_instance_aux_ha_lease_epoch",
    "pgrust_instance_aux_ha_lease_role_info",
    "pgrust_instance_aux_ha_lease_block_info",
}

EXPECTED_BRIDGE_ONLY_METRICS = {
    # deploy/monitoring/pgrust_aux_bridge.py (not emitted by native /metrics)
    "pgrust_instance_aux_scrape_timestamp_seconds",
    "pgrust_instance_aux_last_success_timestamp_seconds",
}

EXPECTED_WATCHER_METRICS = {
    # deploy/monitoring/pgrust_metrics_watcher.py (textfile via node_exporter)
    "pgrust_crash_log_events_total",
    "pgrust_memory_watchdog_tier_events_total",
    "pgrust_memory_governor_refused_total",
    "pgrust_memory_cancel_events_total",
    "pgrust_slow_query_log_events_total",
    "pgrust_connection_queue_timeouts_total",
    "pgrust_connection_queue_depth",
    "pgrust_admission_queue_depth",
    "pgrust_admission_active_queries",
    "pgrust_admission_stats_waiters",
    "pgrust_admission_stats_total_wait_ms",
    "pgrust_admission_stats_observed_timestamp_seconds",
    "pgrust_disk_path_present",
    "pgrust_disk_used_percent",
    "pgrust_disk_free_bytes",
    "pgrust_disk_total_bytes",
    "pgrust_disk_inodes_used_percent",
    "pgrust_healthcheck_exit_code",
    "pgrust_tls_cert_expiry_timestamp_seconds",
    "pgrust_watcher_last_run_timestamp_seconds",
    "pgrust_backup_last_exit_code",
    "pgrust_backup_last_success_timestamp_seconds",
    "pgrust_restore_drill_last_exit_code",
    "pgrust_restore_drill_last_success_timestamp_seconds",
    "pgrust_pitr_drill_last_exit_code",
    "pgrust_pitr_drill_last_success_timestamp_seconds",
}

EXPECTED_NODE_METRICS = {
    # node_exporter metrics referenced by alerts.yml
    "node_systemd_unit_state",
    "node_filesystem_avail_bytes",
    "node_filesystem_size_bytes",
    "node_filesystem_files",
    "node_filesystem_files_free",
    "node_memory_MemAvailable_bytes",
    "node_memory_MemTotal_bytes",
}

# PromQL keywords/functions/aggregators that are valid identifiers in an
# expression but are not metric names. Kept broad enough for standard queries
# while still failing closed on any unknown identifier.
PROMQL_NON_METRICS = {
    "abs", "absent", "absent_over_time", "acos", "acosh", "and", "asin",
    "asinh", "atan", "atan2", "atanh", "avg", "avg_over_time", "bool", "bottomk",
    "by", "ceil", "changes", "clamp", "clamp_max", "clamp_min", "cos", "cosh",
    "count", "count_over_time", "count_values", "day_of_month", "day_of_week",
    "day_of_year", "days_in_month", "deg", "delta", "deriv", "double_exponential_smoothing",
    "exp", "floor", "group", "group_left", "group_right", "histogram_avg",
    "histogram_count", "histogram_fraction", "histogram_quantile", "histogram_stddev",
    "histogram_stdvar", "histogram_sum", "holt_winters", "hour", "idelta",
    "ignoring", "increase", "irate", "label_join", "label_replace", "last_over_time",
    "ln", "log10", "log2", "mad_over_time", "max", "max_over_time", "min",
    "min_over_time", "minute", "month", "offset", "on", "or", "pi",
    "predict_linear", "present_over_time", "quantile", "quantile_over_time", "rad",
    "rate", "resets", "round", "scalar", "sgn", "sin", "sinh", "sort", "sort_desc",
    "sqrt", "stddev", "stddev_over_time", "stdvar", "stdvar_over_time", "sum",
    "sum_over_time", "tan", "tanh", "time", "timestamp", "topk", "unless",
    "vector", "without", "year",
}

ALLOWED_PANEL_TYPES = {
    "stat", "timeseries", "table", "gauge", "bargauge", "graph", "text",
    "logs", "heatmap", "state-timeline", "status-history", "piechart",
    "histogram", "trend", "row",
}

FORBIDDEN_KEY_NAMES = {
    "password", "passwd", "secret", "token", "apikey", "api_key",
    "authorization", "basic_auth", "basicauth", "client_secret",
}
SECRET_VALUE_PATTERNS = (
    re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----"),
    re.compile(r"(?i)\bBearer\s+[A-Za-z0-9._-]{8,}"),
    re.compile(r"[A-Za-z][A-Za-z0-9+.-]*://[^/\s:@]+:[^/\s@]+@"),
    re.compile(r"(?i)\b(?:password|passwd|secret|token|api[_-]?key)\s*[:=]\s*\S+"),
)
FORBIDDEN_SECRET_LITERALS = ("changeme", "placeholder-credential", "password123")

TEMPLATE_VAR_RE = re.compile(r"\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))")


class ContractError(Exception):
    pass


def _read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except OSError as exc:
        raise ContractError("cannot read %s: %s" % (path, exc)) from exc


def parse_sql_metrics_from_exporter(path: Path) -> set[str]:
    """Derive pgrust_* metric names from postgres_exporter custom-query YAML."""
    text = _read(path)
    metrics: set[str] = set()
    query_key = None
    in_metrics = False
    current_col = None
    current_usage = None

    def flush():
        nonlocal current_col, current_usage
        if query_key and current_col and current_usage != "LABEL":
            metrics.add("%s_%s" % (query_key, current_col))
        current_col = None
        current_usage = None

    for line in text.splitlines():
        if line and not line[0].isspace():
            flush()
            in_metrics = False
            m = re.match(r"^(pgrust_[a-z0-9_]+):\s*$", line)
            query_key = m.group(1) if m else None
            continue
        if not query_key:
            continue
        if re.match(r"^\s{2}metrics:\s*$", line):
            in_metrics = True
            continue
        if in_metrics:
            m = re.match(r'^\s{4}-\s+"?([A-Za-z_][A-Za-z0-9_]*)"?:\s*$', line)
            if m:
                flush()
                current_col = m.group(1)
                continue
            m = re.match(r'^\s+usage:\s*"?([A-Z]+)"?\s*$', line)
            if m and current_col:
                current_usage = m.group(1)
                continue
    flush()
    return metrics


def parse_alert_metrics(path: Path) -> tuple[set[str], list[str]]:
    """Extract metric identifiers from alert rule `expr` blocks."""
    lines = _read(path).splitlines()
    expressions: list[str] = []
    i = 0
    while i < len(lines):
        m = re.match(r"^(\s*)expr:\s*(.*)$", lines[i])
        if not m:
            i += 1
            continue
        indent = len(m.group(1))
        val = m.group(2).strip()
        if val in (">-", ">", "|-", "|", ""):
            parts: list[str] = []
            i += 1
            while i < len(lines):
                line = lines[i]
                stripped = line.strip()
                cur_indent = len(line) - len(line.lstrip())
                if stripped and re.match(r"^(?:for|labels|annotations|record|alert):", stripped) and cur_indent <= indent + 2:
                    break
                if not stripped:
                    i += 1
                    continue
                if stripped.startswith("#"):
                    i += 1
                    continue
                if cur_indent <= indent:
                    break
                parts.append(stripped)
                i += 1
            expressions.append(" ".join(parts))
            continue
        expressions.append(val)
        i += 1
    metrics: set[str] = set()
    for expr in expressions:
        for token in re.findall(r"(?<![A-Za-z0-9_])(?:pgrust|node)_[A-Za-z0-9_]+|(?<![A-Za-z0-9_])up(?![A-Za-z0-9_])", expr):
            metrics.add(token)
    return metrics, expressions


def parse_native_aux_metrics(path: Path) -> set[str]:
    text = _read(path)
    return set(re.findall(r'"(pgrust_instance_aux_[a-z0-9_]+)"', text))


def parse_bridge_metrics(path: Path) -> set[str]:
    text = _read(path)
    return set(re.findall(r'"(pgrust_instance_aux_[a-z0-9_]+)"', text))


def parse_watcher_metrics(path: Path) -> set[str]:
    text = _read(path)
    names = set(re.findall(r'"(pgrust_[a-z0-9_]+)"', text))
    prefixes = set(re.findall(r'"prefix":\s*"(pgrust_[a-z0-9_]+)"', text))
    for prefix in prefixes:
        names.discard(prefix)
        names.add(prefix + "_last_exit_code")
        names.add(prefix + "_last_success_timestamp_seconds")
    return {name for name in names if not name.endswith("_")}


def is_packaged_tarball() -> bool:
    return (ROOT / "BUILD_INFO.json").is_file() and not (ROOT / "Cargo.toml").is_file()


def missing_repo_only_inputs() -> list[str]:
    return [str(path.relative_to(ROOT)) for path in REPO_ONLY_INPUTS if not path.is_file()]


def build_contract(monitoring: Path = MONITORING, root: Path = ROOT) -> dict:
    sql = parse_sql_metrics_from_exporter(monitoring / "postgres_exporter.yml")
    if sql != EXPECTED_SQL_METRICS:
        raise ContractError(
            "postgres_exporter.yml SQL metric set drifted: missing=%s extra=%s"
            % (sorted(EXPECTED_SQL_METRICS - sql), sorted(sql - EXPECTED_SQL_METRICS))
        )
    if not EXPECTED_SQL_ALERT_METRICS <= sql:
        raise ContractError(
            "alert-contract SQL metrics missing from exporter: %s"
            % sorted(EXPECTED_SQL_ALERT_METRICS - sql)
        )
    sql_doc = _read(monitoring / "metrics_queries.sql")
    missing_doc = sorted(name for name in sql if name not in sql_doc)
    if missing_doc:
        raise ContractError("metrics_queries.sql missing SQL metric names: %s" % missing_doc)
    queries_sql = _read(monitoring / "queries.sql")
    if "pg_stat_activity" not in queries_sql or "pg_stat_replication" not in queries_sql:
        raise ContractError("queries.sql no longer contains expected observability queries")
    if "pgrust_memory_pool" not in queries_sql:
        raise ContractError("queries.sql no longer contains the W223/W229 pgrust_memory_pool query")
    exporter_yaml = _read(monitoring / "postgres_exporter.yml")
    if "FROM pgrust_memory_pool" not in exporter_yaml:
        raise ContractError("postgres_exporter.yml no longer queries pgrust_memory_pool")

    alert_metrics, alert_exprs = parse_alert_metrics(monitoring / "alerts.yml")
    missing_node = sorted(EXPECTED_NODE_METRICS - alert_metrics)
    if missing_node:
        raise ContractError("alerts.yml no longer references expected node metrics: %s" % missing_node)
    if "up" not in alert_metrics:
        raise ContractError("alerts.yml no longer references up metric")
    # Every alert-contract SQL metric should be referenced by alerts.yml.
    # W229 diagnostic memory-pool gauges are intentionally export/dashboard only.
    missing_alert_sql = sorted(EXPECTED_SQL_ALERT_METRICS - alert_metrics)
    if missing_alert_sql:
        raise ContractError("alerts.yml no longer references SQL metrics: %s" % missing_alert_sql)

    native = parse_native_aux_metrics(root / "crates/backend/postmaster/instaux/src/metrics.rs")
    if native != EXPECTED_NATIVE_AUX_METRICS:
        raise ContractError(
            "native instance_aux metric set drifted: missing=%s extra=%s"
            % (sorted(EXPECTED_NATIVE_AUX_METRICS - native), sorted(native - EXPECTED_NATIVE_AUX_METRICS))
        )
    bridge_all = parse_bridge_metrics(monitoring / "pgrust_aux_bridge.py")
    bridge_extra = bridge_all - native
    if bridge_extra != EXPECTED_BRIDGE_ONLY_METRICS:
        raise ContractError(
            "aux bridge-only metric set drifted: missing=%s extra=%s"
            % (sorted(EXPECTED_BRIDGE_ONLY_METRICS - bridge_extra), sorted(bridge_extra - EXPECTED_BRIDGE_ONLY_METRICS))
        )
    watcher = parse_watcher_metrics(monitoring / "pgrust_metrics_watcher.py")
    if watcher != EXPECTED_WATCHER_METRICS:
        raise ContractError(
            "watcher metric set drifted: missing=%s extra=%s"
            % (sorted(EXPECTED_WATCHER_METRICS - watcher), sorted(watcher - EXPECTED_WATCHER_METRICS))
        )
    allowed = alert_metrics | sql | native | bridge_all | watcher
    return {
        "allowed": allowed,
        "alert_metrics": alert_metrics,
        "alert_expressions": alert_exprs,
        "sql": sql,
        "native": native,
        "bridge_extra": bridge_extra,
        "bridge_all": bridge_all,
        "watcher": watcher,
        "node": set(EXPECTED_NODE_METRICS),
    }


def _strip_label_and_strings(expr: str) -> str:
    s = re.sub(r'"(?:\\.|[^"\\])*"', '""', expr)
    s = re.sub(r"\{[^{}]*\}", "", s)
    # Remove range/subquery duration selectors such as [5m] or [1h:30s].
    s = re.sub(r"\[[^\[\]]*\]", " ", s)
    # Remove grouping label lists: by (a, b), without (a), on (...), ignoring (...)
    s = re.sub(r"\b(?:by|without|on|ignoring|group_left|group_right)\s*\([^)]*\)", " ", s)
    return s


def extract_expr_metric_tokens(expr: str) -> set[str]:
    tokens: set[str] = set()
    for match in re.finditer(r"[A-Za-z_:][A-Za-z0-9_:]*", _strip_label_and_strings(expr)):
        token = match.group(0)
        if token in PROMQL_NON_METRICS:
            continue
        tokens.add(token)
    return tokens


def collect_template_refs(value, out: set[str]) -> None:
    if isinstance(value, str):
        for m in TEMPLATE_VAR_RE.finditer(value):
            name = m.group(1) or m.group(2)
            if name and not name.startswith("__"):
                out.add(name)
    elif isinstance(value, dict):
        for v in value.values():
            collect_template_refs(v, out)
    elif isinstance(value, list):
        for v in value:
            collect_template_refs(v, out)


def check_secrets(value, errors: list[str], path: str = "dashboard") -> None:
    if isinstance(value, dict):
        for key, item in value.items():
            if str(key).lower() in FORBIDDEN_KEY_NAMES:
                errors.append("forbidden credential-like key at %s.%s" % (path, key))
            check_secrets(item, errors, "%s.%s" % (path, key))
    elif isinstance(value, list):
        for idx, item in enumerate(value):
            check_secrets(item, errors, "%s[%d]" % (path, idx))
    elif isinstance(value, str):
        for pattern in SECRET_VALUE_PATTERNS:
            if pattern.search(value):
                errors.append("credential-like value at %s: %r" % (path, value[:80]))
                break
        for literal in FORBIDDEN_SECRET_LITERALS:
            if literal in value.lower():
                errors.append("placeholder credential literal at %s: %r" % (path, literal))


def validate_dashboard(
    path: Path,
    contract: dict | None = None,
    promtool_check: bool = True,
    root: Path = ROOT,
) -> dict:
    errors: list[str] = []
    report: dict = {"path": str(path), "errors": errors, "warnings": [], "metrics_used": []}

    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        errors.append("cannot read dashboard: %s" % exc)
        return report
    try:
        dash = json.loads(text)
    except json.JSONDecodeError as exc:
        errors.append("invalid JSON: %s" % exc)
        return report
    if not isinstance(dash, dict):
        errors.append("dashboard root must be a JSON object")
        return report

    if contract is None:
        try:
            contract = build_contract()
        except ContractError as exc:
            errors.append("metric contract error: %s" % exc)
            return report

    # Top-level metadata.
    schema = dash.get("schemaVersion")
    if not isinstance(schema, int) or schema < 36:
        errors.append("schemaVersion must be an integer >= 36, got %r" % (schema,))
    uid = dash.get("uid")
    if not isinstance(uid, str) or not re.match(r"^[A-Za-z0-9_-]+$", uid):
        errors.append("uid must match [A-Za-z0-9_-]+, got %r" % (uid,))
    elif path.stem != uid:
        errors.append("dashboard filename %r does not match uid %r" % (path.stem, uid))
    title = dash.get("title")
    if not isinstance(title, str) or not title.strip():
        errors.append("title must be a non-empty string")
    tags = dash.get("tags")
    if not isinstance(tags, list) or not tags or not all(isinstance(t, str) and t for t in tags):
        errors.append("tags must be a non-empty list of strings")
    elif "pgrust" not in tags:
        errors.append("tags must include 'pgrust'")
    if not isinstance(dash.get("panels"), list) or not dash["panels"]:
        errors.append("panels must be a non-empty list")
        return report

    # Templating/datasource.
    templating = dash.get("templating")
    variables = templating.get("list") if isinstance(templating, dict) else None
    if not isinstance(variables, list) or not variables:
        errors.append("templating.list must be a non-empty list")
        variables = []
    var_names: set[str] = set()
    ds_vars: list[dict] = []
    for idx, var in enumerate(variables):
        if not isinstance(var, dict):
            errors.append("templating.list[%d] must be an object" % idx)
            continue
        name = var.get("name")
        if not isinstance(name, str) or not name:
            errors.append("templating.list[%d] missing name" % idx)
            continue
        if name in var_names:
            errors.append("duplicate template variable name %r" % name)
        var_names.add(name)
        if var.get("type") == "datasource":
            ds_vars.append(var)
        # Query variable datasource references must use the datasource variable.
        if var.get("type") == "query":
            vds = var.get("datasource")
            if not (
                vds == "${datasource}"
                or (isinstance(vds, dict) and vds.get("type") == "prometheus" and vds.get("uid") == "${datasource}")
            ):
                errors.append("query variable %r datasource must reference ${datasource}" % name)
            if not (var.get("query") or var.get("definition")):
                errors.append("query variable %r missing query/definition" % name)
    if len(ds_vars) != 1 or ds_vars[0].get("name") != "datasource":
        errors.append("templating must define exactly one datasource variable named 'datasource'")
    else:
        dv = ds_vars[0]
        if str(dv.get("query", "")).lower() != "prometheus":
            errors.append("datasource variable query must be 'prometheus'")
        if dv.get("type") != "datasource":
            errors.append("datasource variable must have type 'datasource'")
    for required_var in ("datasource", "job", "instance"):
        if required_var not in var_names:
            errors.append("missing required template variable %r" % required_var)

    # Template variable references in variables themselves.
    for idx, var in enumerate(variables):
        refs: set[str] = set()
        collect_template_refs({k: v for k, v in var.items() if k != "name"}, refs)
        for ref in sorted(refs):
            if ref not in var_names:
                errors.append("templating.list[%d] (%s) references undefined variable $%s" % (idx, var.get("name"), ref))

    check_secrets(dash, errors)

    # Walk panels (including nested panels in collapsed rows).
    panels: list[dict] = []
    ids: dict[int, str] = {}
    panel_titles: set[str] = set()

    def walk(items, where):
        if not isinstance(items, list):
            errors.append("%s must be a list" % where)
            return
        for idx, panel in enumerate(items):
            if not isinstance(panel, dict):
                errors.append("%s[%d] must be an object" % (where, idx))
                continue
            panels.append(panel)
            pid = panel.get("id")
            if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0:
                errors.append("%s[%d] panel id must be a positive integer, got %r" % (where, idx, pid))
            elif pid in ids:
                errors.append("duplicate panel id %d (%r and %r)" % (pid, ids[pid], panel.get("title")))
            else:
                ids[pid] = str(panel.get("title"))
            ptype = panel.get("type")
            if ptype not in ALLOWED_PANEL_TYPES:
                errors.append("panel id %r has unexpected type %r" % (pid, ptype))
            ptitle = panel.get("title")
            if not isinstance(ptitle, str) or not ptitle.strip():
                errors.append("panel id %r missing non-empty title" % (pid,))
            elif ptype != "row":
                if ptitle in panel_titles:
                    errors.append("duplicate panel title %r" % ptitle)
                panel_titles.add(ptitle)
            gp = panel.get("gridPos")
            if not isinstance(gp, dict) or not all(isinstance(gp.get(k), int) for k in ("x", "y", "w", "h")):
                errors.append("panel id %r has invalid gridPos %r" % (pid, gp))
            else:
                if gp["x"] < 0 or gp["y"] < 0 or gp["w"] <= 0 or gp["h"] <= 0 or gp["x"] + gp["w"] > 24:
                    errors.append("panel id %r gridPos out of 24-column bounds: %r" % (pid, gp))
            if ptype == "row":
                if panel.get("collapsed") and panel.get("panels"):
                    walk(panel.get("panels"), "panel %r nested panels" % pid)
                continue
            pds = panel.get("datasource")
            if not (
                pds == "${datasource}"
                or (isinstance(pds, dict) and pds.get("type") == "prometheus" and pds.get("uid") == "${datasource}")
            ):
                errors.append("panel id %r datasource must reference ${datasource} (prometheus)" % pid)

    walk(dash.get("panels"), "panels")

    # Duplicate/overlap panel layout check.
    for i, a in enumerate(panels):
        ga = a.get("gridPos")
        if not isinstance(ga, dict) or not all(isinstance(ga.get(k), int) for k in ("x", "y", "w", "h")):
            continue
        for b in panels[i + 1:]:
            gb = b.get("gridPos")
            if not isinstance(gb, dict) or not all(isinstance(gb.get(k), int) for k in ("x", "y", "w", "h")):
                continue
            if not (
                ga["x"] + ga["w"] <= gb["x"]
                or gb["x"] + gb["w"] <= ga["x"]
                or ga["y"] + ga["h"] <= gb["y"]
                or gb["y"] + gb["h"] <= ga["y"]
            ):
                errors.append("panel gridPos overlap: %r and %r" % (a.get("title"), b.get("title")))

    # Targets/expressions and metric contract validation.
    exprs: list[tuple[object, str, str]] = []
    metric_tokens: set[str] = set()
    for panel in panels:
        if panel.get("type") == "row":
            continue
        pid = panel.get("id")
        targets = panel.get("targets")
        if not isinstance(targets, list) or not targets:
            errors.append("panel %r has no targets" % pid)
            continue
        refs: set[str] = set()
        for tidx, target in enumerate(targets):
            if not isinstance(target, dict):
                errors.append("panel %r target[%d] must be an object" % (pid, tidx))
                continue
            ref = target.get("refId")
            if not isinstance(ref, str) or not ref:
                errors.append("panel %r target[%d] missing refId" % (pid, tidx))
            elif ref in refs:
                errors.append("panel %r duplicate target refId %r" % (pid, ref))
            else:
                refs.add(ref)
            tds = target.get("datasource")
            if tds is not None and not (
                tds == "${datasource}"
                or (isinstance(tds, dict) and tds.get("type") == "prometheus" and tds.get("uid") == "${datasource}")
            ):
                errors.append("panel %r target %r datasource must reference ${datasource}" % (pid, ref))
            expr = target.get("expr")
            if not isinstance(expr, str) or not expr.strip():
                errors.append("panel %r target %r has empty expr" % (pid, ref))
                continue
            exprs.append((pid, str(ref), expr))
            var_refs: set[str] = set()
            collect_template_refs(expr, var_refs)
            for var in sorted(var_refs):
                if var not in var_names:
                    errors.append("panel %r target %r references undefined variable $%s" % (pid, ref, var))
            tokens = extract_expr_metric_tokens(expr)
            metric_tokens |= tokens
            unknown = sorted(tokens - contract["allowed"])
            if unknown:
                errors.append(
                    "panel %r target %r references unknown metric/identifier(s) %s in expr %r"
                    % (pid, ref, unknown, expr)
                )

    # Required dashboard coverage: SQL (36: 10 alert + 26 W229 pool diagnostic),
    # native aux (36 incl. W257 optional HA lease family), watcher (26).
    for label, required in (
        ("postgres_exporter SQL", contract["sql"]),
        ("native instance_aux /metrics", contract["native"]),
        ("watcher textfile", contract["watcher"]),
    ):
        missing = sorted(required - metric_tokens)
        if missing:
            errors.append("dashboard missing %s metric(s): %s" % (label, missing))
    # Bridge-only timestamps are supported; require them too if shipped.
    missing_bridge = sorted(contract["bridge_extra"] - metric_tokens)
    if missing_bridge:
        errors.append("dashboard missing aux bridge metric(s): %s" % missing_bridge)

    report["metrics_used"] = sorted(metric_tokens)
    report["panel_count"] = len(panels)
    report["target_count"] = len(exprs)
    report["schema_version"] = schema
    report["uid"] = uid
    report["title"] = title

    # Optional promtool syntax validation.
    promtool_status = "SKIP (promtool not available locally)"
    if promtool_check:
        exe = shutil.which("promtool")
        if not exe:
            pass
        else:
            rules_lines = ["groups:", "  - name: pgrust-dashboard-validator", "    rules:"]
            for idx, (_pid, _ref, expr) in enumerate(exprs, start=1):
                rules_lines.append("      - alert: DashboardExpr%03d" % idx)
                rules_lines.append("        expr: %s" % json.dumps(expr))
            with tempfile.TemporaryDirectory(prefix="pgrust-dash-promtool.") as tmp:
                rule_path = Path(tmp) / "dashboard_rules.yml"
                rule_path.write_text("\n".join(rules_lines) + "\n", encoding="utf-8")
                proc = subprocess.run(
                    [exe, "check", "rules", str(rule_path)],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    text=True,
                    timeout=60,
                )
            if proc.returncode != 0:
                errors.append("promtool check rules failed on dashboard expressions:\n%s" % proc.stdout.strip())
                promtool_status = "FAIL"
            else:
                promtool_status = "PASS (%d expressions)" % len(exprs)
    report["promtool"] = promtool_status
    return report


def run_self_test() -> int:
    """Exercise fail-closed behavior on temp mutations of the real dashboard."""
    failures: list[str] = []
    passed = 0

    def expect_failure(name: str, mutate):
        nonlocal passed
        try:
            base = json.loads(DEFAULT_DASHBOARD.read_text(encoding="utf-8"))
        except Exception as exc:  # pragma: no cover - diagnostic
            failures.append("%s: cannot load base dashboard: %s" % (name, exc))
            return
        with tempfile.TemporaryDirectory(prefix="pgrust-dash-selftest.") as tmp:
            out = Path(tmp) / DEFAULT_DASHBOARD.name
            mutate(base, out)
            report = validate_dashboard(out, promtool_check=False)
            if report["errors"]:
                passed += 1
                print("ok - %s rejected: %s" % (name, report["errors"][0].splitlines()[0]))
            else:
                failures.append("%s: mutation was accepted" % name)

    def first_target(panel):
        for p in panel["panels"]:
            if p.get("type") != "row" and p.get("targets"):
                return p["targets"][0]
        raise AssertionError("no target panel")

    def bad_json(_base, out: Path):
        out.write_text("{not json", encoding="utf-8")

    def unknown_metric(base, out: Path):
        first_target(base)["expr"] = 'pgrust_not_a_real_metric{job=~"$job"}'
        out.write_text(json.dumps(base), encoding="utf-8")

    def duplicate_id(base, out: Path):
        base["panels"][1]["id"] = base["panels"][0]["id"]
        out.write_text(json.dumps(base), encoding="utf-8")

    def undefined_var(base, out: Path):
        first_target(base)["expr"] = 'up{job=~"$undefined_job"}'
        out.write_text(json.dumps(base), encoding="utf-8")

    def bad_datasource(base, out: Path):
        base["panels"][1]["datasource"] = {"type": "prometheus", "uid": "hardcoded-prom"}
        out.write_text(json.dumps(base), encoding="utf-8")

    def missing_native(base, out: Path):
        for panel in base["panels"]:
            if panel.get("title") == "Aux disk bytes":
                panel["targets"] = [
                    t for t in panel["targets"]
                    if "wal_budget_bytes" not in t["expr"]
                ]
        out.write_text(json.dumps(base), encoding="utf-8")

    def secret_value(base, out: Path):
        base["description"] = "dsn password=supersecret"
        out.write_text(json.dumps(base), encoding="utf-8")

    def bad_grid(base, out: Path):
        base["panels"][1]["gridPos"]["w"] = 25
        out.write_text(json.dumps(base), encoding="utf-8")

    for name, mutate in (
        ("bad JSON", bad_json),
        ("unknown metric", unknown_metric),
        ("duplicate panel id", duplicate_id),
        ("undefined variable", undefined_var),
        ("hardcoded datasource", bad_datasource),
        ("generic PromQL metric", lambda base, out: (first_target(base).__setitem__("expr", 'sum(rate(random_metric[5m]))'), out.write_text(json.dumps(base), encoding="utf-8"))),
        ("secret value", secret_value),
        ("grid bounds", bad_grid),
    ):
        expect_failure(name, mutate)

    # Missing metric coverage: remove a required panel target and check coverage.
    def missing_metrics(base, out: Path):
        base["panels"] = [
            p for p in base["panels"]
            if p.get("title") not in ("Aux disk bytes", "Aux disk used percent")
        ]
        out.write_text(json.dumps(base), encoding="utf-8")

    expect_failure("missing required native metric", missing_metrics)

    # Missing W229 memory pool metric coverage: drop the pool bytes panel.
    def missing_pool_metrics(base, out: Path):
        base["panels"] = [
            p for p in base["panels"]
            if p.get("title") != "Memory pool bytes"
        ]
        out.write_text(json.dumps(base), encoding="utf-8")

    expect_failure("missing required memory pool metric", missing_pool_metrics)

    print("monitoring dashboards self-test: %d passed, %d failed" % (passed, len(failures)))
    for fail in failures:
        print("FAIL: %s" % fail, file=sys.stderr)
    return 0 if not failures else 1


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(
        description="Validate pgrust Grafana dashboards against metric contracts (stdlib only)."
    )
    parser.add_argument(
        "--dashboard",
        action="append",
        default=[],
        help="dashboard JSON path (repeatable; default: all deploy/monitoring/dashboards/*.json)",
    )
    parser.add_argument("--self-test", action="store_true", help="run fail-closed mutation self-tests")
    parser.add_argument("--no-promtool", action="store_true", help="skip optional promtool expression check")
    parser.add_argument("--json", action="store_true", help="emit machine-readable JSON summary")
    args = parser.parse_args(argv)

    if args.self_test:
        return run_self_test()

    missing = missing_repo_only_inputs()
    if missing:
        if is_packaged_tarball():
            if args.json:
                print(
                    json.dumps(
                        {
                            "status": "SKIP",
                            "reason": "repo-only native metric source absent from packaged tarball",
                            "missing": missing,
                        },
                        indent=2,
                        sort_keys=True,
                    )
                )
            else:
                print(
                    "monitoring dashboards: SKIP (repo-only native metric source absent "
                    "from packaged tarball: %s; run --self-test for the packaged "
                    "fail-closed mutation check)" % ", ".join(missing)
                )
            return 77
        print(
            "FAIL: metric contract: missing repo-only input(s): %s" % ", ".join(missing),
            file=sys.stderr,
        )
        return 1

    try:
        contract = build_contract()
    except ContractError as exc:
        print("FAIL: metric contract: %s" % exc, file=sys.stderr)
        return 1

    dashboards: list[Path] = []
    if args.dashboard:
        for item in args.dashboard:
            p = Path(item)
            dashboards.append(p if p.is_absolute() else (Path.cwd() / p))
    else:
        if not DEFAULT_DASHBOARD.is_file():
            print("FAIL: missing %s" % DEFAULT_DASHBOARD, file=sys.stderr)
            return 1
        dashboards = sorted(DASHBOARD_DIR.glob("*.json"))
        if DEFAULT_DASHBOARD not in dashboards:
            dashboards.insert(0, DEFAULT_DASHBOARD)

    reports = []
    failed = False
    for path in dashboards:
        report = validate_dashboard(path, contract=contract, promtool_check=not args.no_promtool)
        reports.append(report)
        if report["errors"]:
            failed = True

    summary = {
        "status": "FAIL" if failed else "PASS",
        "contract": {
            "sql_metrics": len(contract["sql"]),
            "native_aux_metrics": len(contract["native"]),
            "bridge_only_metrics": len(contract["bridge_extra"]),
            "watcher_metrics": len(contract["watcher"]),
            "alert_expressions": len(contract["alert_expressions"]),
            "allowed_metrics": len(contract["allowed"]),
        },
        "dashboards": reports,
    }
    if args.json:
        print(json.dumps(summary, indent=2, sort_keys=True))
    else:
        for report in reports:
            if report["errors"]:
                print("FAIL: %s" % report["path"], file=sys.stderr)
                for err in report["errors"]:
                    print("  - %s" % err, file=sys.stderr)
            else:
                print(
                    "OK: %s (uid=%s schemaVersion=%s panels=%s targets=%s metrics=%s)"
                    % (
                        report["path"],
                        report.get("uid"),
                        report.get("schema_version"),
                        report.get("panel_count"),
                        report.get("target_count"),
                        len(report.get("metrics_used", [])),
                    )
                )
            for warn in report.get("warnings", []):
                print("  %s" % warn)
            if report.get("promtool"):
                print("  promtool: %s" % report["promtool"])
        print(
            "monitoring dashboards: %s (contract: sql=%d native_aux=%d bridge_only=%d watcher=%d alert_exprs=%d allowed=%d)"
            % (
                summary["status"],
                summary["contract"]["sql_metrics"],
                summary["contract"]["native_aux_metrics"],
                summary["contract"]["bridge_only_metrics"],
                summary["contract"]["watcher_metrics"],
                summary["contract"]["alert_expressions"],
                summary["contract"]["allowed_metrics"],
            )
        )
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
