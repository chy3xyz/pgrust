#!/usr/bin/env python3
"""Offline tests for experimental_report.py netns-partition fail-closed validation.

Builds a synthetic valid W167 real kernel netns/netem/iptables drill report in
memory, checks it passes, then tampers with safety/anti-production/proof fields
and asserts the validator fails closed (exit 1). No server, Docker, netns or
network is used.
"""

import contextlib
import copy
import io
import os
import sys
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "scripts", "ci"))

import experimental_report  # noqa: E402

COMMITS = 2
BASE_ROWS = "100,101"
DELAYED_ROWS = "200,201"
ACKED_ROWS = BASE_ROWS + "," + DELAYED_ROWS


def valid_report():
    steps = []
    for name in ("feasibility_probe", "baseline_veth_sync", "netem_delay_sync",
                 "iptables_partition_sync_block", "restore_reconnect_catchup",
                 "netns_partition_drill_complete"):
        steps.append({"name": name, "status": "PASS", "seconds": 1, "detail": "synthetic"})
    return {
        "schema_version": 1,
        "drill": "netns_partition",
        "status": "PASS",
        "exit_code": 0,
        "started_at_utc": "2026-12-23T00:00:00Z",
        "finished_at_utc": "2026-12-23T00:00:10Z",
        "duration_seconds": 10,
        "error": "",
        "experimental_netns_partition": True,
        "production_supported": False,
        "automatic_failover": False,
        "automatic_fencing": False,
        "topology": ("single-host Linux network namespaces inside a disposable privileged container "
                     "(two netns plus veth pair; real kernel tc netem delay and iptables DROP; "
                     "not multi-host physical network, not HA consensus, no automatic failover or fencing)"),
        "gate": {
            "flag": "--experimental-netns-partition",
            "default_exit_code": 3,
            "live_flag_enabled": True,
        },
        "feasibility": {
            "kernel": "Linux 7.2.12-test aarch64",
            "root": True,
            "dropped_to_user": "postgres",
            "privilege_drop": True,
            "netns": True,
            "veth": True,
            "loopback": True,
            "netem": True,
            "iptables": True,
            "ip_version": "ip utility, iproute2-6.15.0",
            "tc_version": "tc utility, iproute2-6.15.0",
            "iptables_version": "iptables v1.8.11 (nf_tables)",
        },
        "pg_tools_version": "psql (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)",
        "pgrust_version": "pgrust 0.4-beta (PostgreSQL 18.6 compatible)",
        "network": {
            "primary_namespace": "w167p1-p",
            "standby_namespace": "w167p1-s",
            "primary_veth": "vp1",
            "standby_veth": "vs1",
            "primary_ip": "10.200.1.1",
            "standby_ip": "10.200.1.2",
            "prefix_len": 24,
            "veth_pair": True,
            "loopback_up": True,
        },
        "netem": {
            "applied": True,
            "removed": True,
            "delay_ms": 25,
            "direction": "bidirectional",
            "primary_qdisc": "qdisc netem 8001: root refcnt 19 limit 1000 delay 25ms",
            "standby_qdisc": "qdisc netem 8002: root refcnt 19 limit 1000 delay 25ms",
            "primary_packets_sent": 20,
            "standby_packets_sent": 22,
        },
        "latency": {
            "baseline": {
                "commits": COMMITS, "min_ms": 0.9, "avg_ms": 1.5,
                "p50_ms": 1.2, "p95_ms": 2.0, "p99_ms": 2.1, "max_ms": 2.1,
            },
            "delayed": {
                "commits": COMMITS, "min_ms": 51.0, "avg_ms": 52.0,
                "p50_ms": 51.5, "p95_ms": 53.0, "p99_ms": 53.2, "max_ms": 53.2,
            },
            "delay_observed": True,
            "delta_avg_ms": 50.5,
        },
        "baseline": {
            "rows": BASE_ROWS,
            "checksum": "2:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "sync_state": "sync",
            "sync_priority": 1,
            "standby_in_recovery": True,
            "checksum_match": True,
            "commits": COMMITS,
        },
        "delayed": {
            "rows": DELAYED_ROWS,
            "checksum": "2:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            "sync_state": "sync",
            "sync_priority": 1,
            "checksum_match": True,
            "commits": COMMITS,
        },
        "partition": {
            "method": "iptables DROP between primary and standby netns IPs",
            "rules": [
                "-P INPUT ACCEPT",
                "-P OUTPUT ACCEPT",
                "-A INPUT -s 10.200.1.2/32 -j DROP",
                "-A OUTPUT -d 10.200.1.2/32 -j DROP",
            ],
            "applied": True,
            "restored": True,
            "probe_blocked": True,
            "probe_output": "psql: error: connection to server failed: timeout expired",
            "blocked_wait_event": "SyncRep",
            "blocked_row": 300,
            "blocked_wait_ms": 1028,
            "blocked_canceled": True,
            "c_cancel_warning": True,
            "local_commit_after_cancel": True,
            "local_only_rows": "300,301",
            "local_only_commit_while_partitioned": True,
            "standby_in_recovery": True,
            "no_silent_ack": True,
            "old_primary_writable": True,
            "walsender_disconnected": True,
            "old_walsender_pid": "1064",
            "new_walsender_pid": "1090",
        },
        "recovery": {
            "network_restored": True,
            "iptables_rules_removed": True,
            "reconnect_ms": 1052,
            "catch_up_ms": 18,
            "walsender_reconnected": True,
            "acked_rows": ACKED_ROWS,
            "acked_checksum": "4:cccccccccccccccccccccccccccccccc",
            "acked_rows_preserved": True,
            "acked_checksum_match": True,
            "local_only_rows_replicated": True,
            "local_only_checksum": "2:dddddddddddddddddddddddddddddddd",
            "local_only_checksum_match": True,
            "resumed_sync_rows": "400,401",
            "resumed_sync_checksum": "2:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
            "resumed_sync_ack": True,
            "resumed_sync_checksum_match": True,
            "sync_state": "sync",
            "standby_in_recovery": True,
            "final_checksum": "9:ffffffffffffffffffffffffffffffff",
            "final_checksum_match": True,
            "final_rows_count": 2 * COMMITS + 5,
        },
        "steps": steps,
        "cleanup": {
            "performed": True,
            "processes_stopped": True,
            "netns_removed": True,
            "veth_removed": True,
            "qdisc_removed": True,
            "iptables_removed": True,
        },
    }


def render_ok(report):
    out = io.StringIO()
    err = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        experimental_report.RENDERERS["netns-partition"](report, "synthetic.json")
    return out.getvalue()


def render_fails(report):
    try:
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            experimental_report.RENDERERS["netns-partition"](report, "synthetic.json")
    except SystemExit as exc:
        return exc.code == 1
    return False


class NetnsPartitionReportTests(unittest.TestCase):
    def test_valid_report_passes(self):
        text = render_ok(valid_report())
        self.assertIn("EXPERIMENTAL", text)
        self.assertIn("not** multi-host physical network/HA consensus/fencing evidence", text)
        self.assertIn("SyncRep", text)
        self.assertIn("netem", text)

    def test_rejects_production_or_automatic_claims(self):
        for field in ("production_supported", "automatic_failover", "automatic_fencing"):
            report = valid_report()
            report[field] = True
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["experimental_netns_partition"] = False
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["topology"] = "multi-host production network failover cluster"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["status"] = "PASS_WITH_SKIPS"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["exit_code"] = 3
        self.assertTrue(render_fails(report))

    def test_rejects_gate_tampering(self):
        for field, value in (("flag", "--force"), ("default_exit_code", 0),
                             ("live_flag_enabled", False)):
            report = valid_report()
            report["gate"][field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_feasibility_tampering(self):
        for field in ("netns", "veth", "loopback", "netem", "iptables",
                      "root", "privilege_drop"):
            report = valid_report()
            report["feasibility"][field] = False
            self.assertTrue(render_fails(report), field)
        for field in ("kernel", "ip_version", "tc_version", "iptables_version",
                      "dropped_to_user"):
            report = valid_report()
            report["feasibility"][field] = ""
            self.assertTrue(render_fails(report), field)

    def test_rejects_network_tampering(self):
        report = valid_report()
        report["network"]["primary_namespace"] = report["network"]["standby_namespace"]
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["network"]["primary_veth"] = report["network"]["standby_veth"]
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["network"]["primary_ip"] = report["network"]["standby_ip"]
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["network"]["prefix_len"] = 16
        self.assertTrue(render_fails(report))
        for field in ("veth_pair", "loopback_up"):
            report = valid_report()
            report["network"][field] = False
            self.assertTrue(render_fails(report), field)

    def test_rejects_netem_tampering(self):
        for field in ("applied", "removed"):
            report = valid_report()
            report["netem"][field] = False
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["netem"]["delay_ms"] = 0
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["netem"]["direction"] = "one-way"
        self.assertTrue(render_fails(report))
        for field in ("primary_qdisc", "standby_qdisc"):
            report = valid_report()
            report["netem"][field] = "qdisc noqueue 0: root"
            self.assertTrue(render_fails(report), field)
        for field in ("primary_packets_sent", "standby_packets_sent"):
            report = valid_report()
            report["netem"][field] = 0
            self.assertTrue(render_fails(report), field)

    def test_rejects_latency_tampering(self):
        report = valid_report()
        report["latency"]["delay_observed"] = False
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["latency"]["delayed"]["avg_ms"] = 1.4
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["latency"]["delta_avg_ms"] = 1.0
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["latency"]["baseline"]["p95_ms"] = 99.0
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["baseline"]["checksum_match"] = False
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["delayed"]["sync_state"] = "async"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["delayed"]["rows"] = "200"
        self.assertTrue(render_fails(report))

    def test_rejects_partition_tampering(self):
        for field in ("applied", "restored", "probe_blocked", "blocked_canceled",
                      "c_cancel_warning", "local_commit_after_cancel",
                      "local_only_commit_while_partitioned", "standby_in_recovery",
                      "no_silent_ack", "old_primary_writable", "walsender_disconnected"):
            report = valid_report()
            report["partition"][field] = False
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["partition"]["blocked_wait_event"] = "ClientRead"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["partition"]["blocked_wait_ms"] = 1
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["partition"]["local_only_rows"] = "301"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["partition"]["new_walsender_pid"] = report["partition"]["old_walsender_pid"]
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["partition"]["rules"] = ["-P INPUT ACCEPT", "-P OUTPUT ACCEPT"]
        self.assertTrue(render_fails(report))

    def test_rejects_recovery_tampering(self):
        for field in ("network_restored", "iptables_rules_removed", "walsender_reconnected",
                      "acked_rows_preserved", "acked_checksum_match",
                      "local_only_rows_replicated", "local_only_checksum_match",
                      "resumed_sync_ack", "resumed_sync_checksum_match",
                      "standby_in_recovery", "final_checksum_match"):
            report = valid_report()
            report["recovery"][field] = False
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["recovery"]["sync_state"] = "async"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["recovery"]["acked_rows"] = BASE_ROWS
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["recovery"]["resumed_sync_rows"] = "400"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["recovery"]["final_rows_count"] = 7
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["recovery"]["acked_checksum"] = ""
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["recovery"]["reconnect_ms"] = -1
        self.assertTrue(render_fails(report))

    def test_rejects_step_and_cleanup_tampering(self):
        report = valid_report()
        report["steps"][2]["status"] = "FAIL"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["steps"] = [s for s in report["steps"] if s["name"] != "restore_reconnect_catchup"]
        self.assertTrue(render_fails(report))
        for field in ("performed", "processes_stopped", "netns_removed",
                      "veth_removed", "qdisc_removed", "iptables_removed"):
            report = valid_report()
            report["cleanup"][field] = False
            self.assertTrue(render_fails(report), field)


if __name__ == "__main__":
    unittest.main()
