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


class DashboardValidatorTests(unittest.TestCase):
    def test_dashboard_validates_and_covers_contract_metrics(self):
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
        self.assertEqual(summary["contract"]["sql_metrics"], 10)
        self.assertEqual(summary["contract"]["native_aux_metrics"], 29)
        self.assertEqual(summary["contract"]["watcher_metrics"], 26)
        self.assertEqual(len(summary["dashboards"]), 1)
        report = summary["dashboards"][0]
        self.assertEqual(report["uid"], "pgrust-overview")
        self.assertEqual(report["errors"], [])
        self.assertGreaterEqual(report["panel_count"], 40)
        self.assertGreaterEqual(report["target_count"], 60)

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
        self.assertIn("monitoring dashboards self-test: 9 passed, 0 failed", proc.stdout)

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
