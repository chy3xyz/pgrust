#!/usr/bin/env python3
"""Regression tests for the W217 monitoring dashboard validator.

Stdlib-only unittest. Runs the shipped static validator in scripts/ops/ against
the Grafana dashboard artifact and its fail-closed self-tests.
Run: python3 -m unittest discover -s deploy/monitoring/tests -p 'test_*.py' -v
"""

import json
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
VALIDATOR = ROOT / "scripts" / "ops" / "test_monitoring_dashboards.py"
DASHBOARD = ROOT / "deploy" / "monitoring" / "dashboards" / "pgrust-overview.json"
NATIVE_METRICS_RS = ROOT / "crates" / "backend" / "postmaster" / "instaux" / "src" / "metrics.rs"
PACKAGED_LAYOUT = (ROOT / "BUILD_INFO.json").is_file() and not (ROOT / "Cargo.toml").is_file()


class DashboardValidatorTests(unittest.TestCase):
    def test_dashboard_validates_and_covers_contract_metrics(self):
        if PACKAGED_LAYOUT and not NATIVE_METRICS_RS.is_file():
            self.skipTest(
                "repo-only native metric source absent from packaged tarball: "
                "crates/backend/postmaster/instaux/src/metrics.rs"
            )
        proc = subprocess.run(
            [sys.executable, str(VALIDATOR), "--json"],
            cwd=str(ROOT),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
        summary = json.loads(proc.stdout)
        self.assertEqual(summary["status"], "PASS")
        self.assertEqual(summary["contract"]["sql_metrics"], 36)
        self.assertEqual(summary["contract"]["native_aux_metrics"], 36)
        self.assertEqual(summary["contract"]["watcher_metrics"], 26)
        self.assertEqual(len(summary["dashboards"]), 1)
        report = summary["dashboards"][0]
        self.assertEqual(report["uid"], "pgrust-overview")
        self.assertEqual(report["errors"], [])
        self.assertGreaterEqual(report["panel_count"], 67)
        self.assertGreaterEqual(report["target_count"], 112)
        self.assertEqual(len(report["metrics_used"]), 108)
        for metric in (
            "pgrust_memory_pool_claimed_bytes",
            "pgrust_memory_pool_warm_free_bytes",
            "pgrust_memory_pool_in_use_total_bytes",
            "pgrust_memory_pool_in_use_bytes",
            "pgrust_memory_pool_warm_bytes",
            "pgrust_memory_pool_lazy_committed_bytes",
            "pgrust_memory_pool_resident_bytes",
            "pgrust_memory_pool_resident_age_ms",
            "pgrust_memory_pool_idle_tail_active",
            "pgrust_memory_pool_idle_tail_runs_total",
            "pgrust_memory_pool_idle_tail_bytes_total",
            "pgrust_memory_pool_allocator_info",
        ):
            self.assertIn(metric, report["metrics_used"])

    def test_memory_pool_exporter_queries_and_mirror(self):
        exporter = (ROOT / "deploy" / "monitoring" / "postgres_exporter.yml").read_text(
            encoding="utf-8"
        )
        manual = (ROOT / "deploy" / "monitoring" / "metrics_queries.sql").read_text(
            encoding="utf-8"
        )
        queries = (ROOT / "deploy" / "monitoring" / "queries.sql").read_text(
            encoding="utf-8"
        )
        for text in (exporter, manual):
            self.assertIn("FROM pgrust_memory_pool", text)
            self.assertIn("pgrust_memory_pool_resident", text)
            self.assertIn("kind IN ('pool', 'warm', 'idle_tail')", text)
            self.assertIn("HAVING COUNT(*) > 0", text)
        for key in (
            "pgrust_memory_pool:",
            "pgrust_memory_pool_resident:",
            "pgrust_memory_pool_warm:",
            "pgrust_memory_pool_in_use:",
            "pgrust_memory_pool_allocator:",
        ):
            self.assertIn(key, exporter)
        for column in (
            "claimed_bytes:",
            "idle_tail_runs_total:",
            "idle_tail_bytes_total:",
            "idle_tail_active:",
            "pool_allocates:",
        ):
            self.assertIn(column, exporter)
        for metric in (
            "pgrust_memory_pool_claimed_bytes",
            "pgrust_memory_pool_idle_tail_runs_total",
            "pgrust_memory_pool_resident_bytes",
            "pgrust_memory_pool_in_use_bytes",
            "pgrust_memory_pool_warm_bytes",
            "pgrust_memory_pool_allocator_info",
        ):
            self.assertIn(metric, manual)
        self.assertIn("FROM pgrust_memory_pool", queries)

    def test_validator_self_test_rejects_mutations(self):
        proc = subprocess.run(
            [sys.executable, str(VALIDATOR), "--self-test"],
            cwd=str(ROOT),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
        self.assertIn("monitoring dashboards self-test: 10 passed, 0 failed", proc.stdout)

    def test_dashboard_artifact_and_provisioning_safe(self):
        data = json.loads(DASHBOARD.read_text(encoding="utf-8"))
        self.assertEqual(data["uid"], "pgrust-overview")
        self.assertEqual(data["schemaVersion"], 39)
        self.assertIn("pgrust", data["tags"])
        rendered = json.dumps(data)
        self.assertNotIn("hardcoded-prom", rendered)
        provisioning = DASHBOARD.parent / "dashboards-provisioning.yaml"
        self.assertTrue(provisioning.is_file())
        text = provisioning.read_text(encoding="utf-8")
        self.assertIn("apiVersion: 1", text)
        self.assertNotIn("password", text.lower())


if __name__ == "__main__":
    unittest.main()
