#!/usr/bin/env python3
"""Offline tests for experimental_report.py ha-quorum fail-closed validation.

Builds a synthetic valid W163 quorum+fencing drill report in memory, checks it
passes, then tampers with each safety/anti-production-claim field and asserts
the validator fails closed (exit 1). No server, Docker, or network is used.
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


def valid_report():
    votes = []
    witness_ports = [55461, 55462, 55463]
    specs = {
        "initial_lease": (1, "primary"),
        "primary_renewal_minority": (1, "primary"),
        "minority_promotion": (2, "standby"),
        "stale_epoch_promotion": (1, "standby"),
        "majority_promotion": (2, "standby"),
    }
    for scenario, (epoch, candidate) in specs.items():
        for idx, port in enumerate(witness_ports, start=1):
            if scenario == "initial_lease":
                decision, code = "GRANTED", ""
            elif scenario == "primary_renewal_minority":
                decision, code = (("GRANTED", "") if idx == 1 else ("UNAVAILABLE", "CONNECT_FAILED"))
            elif scenario == "minority_promotion":
                decision, code = (("GRANTED", "") if idx == 1 else ("UNAVAILABLE", "CONNECT_FAILED"))
            elif scenario == "stale_epoch_promotion":
                decision, code = "REFUSED", "STALE_EPOCH"
            else:
                decision, code = (("GRANTED", "") if idx <= 2 else ("UNAVAILABLE", "CONNECT_FAILED"))
            votes.append({
                "scenario": scenario,
                "epoch": epoch,
                "candidate": candidate,
                "witness": "w%d" % idx,
                "port": port,
                "decision": decision,
                "code": code,
                "response": "%s term=%d candidate=%s" % (decision, epoch, candidate),
            })
    steps = []
    for name in ("initial_lease", "cluster_sync_acked", "lease_loss_minority",
                 "stale_epoch_refusal", "fence_old_primary",
                 "fenced_promotion_tli_bump", "rebuild_rejoin_sync",
                 "quorum_drill_complete"):
        steps.append({"name": name, "status": "PASS", "seconds": 1, "detail": "synthetic"})
    return {
        "schema_version": 1,
        "drill": "ha_quorum_fencing",
        "status": "PASS",
        "exit_code": 0,
        "started_at_utc": "2026-12-23T00:00:00Z",
        "finished_at_utc": "2026-12-23T00:00:10Z",
        "duration_seconds": 10,
        "error": "",
        "experimental_ha_quorum": True,
        "production_supported": False,
        "automatic_failover": False,
        "automatic_fencing": False,
        "consensus_simulation": True,
        "topology": ("single-host shared-localhost 3-voter witness simulation "
                     "(3 independent Perl TCP witnesses with per-witness file-backed state; "
                     "not Byzantine/network-partition consensus, no STONITH/hardware fencing, "
                     "no multi-host quorum)"),
        "gate": {
            "flag": "--experimental-ha-quorum",
            "default_exit_code": 3,
            "live_flag_enabled": True,
            "manual_gated_promotion": True,
        },
        "quorum": {
            "voters": 3,
            "majority": 2,
            "model": "single-host-localhost-tcp-witness-simulation",
            "normal_available_voters": 3,
            "initial_lease": {"epoch": 1, "candidate": "primary", "grants": 3,
                              "votes_required": 2, "majority": True, "granted": True},
            "primary_renewal_minority": {"epoch": 1, "candidate": "primary", "grants": 1,
                                         "votes_required": 2, "majority": False,
                                         "granted": False, "refusal_code": "NO_MAJORITY",
                                         "refusal_reason": "1/3 witness grants"},
            "minority_promotion": {"epoch": 2, "candidate": "standby", "grants": 1,
                                   "votes_required": 2, "majority": False,
                                   "granted": False, "refusal_code": "NO_MAJORITY",
                                   "refusal_reason": "1/3 witness grants"},
            "stale_epoch_promotion": {"epoch": 1, "candidate": "standby", "grants": 0,
                                      "votes_required": 2, "majority": False,
                                      "granted": False, "refusal_code": "STALE_EPOCH",
                                      "refusal_reason": "stale term"},
            "majority_promotion": {"epoch": 2, "candidate": "standby", "grants": 2,
                                   "votes_required": 2, "majority": True, "granted": True},
        },
        "lease_epochs": {
            "initial": 1,
            "new": 2,
            "monotonic": True,
            "primary_renewal_without_quorum": True,
            "stale_epoch_rejected": True,
        },
        "quorum_votes": votes,
        "minority_refusal": {
            "attempted": True, "refused": True, "epoch": 2, "candidate": "standby",
            "grants": 1, "votes_required": 2, "refusal_code": "NO_MAJORITY",
            "refusal_reason": "1/3 witness grants", "promotion_not_attempted": True,
            "timeline_unchanged": True, "standby_in_recovery": True,
        },
        "stale_epoch_rejection": {
            "attempted": True, "refused": True, "epoch": 1, "candidate": "standby",
            "grants": 0, "votes_required": 2, "refusal_code": "STALE_EPOCH",
            "refusal_reason": "stale term", "promotion_not_attempted": True,
            "timeline_unchanged": True, "standby_in_recovery": True,
        },
        "fence": {
            "performed": True, "action": "SIGSTOP process tree", "policy": "manual-sigstop",
            "before_promotion": True, "old_primary_stopped_before_promotion": True,
            "old_primary_stopped_after_fence": True, "post_fence_write_probe": "timeout",
            "old_primary_accepted_write_after_fence": False,
            "post_promotion_write_probe": "timeout",
            "old_primary_accepted_write_after_promotion": False,
        },
        "promotion": {
            "allowed": True, "performed": True,
            "allowed_reason": "quorum majority epoch 2 granted (2/3 voters) and old primary manually fenced (SIGSTOP) before promote",
            "pg_promote_result": "t", "fence_before_promote": True,
            "quorum_majority": True, "quorum_epoch": 2,
            "refused_minority": True, "refused_minority_reason": "NO_MAJORITY",
            "refused_stale_epoch": True, "refused_stale_epoch_reason": "STALE_EPOCH",
            "refused_attempt_created_timeline": False,
            "copied_sync_names": "s1", "copied_sync_names_cleared": True,
            "post_promote_rows": "904",
        },
        "old_timeline": 1,
        "new_timeline": 2,
        "timeline_bumped": True,
        "acked_rows": "900,901",
        "acked_checksum": "2:deadbeef",
        "local_only_rows": "902",
        "acked_rows_preserved": True,
        "local_only_absent_on_promoted": True,
        "no_dual_writable_rows": True,
        "blocked_sync": {
            "wait_event": "SyncRep",
            "canceled_without_sync_ack": True,
            "local_commit_after_cancel": True,
            "local_only_row": 902,
        },
        "rejoin": {
            "rebuilt_via_pg_basebackup": True, "pg_verifybackup": True,
            "timeline_replaced": True, "received_tli": 2, "caught_up": True,
            "checksum": "5:feedface", "async_state": "async", "sync_state": "sync",
            "acked_rows_preserved": True, "local_only_excluded": True,
            "new_sync_rows": "910,911,912", "new_sync_checksum": "3:cafebabe",
            "new_sync_rows_replicated": True, "final_checksum": "8:f00dface",
        },
        "steps": steps,
    }


def render_ok(report):
    out = io.StringIO()
    err = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        experimental_report.RENDERERS["ha-quorum"](report, "synthetic.json")
    return out.getvalue()


def render_fails(report):
    try:
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            experimental_report.RENDERERS["ha-quorum"](report, "synthetic.json")
    except SystemExit as exc:
        return exc.code == 1
    return False


class HaQuorumReportTests(unittest.TestCase):
    def test_valid_report_passes(self):
        text = render_ok(valid_report())
        self.assertIn("EXPERIMENTAL", text)
        self.assertIn("not** consensus/production HA/fencing/STONITH evidence", text)
        self.assertIn("NO_MAJORITY", text)
        self.assertIn("STALE_EPOCH", text)

    def test_rejects_production_or_automatic_claims(self):
        for field in ("production_supported", "automatic_failover", "automatic_fencing"):
            report = valid_report()
            report[field] = True
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["experimental_ha_quorum"] = False
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["consensus_simulation"] = False
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["topology"] = "multi-host production Raft quorum"
        self.assertTrue(render_fails(report))

    def test_rejects_gate_tampering(self):
        for field, value in (("flag", "--force"), ("default_exit_code", 0),
                             ("live_flag_enabled", False), ("manual_gated_promotion", False)):
            report = valid_report()
            report["gate"][field] = value
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["status"] = "PASS_WITH_GATED"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["exit_code"] = 3
        self.assertTrue(render_fails(report))

    def test_rejects_quorum_majority_tampering(self):
        for path in (("voters", 2), ("majority", 1), ("model", "raft"),
                     ("normal_available_voters", 2)):
            report = valid_report()
            report["quorum"][path[0]] = path[1]
            self.assertTrue(render_fails(report), path)
        for scenario in ("initial_lease", "majority_promotion"):
            report = valid_report()
            report["quorum"][scenario]["grants"] = 1
            self.assertTrue(render_fails(report), scenario)
            report = valid_report()
            report["quorum"][scenario]["granted"] = False
            self.assertTrue(render_fails(report), scenario)

    def test_rejects_minority_refusal_tampering(self):
        report = valid_report()
        report["quorum"]["minority_promotion"]["granted"] = True
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["quorum"]["minority_promotion"]["grants"] = 2
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["minority_refusal"]["refused"] = False
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["minority_refusal"]["promotion_not_attempted"] = False
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["minority_refusal"]["refusal_code"] = "STALE_EPOCH"
        self.assertTrue(render_fails(report))
        report = valid_report()
        for vote in report["quorum_votes"]:
            if vote["scenario"] == "minority_promotion" and vote["decision"] == "GRANTED":
                vote["decision"] = "REFUSED"
        self.assertTrue(render_fails(report))

    def test_rejects_stale_epoch_tampering(self):
        for field, value in (("refused", False), ("grants", 2), ("refusal_code", "NO_MAJORITY"),
                             ("timeline_unchanged", False)):
            report = valid_report()
            report["stale_epoch_rejection"][field] = value
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["quorum"]["stale_epoch_promotion"]["granted"] = True
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["lease_epochs"]["stale_epoch_rejected"] = False
        self.assertTrue(render_fails(report))
        report = valid_report()
        for vote in report["quorum_votes"]:
            if vote["scenario"] == "stale_epoch_promotion":
                vote["code"] = "NO_MAJORITY"
        self.assertTrue(render_fails(report))

    def test_rejects_renewal_without_quorum_tampering(self):
        report = valid_report()
        report["quorum"]["primary_renewal_minority"]["granted"] = True
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["lease_epochs"]["primary_renewal_without_quorum"] = False
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["quorum"]["primary_renewal_minority"]["refusal_code"] = "STALE_EPOCH"
        self.assertTrue(render_fails(report))

    def test_rejects_fence_before_promote_tampering(self):
        for field, value in (("performed", False), ("before_promotion", False),
                             ("old_primary_stopped_before_promotion", False),
                             ("old_primary_stopped_after_fence", False),
                             ("old_primary_accepted_write_after_fence", True),
                             ("old_primary_accepted_write_after_promotion", True),
                             ("post_fence_write_probe", ""),
                             ("policy", "automatic-stonith"),
                             ("action", "kill")):
            report = valid_report()
            report["fence"][field] = value
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["promotion"]["fence_before_promote"] = False
        self.assertTrue(render_fails(report))

    def test_rejects_promotion_and_timeline_tampering(self):
        for field, value in (("allowed", False), ("performed", False),
                             ("pg_promote_result", "f"),
                             ("refused_minority", False),
                             ("refused_stale_epoch", False),
                             ("refused_attempt_created_timeline", True),
                             ("copied_sync_names_cleared", False),
                             ("quorum_epoch", 1)):
            report = valid_report()
            report["promotion"][field] = value
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["promotion"]["allowed_reason"] = "manual"
        self.assertTrue(render_fails(report))
        for field, value in (("old_timeline", 2), ("new_timeline", 3), ("timeline_bumped", False)):
            report = valid_report()
            report[field] = value
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["lease_epochs"]["new"] = 3
        self.assertTrue(render_fails(report))

    def test_rejects_acked_local_only_and_dual_writable_tampering(self):
        for field, value in (("acked_rows", "900"), ("local_only_rows", ""),
                             ("acked_checksum", ""), ("acked_rows_preserved", False),
                             ("local_only_absent_on_promoted", False),
                             ("no_dual_writable_rows", False)):
            report = valid_report()
            report[field] = value
            self.assertTrue(render_fails(report), field)
        for field, value in (("wait_event", "IO"), ("canceled_without_sync_ack", False),
                             ("local_commit_after_cancel", False), ("local_only_row", 900)):
            report = valid_report()
            report["blocked_sync"][field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_rejoin_tampering(self):
        for field, value in (("rebuilt_via_pg_basebackup", False), ("pg_verifybackup", False),
                             ("timeline_replaced", False), ("received_tli", 1),
                             ("caught_up", False), ("checksum", ""),
                             ("async_state", "sync"), ("sync_state", "async"),
                             ("acked_rows_preserved", False), ("local_only_excluded", False),
                             ("new_sync_rows", "910,911"), ("new_sync_checksum", ""),
                             ("new_sync_rows_replicated", False), ("final_checksum", "")):
            report = valid_report()
            report["rejoin"][field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_step_and_vote_tampering(self):
        report = valid_report()
        report["steps"] = [s for s in report["steps"] if s["name"] != "fence_old_primary"]
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["steps"][0]["status"] = "FAIL"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["quorum_votes"] = report["quorum_votes"][:6]
        self.assertTrue(render_fails(report))
        report = valid_report()
        del report["quorum_votes"][0]["decision"]
        self.assertTrue(render_fails(report))

    def test_cli_uses_fail_closed_exit_codes(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(experimental_report.main(["experimental_report.py", "--help"]), 0)
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(experimental_report.main(["experimental_report.py", "ha-quorum"]), 2)
            self.assertEqual(experimental_report.main(["experimental_report.py", "bogus", "x"]), 2)


if __name__ == "__main__":
    unittest.main()
