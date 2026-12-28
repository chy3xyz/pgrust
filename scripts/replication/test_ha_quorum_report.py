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



def add_w220_fields(report):
    """Attach W220 fencing-provider/failure-detector/RTO/RPO/SLA fields."""
    report["fencing_kind"] = "manual_sigstop"
    report["fencing_provider"] = "manual_sigstop"
    report["fencing_command_configured"] = False
    report["fencing_scope"] = "local_process_tree"
    report["config"] = {
        "timeout_seconds": 30,
        "fencing_timeout_seconds": 10,
        "bounded": True,
        "rto_scope": "single-host disposable lab observation only; not production SLA",
    }
    report["failure_detection"] = {
        "model": "bounded-probe-disposable-coordinator-manual-driver",
        "probes": ["witness_lease_renewal_majority",
                   "witness_promotion_majority",
                   "replication_sync_state",
                   "old_primary_process_table"],
        "positive": {
            "detected": True,
            "signal": "primary_replication_partitioned_witness_minority_refusal_stale_epoch_refused_then_majority_epoch_2_granted",
            "failure_injected_at_ms": 1000,
            "detected_at_ms": 1500,
        },
    }
    report["fence"].update({
        "kind": "manual_sigstop",
        "provider": "manual_sigstop",
        "scope": "local_process_tree",
        "command_configured": False,
        "timeout_seconds": 10,
        "result": "confirmed",
        "timed_out": False,
        "evidence_captured": False,
        "durations_ms": 150,
        "output_excerpt": "",
        "exit_code": "0",
        "fence_confirmed_before_promotion": True,
    })
    report["negative_fence_failure"] = {
        "injected": True,
        "scenario": "majority_epoch_2_available_inject_manual_sigstop_fence_failure",
        "failure_signal": "fence_confirmation_missing_after_quorum_majority_epoch_2",
        "quorum_granted": True,
        "quorum_epoch": 2,
        "quorum_grants": 2,
        "fence_provider": "manual_sigstop",
        "fence_command_configured": False,
        "fence_timeout_seconds": 10,
        "fence_attempted": True,
        "fence_confirmed": False,
        "fence_action": "simulated-manual-sigstop-failure",
        "fence_error": "simulated fence command failure: manual SIGSTOP shim did not confirm old primary stopped",
        "fence_exit_code": "1",
        "fence_result": "unconfirmed_simulated_failure",
        "fence_timed_out": False,
        "fence_evidence_captured": False,
        "fence_output_excerpt": "",
        "refused": True,
        "refusal_code": "FENCE_UNCONFIRMED",
        "refusal_reason": "FENCE_UNCONFIRMED: fence confirmation missing; promotion refused fail-closed",
        "promotion_attempted": False,
        "promotion_not_attempted": True,
        "promotion_performed": False,
        "standby_in_recovery": True,
        "timeline_unchanged": True,
        "old_primary_alive": True,
        "no_dual_writable": True,
    }
    report["promotion"].update({
        "fence_confirmed_before_promote": True,
        "refused_fence_unconfirmed": True,
        "refused_fence_unconfirmed_reason": "FENCE_UNCONFIRMED",
    })
    report["steps"].append({
        "name": "negative_fence_unconfirmed_refusal",
        "status": "PASS",
        "seconds": 1,
        "detail": "synthetic",
    })
    report["rto_rpo"] = {
        "scope": "single-host disposable lab observation only; not production SLA/guarantee",
        "failure_injected_at_ms": 1000,
        "failure_detected_at_ms": 1500,
        "fence_started_at_ms": 5000,
        "fence_completed_at_ms": 5500,
        "promotion_started_at_ms": 6000,
        "promotion_completed_at_ms": 7000,
        "client_success_at_ms": 7200,
        "rto_ms": 5700,
        "rto_definition": ("failure_detected_at_ms to first successful client "
                           "write/read on promoted primary (row 904)"),
        "failover_rto_ms": 6000,
        "acked_rows_committed": 2,
        "local_only_rows_committed": 1,
        "unacked_rows_committed": 0,
        "acked_rpo_rows_lost": 0,
        "rpo_rows_lost": 0,
        "acked_rows_preserved": True,
        "local_only_rows_excluded_on_promoted": True,
        "rpo": {
            "acked_rows_committed": 2,
            "acked_rows_lost": 0,
            "local_only_rows_excluded": 1,
            "unacked_rows_committed": 0,
            "rpo_rows_lost": 0,
            "acked_rows_preserved": True,
            "local_only_rows_excluded_on_promoted": True,
        },
    }
    report["sla"] = {
        "scope": "operator-specified lab threshold evaluation only; report-only unless --enforce-sla; not production SLA",
        "rto_ms_limit": 10000,
        "rpo_rows_limit": 0,
        "observed_rto_ms": 5700,
        "observed_rpo_rows": 0,
        "rto_check": "PASS",
        "rpo_check": "PASS",
        "overall": "PASS",
        "enforce": False,
        "report_only": True,
        "rto_definition": "failure detected to first successful client write/read on promoted primary",
        "rpo_definition": "acked committed rows lost on promoted primary after injected local-only/unacked gap",
    }
    return report


def external_fence_report():
    report = add_w220_fields(valid_report())
    report["fencing_provider"] = "external_command"
    report["fencing_kind"] = "external_command"
    report["fencing_command_configured"] = True
    report["fencing_scope"] = "operator_supplied_external_command"
    report["config"]["fencing_timeout_seconds"] = 10
    report["topology"] = (
        "single-host shared-localhost 3-voter witness simulation "
        "(3 independent Perl TCP witnesses with per-witness file-backed state; "
        "not Byzantine/network-partition consensus, no STONITH/hardware fencing, "
        "no multi-host quorum; operator-supplied external fencing command hook "
        "only, raw command redacted, not STONITH proof)")
    report["fence"].update({
        "kind": "external_command",
        "provider": "external_command",
        "scope": "operator_supplied_external_command",
        "policy": "external-command",
        "action": ("external fence command (operator-supplied, raw command redacted): "
                   "PGRUST_FENCE_NODE=primary PGRUST_FENCE_EPOCH=2 "
                   "PGRUST_FENCE_TARGET=old_primary:55452"),
        "command_configured": True,
        "timeout_seconds": 10,
        "result": "confirmed",
        "timed_out": False,
        "evidence_captured": True,
        "durations_ms": 120,
        "output_excerpt": "fenced old_primary password=[REDACTED] connection ok",
        "exit_code": "0",
    })
    report["promotion"]["allowed_reason"] = (
        "quorum majority epoch 2 granted (2/3 voters) and external_command fence "
        "confirmed before promote (provider exit 0 within timeout, write probe rejected)")
    report["negative_fence_failure"].update({
        "scenario": "majority_epoch_2_available_inject_external_fence_command_failure",
        "fence_provider": "external_command",
        "fence_command_configured": True,
        "fence_timeout_seconds": 10,
        "fence_action": ("external_command (injected failure: redacted operator command rc=1 "
                         "timeout_s=10 timed_out=false; real target old_primary:55452 not passed/stopped)"),
        "fence_error": "token=[REDACTED] target nonexistent",
        "fence_exit_code": "1",
        "fence_result": "unconfirmed_exit_rc_1",
        "fence_timed_out": False,
        "fence_evidence_captured": True,
        "fence_output_excerpt": "token=[REDACTED] target nonexistent",
    })
    return report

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


    def test_accepts_w220_fencing_detector_rto_rpo_sla_fields(self):
        report = add_w220_fields(valid_report())
        text = render_ok(report)
        self.assertIn("fencing_provider=manual_sigstop", text)
        self.assertIn("rto_ms=5700", text)
        self.assertIn("not production sla", text.lower())
        report = add_w220_fields(valid_report())
        report["sla"].update({
            "rto_ms_limit": None,
            "rpo_rows_limit": None,
            "rto_check": "NOT_CONFIGURED",
            "rpo_check": "NOT_CONFIGURED",
            "overall": "NOT_CONFIGURED",
        })
        self.assertTrue(render_ok(report))

    def test_accepts_external_fencing_provider_report(self):
        report = external_fence_report()
        text = render_ok(report)
        self.assertIn("external_command", text)
        self.assertIn("command_configured=True", text)
        report = external_fence_report()
        report["negative_fence_failure"].update({
            "fence_exit_code": "124",
            "fence_result": "unconfirmed_timeout",
            "fence_timed_out": True,
            "fence_error": "token=[REDACTED] simulating hung provider",
            "fence_output_excerpt": "token=[REDACTED] simulating hung provider",
        })
        self.assertTrue(render_ok(report))

    def test_rejects_w220_fencing_provider_tampering(self):
        for field, value in (("fencing_provider", "ipmi"),
                             ("fencing_provider", "external_command"),
                             ("fencing_kind", "external_command"),
                             ("fencing_scope", "local_docker_daemon"),
                             ("fencing_command_configured", True)):
            report = add_w220_fields(valid_report())
            report[field] = value
            self.assertTrue(render_fails(report), (field, value))
        for key, value in (("fencing_timeout_seconds", 0),
                           ("fencing_timeout_seconds", 121),
                           ("fencing_timeout_seconds", True),
                           ("bounded", False),
                           ("rto_scope", "production SLA")):
            report = add_w220_fields(valid_report())
            report["config"][key] = value
            self.assertTrue(render_fails(report), (key, value))
        for field, value in (("kind", "stonith"),
                             ("provider", "external_command"),
                             ("scope", "operator_supplied_external_command"),
                             ("command_configured", True),
                             ("timeout_seconds", 0),
                             ("result", "unconfirmed"),
                             ("timed_out", True),
                             ("evidence_captured", "false"),
                             ("durations_ms", -1),
                             ("output_excerpt", "x" * 1300),
                             ("exit_code", "1"),
                             ("action", "kill"),
                             ("policy", "external-command"),
                             ("fence_confirmed_before_promotion", False)):
            report = add_w220_fields(valid_report())
            report["fence"][field] = value
            self.assertTrue(render_fails(report), (field, value))

    def test_rejects_external_fencing_provider_tampering(self):
        for field, value in (("fencing_provider", "ipmi"),
                             ("fencing_provider", "manual_sigstop"),
                             ("fencing_kind", "manual_sigstop"),
                             ("fencing_scope", "local_process_tree"),
                             ("fencing_command_configured", False)):
            report = external_fence_report()
            report[field] = value
            self.assertTrue(render_fails(report), (field, value))
        for field, value in (("kind", "manual_sigstop"),
                             ("provider", "manual_sigstop"),
                             ("scope", "local_process_tree"),
                             ("policy", "manual-sigstop"),
                             ("command_configured", False),
                             ("timeout_seconds", 5),
                             ("result", "unconfirmed"),
                             ("timed_out", True),
                             ("evidence_captured", False),
                             ("durations_ms", -1),
                             ("output_excerpt", "x" * 1300),
                             ("exit_code", "1"),
                             ("action", "SIGSTOP process tree")):
            report = external_fence_report()
            report["fence"][field] = value
            self.assertTrue(render_fails(report), (field, value))
        report = external_fence_report()
        del report["fencing_command_configured"]
        self.assertTrue(render_fails(report))
        report = external_fence_report()
        del report["config"]["fencing_timeout_seconds"]
        self.assertTrue(render_fails(report))
        report = external_fence_report()
        report["topology"] = "single-host simulation"
        self.assertTrue(render_fails(report))
        report = external_fence_report()
        report["promotion"]["allowed_reason"] = "manual"
        self.assertTrue(render_fails(report))

    def test_rejects_w220_negative_fence_tampering(self):
        for field, value in (("injected", False),
                             ("scenario", ""),
                             ("failure_signal", "other"),
                             ("quorum_granted", False),
                             ("quorum_epoch", 1),
                             ("quorum_grants", 1),
                             ("fence_provider", "external_command"),
                             ("fence_attempted", False),
                             ("fence_confirmed", True),
                             ("fence_action", "SIGSTOP"),
                             ("fence_error", ""),
                             ("fence_command_configured", True),
                             ("fence_timeout_seconds", 0),
                             ("fence_exit_code", "0"),
                             ("fence_result", "confirmed"),
                             ("fence_timed_out", True),
                             ("fence_evidence_captured", True),
                             ("fence_output_excerpt", "x" * 1300),
                             ("refused", False),
                             ("refusal_code", "NO_MAJORITY"),
                             ("refusal_reason", "other"),
                             ("promotion_attempted", True),
                             ("promotion_not_attempted", False),
                             ("promotion_performed", True),
                             ("standby_in_recovery", False),
                             ("timeline_unchanged", False),
                             ("old_primary_alive", False),
                             ("no_dual_writable", False)):
            report = add_w220_fields(valid_report())
            report["negative_fence_failure"][field] = value
            self.assertTrue(render_fails(report), (field, value))
        report = add_w220_fields(valid_report())
        report["promotion"]["refused_fence_unconfirmed"] = False
        self.assertTrue(render_fails(report))
        report = add_w220_fields(valid_report())
        report["steps"] = [s for s in report["steps"]
                           if s["name"] != "negative_fence_unconfirmed_refusal"]
        self.assertTrue(render_fails(report))
        for field, value in (("fence_provider", "manual_sigstop"),
                             ("fence_command_configured", False),
                             ("fence_action", "simulated"),
                             ("fence_exit_code", "0"),
                             ("fence_result", "confirmed"),
                             ("fence_timed_out", True),
                             ("fence_evidence_captured", False),
                             ("fence_output_excerpt", "x" * 1300),
                             ("fence_timeout_seconds", 0)):
            report = external_fence_report()
            report["negative_fence_failure"][field] = value
            self.assertTrue(render_fails(report), (field, value))

    def test_rejects_w220_rto_rpo_sla_tampering(self):
        for key, value in (("failure_injected_at_ms", 0),
                           ("failure_detected_at_ms", 900),
                           ("fence_started_at_ms", 5501),
                           ("promotion_started_at_ms", 0),
                           ("client_success_at_ms", 7199),
                           ("rto_ms", 5699),
                           ("rto_ms", 0),
                           ("rto_definition", "production SLA"),
                           ("failover_rto_ms", 999),
                           ("acked_rows_committed", 9)):
            report = add_w220_fields(valid_report())
            report["rto_rpo"][key] = value
            self.assertTrue(render_fails(report), (key, value))
        for key, value in (("acked_rows_lost", 1),
                           ("rpo_rows_lost", 1),
                           ("unacked_rows_committed", 1),
                           ("acked_rows_preserved", False),
                           ("local_only_rows_excluded_on_promoted", False),
                           ("local_only_rows_excluded", 0),
                           ("acked_rows_committed", 9)):
            report = add_w220_fields(valid_report())
            report["rto_rpo"]["rpo"][key] = value
            self.assertTrue(render_fails(report), (key, value))
        report = add_w220_fields(valid_report())
        del report["rto_rpo"]["rpo"]
        self.assertTrue(render_fails(report))
        report = add_w220_fields(valid_report())
        report["failure_detection"]["positive"]["detected_at_ms"] = 1499
        self.assertTrue(render_fails(report))
        report = add_w220_fields(valid_report())
        report["failure_detection"]["model"] = "production detector"
        self.assertTrue(render_fails(report))
        for key, value in (("scope", "production SLA"),
                           ("rto_ms_limit", 0),
                           ("rto_ms_limit", 600001),
                           ("rpo_rows_limit", -1),
                           ("rpo_rows_limit", 1000001),
                           ("observed_rto_ms", 5701),
                           ("observed_rpo_rows", 1),
                           ("rto_check", "FAIL"),
                           ("rpo_check", "FAIL"),
                           ("overall", "FAIL"),
                           ("enforce", True),
                           ("report_only", False),
                           ("enforce", "false")):
            report = add_w220_fields(valid_report())
            report["sla"][key] = value
            self.assertTrue(render_fails(report), (key, value))
        report = add_w220_fields(valid_report())
        report["sla"]["rto_ms_limit"] = 1000
        report["sla"]["rto_check"] = "FAIL"
        report["sla"]["overall"] = "FAIL"
        self.assertTrue(render_ok(report))
        report["sla"]["enforce"] = True
        report["sla"]["report_only"] = False
        self.assertTrue(render_fails(report))
        report = add_w220_fields(valid_report())
        report["sla"]["rpo_rows_limit"] = None
        report["sla"]["rpo_check"] = "NOT_CONFIGURED"
        self.assertTrue(render_ok(report))
        report["sla"]["rpo_check"] = "PASS"
        self.assertTrue(render_fails(report))

    def test_legacy_report_without_w220_fields_still_valid(self):
        report = valid_report()
        for key in ("fencing_provider", "fencing_command_configured",
                    "fencing_scope", "fencing_kind", "config", "failure_detection",
                    "negative_fence_failure", "rto_rpo", "sla"):
            self.assertNotIn(key, report)
        self.assertTrue(render_ok(report))

    def test_cli_uses_fail_closed_exit_codes(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(experimental_report.main(["experimental_report.py", "--help"]), 0)
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(experimental_report.main(["experimental_report.py", "ha-quorum"]), 2)
            self.assertEqual(experimental_report.main(["experimental_report.py", "bogus", "x"]), 2)


if __name__ == "__main__":
    unittest.main()
