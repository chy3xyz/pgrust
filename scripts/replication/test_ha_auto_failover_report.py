#!/usr/bin/env python3
"""Offline tests for experimental_report.py ha-auto-failover fail-closed validation.

Builds a synthetic valid W170 automatic failover state machine report in
memory, checks it passes, then tampers with safety/ordering/refusal/anti-
production-claim fields and asserts the validator fails closed (exit 1). No
server, Docker, or network is used.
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
    ports = [55511, 55512, 55513]
    vote_specs = {
        "initial_lease": (1, "primary", ["GRANTED", "GRANTED", "GRANTED"], ""),
        "primary_renewal_healthy": (1, "primary", ["GRANTED", "GRANTED", "GRANTED"], ""),
        "minority_promotion": (2, "standby", ["GRANTED", "UNAVAILABLE", "UNAVAILABLE"], "CONNECT_FAILED"),
        "stale_epoch_promotion": (1, "standby", ["REFUSED", "REFUSED", "REFUSED"], "STALE_EPOCH"),
        "fence_failure_quorum": (2, "standby", ["GRANTED", "GRANTED", "GRANTED"], ""),
        "auto_failover_quorum": (2, "standby", ["GRANTED", "GRANTED", "GRANTED"], ""),
    }
    for scenario, (epoch, candidate, decisions, code) in vote_specs.items():
        for idx, (port, decision) in enumerate(zip(ports, decisions), start=1):
            votes.append({
                "scenario": scenario,
                "epoch": epoch,
                "candidate": candidate,
                "witness": "w%d" % idx,
                "port": port,
                "decision": decision,
                "code": code if decision != "GRANTED" else "",
                "response": "%s term=%d candidate=%s" % (decision, epoch, candidate),
            })
    transitions = [
        {"scenario": "negative_minority", "from": "STABLE", "to": "SUSPECT",
         "reason": "failure_signal=lease_renewal_majority_lost: grants=1/3 code=NO_MAJORITY; replication partitioned",
         "at_ms": 1000, "elapsed_ms": 10},
        {"scenario": "negative_minority", "from": "SUSPECT", "to": "REFUSED",
         "reason": "quorum_refusal=NO_MAJORITY: epoch=2 standby grants=1/3; fence_attempted=false promote_attempted=false",
         "at_ms": 2000, "elapsed_ms": 1010},
        {"scenario": "negative_fence_failure", "from": "STABLE", "to": "SUSPECT",
         "reason": "failure_signal=lease_expired_with_replication_partitioned: last_good_age_ms=3200>=lease_ms=3000; primary_sql_alive=true; replication_sync=false",
         "at_ms": 3000, "elapsed_ms": 10},
        {"scenario": "negative_fence_failure", "from": "SUSPECT", "to": "FENCING",
         "reason": "quorum_majority=true epoch=2 grants=3/3; invoking local fence shim with injected failure",
         "at_ms": 4000, "elapsed_ms": 1010},
        {"scenario": "negative_fence_failure", "from": "FENCING", "to": "REFUSED",
         "reason": "refusal=FENCE_UNCONFIRMED: simulated fence command failure; promotion_attempted=false",
         "at_ms": 4100, "elapsed_ms": 1110},
        {"scenario": "positive_auto_failover", "from": "STABLE", "to": "SUSPECT",
         "reason": "failure_signal=primary_sql_probe_failed_lease_expired_replication_partitioned: sql_probe=timeout; lease_age_ms=3100; replication_sync=false",
         "at_ms": 5000, "elapsed_ms": 10},
        {"scenario": "positive_auto_failover", "from": "SUSPECT", "to": "FENCING",
         "reason": "quorum_majority=true epoch=2 grants=3/3; kind=local_process_stop; invoking automatic local process-stop fence",
         "at_ms": 6000, "elapsed_ms": 1010},
        {"scenario": "positive_auto_failover", "from": "FENCING", "to": "PROMOTING",
         "reason": "fence_confirmed=true kind=local_process_stop processes=4->0; write_probe=connection_failed_rc=2; quorum_majority=true",
         "at_ms": 6200, "elapsed_ms": 1210},
        {"scenario": "positive_auto_failover", "from": "PROMOTING", "to": "REJOIN",
         "reason": "promotion_performed=true timeline=1->2; acked_checksum_preserved=true; local_only_row_excluded=true; fence_before_promote=true",
         "at_ms": 6500, "elapsed_ms": 1510},
        {"scenario": "positive_auto_failover", "from": "REJOIN", "to": "STABLE",
         "reason": "rejoin_complete=true async=async sync=sync checksum_matched=true",
         "at_ms": 8000, "elapsed_ms": 3010},
    ]
    steps = []
    for name in ("initial_lease", "cluster_sync_acked", "negative_minority_refusal",
                 "negative_fence_unconfirmed_refusal", "auto_fence_promotion_tli_bump",
                 "rebuild_rejoin_sync", "auto_failover_drill_complete"):
        steps.append({"name": name, "status": "PASS", "seconds": 1, "detail": "synthetic"})
    return {
        "schema_version": 1,
        "drill": "ha_auto_failover",
        "status": "PASS",
        "exit_code": 0,
        "started_at_utc": "2026-12-23T00:00:00Z",
        "finished_at_utc": "2026-12-23T00:00:10Z",
        "duration_seconds": 10,
        "error": "",
        "experimental_ha_auto_failover": True,
        "production_supported": False,
        "automatic_failover": True,
        "automatic_fencing": True,
        "fencing_kind": "local_process_stop",
        "consensus_simulation": True,
        "stonith_proof": False,
        "production_fencing": False,
        "topology": ("single-host disposable localhost TCP witness simulation + "
                     "local process-stop fencing only; not multi-host/Byzantine/"
                     "consensus/STONITH/production HA; no production failure-"
                     "detector or SLA claim"),
        "gate": {
            "flag": "--experimental-ha-auto-failover",
            "default_exit_code": 3,
            "live_flag_enabled": True,
            "manual_gated_promotion": False,
            "bounded_config": True,
        },
        "config": {
            "timeout_seconds": 60,
            "lease_ms": 3000,
            "renew_ms": 300,
            "failure_timeout_ms": 1000,
            "bounded": True,
            "rt0_scope": "single-host disposable lab observation only; not production SLA",
        },
        "state_machine": {
            "name": "experimental_auto_failover_state_machine",
            "states": ["STABLE", "SUSPECT", "FENCING", "PROMOTING", "REJOIN"],
            "terminal_refusal_state": "REFUSED",
            "bounded": True,
            "transition_count": len(transitions),
            "transitions": transitions,
        },
        "failure_detection": {
            "model": "bounded-probe-disposable-auto-coordinator",
            "probes": ["primary_sql_bounded", "old_primary_process_table",
                       "lease_renewal_majority", "lease_expiry", "sync_standby_state"],
            "minority": {
                "detected": True,
                "signal": "lease_renewal_majority_lost: grants=1/3 code=NO_MAJORITY; replication partitioned",
                "lease_grants": 1,
                "refusal_code": "NO_MAJORITY",
            },
            "fence_failure": {
                "detected": True,
                "signal": "lease_expired_with_replication_partitioned: last_good_age_ms=3200>=lease_ms=3000; primary_sql_alive=true; replication_sync=false",
                "lease_expired": True,
                "primary_sql_alive": True,
            },
            "positive": {
                "detected": True,
                "signal": "primary_sql_probe_failed_lease_expired_replication_partitioned: sql_probe=timeout; lease_age_ms=3100; replication_sync=false",
                "primary_sql_probe": "timeout",
                "lease_expired": True,
                "replication_sync": False,
                "failure_timeout_ms": 1000,
            },
        },
        "lease": {
            "voters": 3,
            "majority": 2,
            "model": "single-host-localhost-tcp-witness-simulation",
            "initial_epoch": 1,
            "new_epoch": 2,
            "epochs_monotonic": True,
            "renewal_loop": {
                "enabled": True,
                "healthy_renewals": 3,
                "last_good_ms": 999,
                "stopped_ms": 1200,
                "stopped": True,
            },
            "initial": {"epoch": 1, "candidate": "primary", "grants": 3,
                        "votes_required": 2, "majority": True, "granted": True},
            "healthy_renewal": {"epoch": 1, "candidate": "primary", "grants": 3,
                                "votes_required": 2, "majority": True, "granted": True},
            "minority_renewal": {"epoch": 1, "candidate": "primary", "grants": 1,
                                 "votes_required": 2, "majority": False, "granted": False,
                                 "refusal_code": "NO_MAJORITY",
                                 "refusal_reason": "1/3 witness grants"},
            "minority_promotion_attempt": {"epoch": 2, "candidate": "standby", "grants": 1,
                                           "votes_required": 2, "majority": False,
                                           "granted": False, "refusal_code": "NO_MAJORITY",
                                           "refusal_reason": "1/3 witness grants"},
            "stale_epoch_promotion_attempt": {"epoch": 1, "candidate": "standby", "grants": 0,
                                              "votes_required": 2, "majority": False,
                                              "granted": False, "refusal_code": "STALE_EPOCH",
                                              "refusal_reason": "stale term/holder"},
            "fence_failure_quorum_attempt": {"epoch": 2, "candidate": "standby", "grants": 3,
                                             "votes_required": 2, "majority": True,
                                             "granted": True},
            "auto_failover_quorum_attempt": {"epoch": 2, "candidate": "standby", "grants": 3,
                                             "votes_required": 2, "majority": True,
                                             "granted": True},
        },
        "quorum_votes": votes,
        "negative_minority": {
            "injected": True,
            "scenario": "loss_of_witness_majority_with_primary_replication_partition",
            "failure_signal": "lease_renewal_majority_lost: grants=1/3 code=NO_MAJORITY; replication partitioned",
            "refused": True,
            "refusal_code": "NO_MAJORITY",
            "grants": 1,
            "votes_required": 2,
            "fence_attempted": False,
            "fence_not_attempted": True,
            "promotion_attempted": False,
            "promotion_not_attempted": True,
            "standby_in_recovery": True,
            "timeline_unchanged": True,
            "stale_epoch_refused": True,
            "stale_epoch_code": "STALE_EPOCH",
            "stale_epoch_grants": 0,
            "stale_epoch_timeline_unchanged": True,
            "stale_epoch_standby_in_recovery": True,
        },
        "negative_fence_failure": {
            "injected": True,
            "scenario": "ambiguous_fence_confirmation_missing_simulated_fence_command_failure",
            "failure_signal": "lease_expired_with_replication_partitioned: last_good_age_ms=3200>=lease_ms=3000; primary_sql_alive=true; replication_sync=false",
            "quorum_granted": True,
            "quorum_epoch": 2,
            "quorum_grants": 3,
            "fence_attempted": True,
            "fence_confirmed": False,
            "fence_action": "simulated-local-process-stop-failure",
            "fence_error": "simulated fence command failure: local stop shim did not confirm old primary stopped",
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
        },
        "fence": {
            "kind": "local_process_stop",
            "production_fencing": False,
            "stonith_proof": False,
            "policy": "automatic-local-process-stop",
            "action": "SIGCONT+SIGKILL old-primary process tree",
            "attempted": True,
            "performed": True,
            "confirmed": True,
            "confirmation_method": "process-table empty + bounded write probe rejected",
            "process_count_before": 4,
            "process_count_after": 0,
            "before_promotion": True,
            "old_primary_stopped_before_promotion": True,
            "fence_confirmed_before_promotion": True,
            "post_fence_write_probe": "connection_failed_rc=2",
            "old_primary_accepted_write_after_fence": False,
            "post_promotion_write_probe": "connection_failed_rc=2",
            "old_primary_accepted_write_after_promotion": False,
        },
        "promotion": {
            "allowed": True,
            "performed": True,
            "allowed_reason": "quorum majority epoch 2 granted (3/3 witnesses) and old primary automatic local process-stop fence confirmed before pg_promote",
            "pg_promote_result": "t",
            "fence_before_promote": True,
            "fence_confirmed_before_promote": True,
            "quorum_majority": True,
            "quorum_epoch": 2,
            "refused_minority": True,
            "refused_minority_reason": "NO_MAJORITY",
            "refused_fence_unconfirmed": True,
            "refused_fence_unconfirmed_reason": "FENCE_UNCONFIRMED",
            "copied_sync_names": "s1",
            "copied_sync_names_cleared": True,
            "post_promote_rows": "904",
        },
        "old_timeline": 1,
        "new_timeline": 2,
        "timeline_bumped": True,
        "acked_rows": "900,901",
        "acked_checksum": "2:deadbeef",
        "local_only_rows": "902",
        "unacked_rows": "",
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
            "rebuilt_via_pg_basebackup": True,
            "pg_verifybackup": True,
            "timeline_replaced": True,
            "received_tli": 2,
            "caught_up": True,
            "checksum": "5:feedface",
            "async_state": "async",
            "sync_state": "sync",
            "acked_rows_preserved": True,
            "local_only_excluded": True,
            "new_sync_rows": "910,911,912",
            "new_sync_checksum": "3:cafebabe",
            "new_sync_rows_replicated": True,
            "final_checksum": "8:f00dface",
        },
        "rto_rpo": {
            "scope": "single-host disposable lab observation only; not production SLA/guarantee",
            "failure_injected_at_ms": 1000,
            "failure_detected_at_ms": 1100,
            "fence_completed_at_ms": 2300,
            "promotion_completed_at_ms": 2600,
            "failover_rto_ms": 1600,
            "acked_rpo_rows_lost": 0,
            "acked_rows_preserved": True,
            "local_only_rows_excluded_on_promoted": True,
        },
        "steps": steps,
    }



def add_w220_fields(report):
    """Attach W220 fencing-provider/RTO/RPO/SLA fields (default local sim)."""
    report["fencing_provider"] = "local_process_stop"
    report["fencing_command_configured"] = False
    report["fencing_scope"] = "local_process_tree"
    report["config"]["fencing_timeout_seconds"] = 10
    report["failure_detection"]["positive"].update({
        "failure_injected_at_ms": 1000,
        "detected_at_ms": 1100,
    })
    report["negative_fence_failure"].update({
        "fence_provider": "local_process_stop",
        "fence_command_configured": False,
        "fence_timeout_seconds": 10,
        "fence_exit_code": "1",
        "fence_result": "unconfirmed_simulated_failure",
        "fence_timed_out": False,
        "fence_evidence_captured": False,
        "fence_output_excerpt": "",
    })
    report["fence"].update({
        "provider": "local_process_stop",
        "scope": "local_process_tree",
        "command_configured": False,
        "timeout_seconds": 10,
        "result": "confirmed",
        "timed_out": False,
        "evidence_captured": False,
        "durations_ms": 80,
        "output_excerpt": "",
        "exit_code": "0",
    })
    report["rto_rpo"].update({
        "fence_started_at_ms": 1200,
        "promotion_started_at_ms": 2400,
        "client_success_at_ms": 2700,
        "rto_ms": 1600,
        "rto_definition": ("failure_detected_at_ms to first successful client "
                           "write/read on promoted primary (row 904)"),
        "acked_rows_committed": 2,
        "local_only_rows_committed": 1,
        "unacked_rows_committed": 0,
        "rpo_rows_lost": 0,
        "rpo": {
            "acked_rows_committed": 2,
            "acked_rows_lost": 0,
            "local_only_rows_excluded": 1,
            "unacked_rows_committed": 0,
            "rpo_rows_lost": 0,
            "acked_rows_preserved": True,
            "local_only_rows_excluded_on_promoted": True,
        },
    })
    report["sla"] = {
        "scope": "operator-specified lab threshold evaluation only; report-only unless --enforce-sla; not production SLA",
        "rto_ms_limit": 2000,
        "rpo_rows_limit": 0,
        "observed_rto_ms": 1600,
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
    report["failure_detection"]["positive"]["failure_injected_at_ms"] = 1000
    report["failure_detection"]["positive"]["detected_at_ms"] = 1100
    report["topology"] = ("single-host disposable localhost TCP witness simulation + "
                          "operator-supplied external fencing command hook only "
                          "(not local process-stop; raw command redacted); not "
                          "multi-host/Byzantine/consensus/STONITH/production HA; "
                          "no production failure-detector or SLA claim")
    for entry in report["state_machine"]["transitions"]:
        if entry.get("scenario") == "positive_auto_failover":
            if entry.get("to") == "FENCING":
                entry["reason"] = ("quorum_majority=true epoch=2 grants=3/3; "
                                   "kind=external_command scope=operator_supplied_external_command; "
                                   "invoking external fencing command hook on old primary "
                                   "(command redacted, timeout_s=10)")
            elif entry.get("from") == "FENCING" and entry.get("to") == "PROMOTING":
                entry["reason"] = ("fence_confirmed=true kind=external_command provider=external_command "
                                   "exit_code=0 timed_out=false timeout_s=10 write_probe=timeout; quorum_majority=true")
        elif entry.get("scenario") == "negative_fence_failure":
            if entry.get("to") == "FENCING":
                entry["reason"] = ("quorum_majority=true epoch=2 grants=3/3; "
                                   "kind=external_command; invoking external fencing command hook "
                                   "with injected failure (nonexistent target, command redacted)")
            elif entry.get("to") == "REFUSED":
                entry["reason"] = ("refusal=FENCE_UNCONFIRMED: injected external_command fence command failed rc=1 "
                                   "timed_out=false; fence_confirmed=false; promotion_attempted=false; "
                                   "old_primary_alive=true; timeline_unchanged=true")
    report["fence"].update({
        "kind": "external_command",
        "provider": "external_command",
        "scope": "operator_supplied_external_command",
        "policy": "automatic-external-command",
        "action": ("external fence command (operator-supplied, raw command redacted): "
                   "PGRUST_FENCE_NODE=primary PGRUST_FENCE_EPOCH=2 "
                   "PGRUST_FENCE_TARGET=old_primary:55502"),
        "command_configured": True,
        "timeout_seconds": 10,
        "result": "confirmed",
        "timed_out": False,
        "evidence_captured": True,
        "durations_ms": 120,
        "output_excerpt": "fenced old_primary password=[REDACTED] connection ok",
        "exit_code": "0",
        "confirmation_method": "external fencing command exit 0 within timeout + bounded write probe rejected",
        "process_count_before": 4,
        "process_count_after": 4,
    })
    report["promotion"]["allowed_reason"] = (
        "quorum majority epoch 2 granted (3/3 witnesses) and external_command fence "
        "confirmed before promote (provider exit 0 within timeout, write probe rejected)")
    report["negative_fence_failure"].update({
        "scenario": "ambiguous_fence_confirmation_missing_injected_external_fence_command_failure",
        "fence_provider": "external_command",
        "fence_command_configured": True,
        "fence_timeout_seconds": 10,
        "fence_action": ("external_command (injected failure: redacted operator command rc=1 "
                         "timeout_s=10 timed_out=false; real target old_primary:55502 not passed/stopped)"),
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
        experimental_report.RENDERERS["ha-auto-failover"](report, "synthetic.json")
    return out.getvalue()


def render_fails(report):
    try:
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            experimental_report.RENDERERS["ha-auto-failover"](report, "synthetic.json")
    except SystemExit as exc:
        return exc.code == 1
    return False


class HaAutoFailoverReportTests(unittest.TestCase):
    def test_valid_report_passes(self):
        text = render_ok(valid_report())
        self.assertIn("EXPERIMENTAL", text)
        self.assertIn("not** production HA/failure-detector/consensus/STONITH evidence", text)
        self.assertIn("local_process_stop", text)
        self.assertIn("NO_MAJORITY", text)
        self.assertIn("FENCE_UNCONFIRMED", text)

    def test_rejects_production_or_consensus_claim_tampering(self):
        for field, value in (("production_supported", True),
                             ("automatic_failover", False),
                             ("automatic_fencing", False),
                             ("fencing_kind", "stonith"),
                             ("consensus_simulation", False),
                             ("stonith_proof", True),
                             ("production_fencing", True),
                             ("experimental_ha_auto_failover", False)):
            report = valid_report()
            report[field] = value
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["topology"] = "multi-host production raft STONITH cluster"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["status"] = "PASS_WITH_SKIPS"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["exit_code"] = 3
        self.assertTrue(render_fails(report))

    def test_rejects_gate_and_config_tampering(self):
        for field, value in (("flag", "--force"), ("default_exit_code", 0),
                             ("live_flag_enabled", False),
                             ("manual_gated_promotion", True),
                             ("bounded_config", False)):
            report = valid_report()
            report["gate"][field] = value
            self.assertTrue(render_fails(report), field)
        for field, value in (("lease_ms", 100), ("renew_ms", 20),
                             ("failure_timeout_ms", 50), ("timeout_seconds", 601),
                             ("bounded", False), ("rt0_scope", "production SLA")):
            report = valid_report()
            report["config"][field] = value
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["config"]["renew_ms"] = 5000
        self.assertTrue(render_fails(report))

    def test_rejects_state_machine_definition_tampering(self):
        for field, value in (("name", "production-sm"),
                             ("states", ["STABLE", "SUSPECT", "FENCING", "PROMOTING"]),
                             ("terminal_refusal_state", "DONE"),
                             ("bounded", False),
                             ("transition_count", 99)):
            report = valid_report()
            report["state_machine"][field] = value
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        del report["state_machine"]["transitions"][0]["reason"]
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["state_machine"]["transitions"][0]["from"] = "BOGUS"
        self.assertTrue(render_fails(report))

    def test_rejects_positive_transition_ordering_tampering(self):
        report = valid_report()
        pos = [t for t in report["state_machine"]["transitions"]
               if t["scenario"] == "positive_auto_failover"]
        report["state_machine"]["transitions"] = [
            t for t in report["state_machine"]["transitions"]
            if t["scenario"] != "positive_auto_failover"
        ] + [pos[0], pos[2], pos[1], pos[3], pos[4]]
        report["state_machine"]["transition_count"] = len(report["state_machine"]["transitions"])
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["state_machine"]["transitions"] = [
            t for t in report["state_machine"]["transitions"]
            if not (t["scenario"] == "positive_auto_failover" and t["to"] == "REFUSED")
        ]
        report["state_machine"]["transitions"].append({
            "scenario": "positive_auto_failover", "from": "SUSPECT", "to": "REFUSED",
            "reason": "bad", "at_ms": 99999, "elapsed_ms": 99999})
        report["state_machine"]["transition_count"] = len(report["state_machine"]["transitions"])
        self.assertTrue(render_fails(report))
        report = valid_report()
        for t in report["state_machine"]["transitions"]:
            if t["scenario"] == "positive_auto_failover" and t["to"] == "SUSPECT":
                t["reason"] = "failure_signal=query_failed"
        self.assertTrue(render_fails(report))
        report = valid_report()
        for t in report["state_machine"]["transitions"]:
            if t["scenario"] == "positive_auto_failover" and t["from"] == "SUSPECT" and t["to"] == "FENCING":
                t["reason"] = "quorum_majority=true epoch=2 grants=3/3"
        self.assertTrue(render_fails(report))
        report = valid_report()
        for t in report["state_machine"]["transitions"]:
            if t["scenario"] == "positive_auto_failover" and t["from"] == "FENCING":
                t["reason"] = "promote now"
        self.assertTrue(render_fails(report))
        report = valid_report()
        for t in report["state_machine"]["transitions"]:
            if t["scenario"] == "positive_auto_failover" and t["from"] == "PROMOTING":
                t["reason"] = "rejoin"
        self.assertTrue(render_fails(report))

    def test_rejects_negative_minority_transition_tampering(self):
        for field, value in (("reason", "refused for other reason"),):
            report = valid_report()
            for t in report["state_machine"]["transitions"]:
                if t["scenario"] == "negative_minority" and t["to"] == "REFUSED":
                    t[field] = value
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        for t in report["state_machine"]["transitions"]:
            if t["scenario"] == "negative_minority" and t["to"] == "REFUSED":
                t["to"] = "FENCING"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["state_machine"]["transitions"] = [
            t for t in report["state_machine"]["transitions"]
            if t["scenario"] != "negative_minority"
        ]
        report["state_machine"]["transition_count"] = len(report["state_machine"]["transitions"])
        self.assertTrue(render_fails(report))

    def test_rejects_negative_fence_transition_tampering(self):
        report = valid_report()
        for t in report["state_machine"]["transitions"]:
            if t["scenario"] == "negative_fence_failure" and t["from"] == "FENCING":
                t["to"] = "PROMOTING"
                t["reason"] = "fence_confirmed=true"
        self.assertTrue(render_fails(report))
        report = valid_report()
        for t in report["state_machine"]["transitions"]:
            if t["scenario"] == "negative_fence_failure" and t["to"] == "REFUSED":
                t["reason"] = "refused"
        self.assertTrue(render_fails(report))
        report = valid_report()
        for t in report["state_machine"]["transitions"]:
            if t["scenario"] == "negative_fence_failure" and t["to"] == "SUSPECT":
                t["at_ms"] = 999999
        # Ordering inside scenario alone is monotonic after edit, so break SUSPECT/FENCING order instead:
        report = valid_report()
        neg = [t for t in report["state_machine"]["transitions"]
               if t["scenario"] == "negative_fence_failure"]
        report["state_machine"]["transitions"] = [
            t for t in report["state_machine"]["transitions"]
            if t["scenario"] != "negative_fence_failure"
        ] + [neg[0], neg[2], neg[1]]
        report["state_machine"]["transition_count"] = len(report["state_machine"]["transitions"])
        self.assertTrue(render_fails(report))

    def test_rejects_failure_detection_tampering(self):
        report = valid_report()
        report["failure_detection"]["model"] = "production-failure-detector"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["failure_detection"]["probes"] = ["ping"]
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["failure_detection"]["minority"]["detected"] = False
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["failure_detection"]["minority"]["signal"] = "other"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["failure_detection"]["positive"]["detected"] = False
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["failure_detection"]["positive"]["primary_sql_probe"] = "ok"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["failure_detection"]["positive"]["lease_expired"] = False
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["failure_detection"]["positive"]["replication_sync"] = True
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["failure_detection"]["positive"]["failure_timeout_ms"] = 5
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["failure_detection"]["fence_failure"]["lease_expired"] = False
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["failure_detection"]["fence_failure"]["primary_sql_alive"] = False
        self.assertTrue(render_fails(report))

    def test_rejects_lease_epoch_and_renewal_tampering(self):
        for field, value in (("voters", 2), ("majority", 1), ("model", "raft"),
                             ("initial_epoch", 2), ("new_epoch", 1),
                             ("epochs_monotonic", False)):
            report = valid_report()
            report["lease"][field] = value
            self.assertTrue(render_fails(report), field)
        for field, value in (("enabled", False), ("stopped", False),
                             ("healthy_renewals", 0), ("last_good_ms", 0)):
            report = valid_report()
            report["lease"]["renewal_loop"][field] = value
            self.assertTrue(render_fails(report), field)
        for block, field, value in (
                ("initial", "granted", False),
                ("initial", "grants", 1),
                ("healthy_renewal", "majority", False),
                ("minority_renewal", "granted", True),
                ("minority_renewal", "grants", 2),
                ("minority_renewal", "refusal_code", "STALE_EPOCH"),
                ("minority_promotion_attempt", "granted", True),
                ("minority_promotion_attempt", "grants", 2),
                ("minority_promotion_attempt", "refusal_code", "STALE_EPOCH"),
                ("stale_epoch_promotion_attempt", "granted", True),
                ("stale_epoch_promotion_attempt", "grants", 1),
                ("stale_epoch_promotion_attempt", "refusal_code", "NO_MAJORITY"),
                ("fence_failure_quorum_attempt", "majority", False),
                ("fence_failure_quorum_attempt", "grants", 1),
                ("auto_failover_quorum_attempt", "epoch", 1)):
            report = valid_report()
            report["lease"][block][field] = value
            self.assertTrue(render_fails(report), (block, field))

    def test_rejects_negative_minority_refusal_tampering(self):
        for field, value in (("injected", False), ("scenario", ""),
                             ("failure_signal", "something"),
                             ("refused", False), ("refusal_code", "STALE_EPOCH"),
                             ("grants", 2), ("fence_attempted", True),
                             ("fence_not_attempted", False),
                             ("promotion_attempted", True),
                             ("promotion_not_attempted", False),
                             ("standby_in_recovery", False),
                             ("timeline_unchanged", False),
                             ("stale_epoch_refused", False),
                             ("stale_epoch_code", "NO_MAJORITY"),
                             ("stale_epoch_grants", 2),
                             ("stale_epoch_timeline_unchanged", False),
                             ("stale_epoch_standby_in_recovery", False)):
            report = valid_report()
            report["negative_minority"][field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_negative_fence_failure_tampering(self):
        for field, value in (("injected", False), ("scenario", ""),
                             ("failure_signal", "other"),
                             ("quorum_granted", False), ("quorum_epoch", 1),
                             ("quorum_grants", 1), ("fence_attempted", False),
                             ("fence_confirmed", True),
                             ("fence_action", "SIGKILL"),
                             ("fence_error", ""),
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
            report = valid_report()
            report["negative_fence_failure"][field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_fence_before_promote_and_confirmation_tampering(self):
        for field, value in (("kind", "stonith"), ("production_fencing", True),
                             ("stonith_proof", True), ("policy", "manual"),
                             ("action", "kill"), ("attempted", False),
                             ("performed", False), ("confirmed", False),
                             ("confirmation_method", "assumed"),
                             ("process_count_before", 0), ("process_count_after", 1),
                             ("before_promotion", False),
                             ("old_primary_stopped_before_promotion", False),
                             ("fence_confirmed_before_promotion", False),
                             ("post_fence_write_probe", ""),
                             ("old_primary_accepted_write_after_fence", True),
                             ("post_promotion_write_probe", ""),
                             ("old_primary_accepted_write_after_promotion", True)):
            report = valid_report()
            report["fence"][field] = value
            self.assertTrue(render_fails(report), field)
        for field, value in (("fence_before_promote", False),
                             ("fence_confirmed_before_promote", False)):
            report = valid_report()
            report["promotion"][field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_promotion_and_timeline_tampering(self):
        for field, value in (("allowed", False), ("performed", False),
                             ("allowed_reason", "manual"),
                             ("pg_promote_result", "f"),
                             ("quorum_majority", False), ("quorum_epoch", 1),
                             ("refused_minority", False),
                             ("refused_minority_reason", "STALE_EPOCH"),
                             ("refused_fence_unconfirmed", False),
                             ("refused_fence_unconfirmed_reason", "NO_MAJORITY"),
                             ("copied_sync_names", ""),
                             ("copied_sync_names_cleared", False),
                             ("post_promote_rows", "")):
            report = valid_report()
            report["promotion"][field] = value
            self.assertTrue(render_fails(report), field)
        for field, value in (("old_timeline", 2), ("new_timeline", 3),
                             ("timeline_bumped", False)):
            report = valid_report()
            report[field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_acked_local_only_and_blocked_sync_tampering(self):
        for field, value in (("acked_rows", "900"), ("acked_checksum", ""),
                             ("local_only_rows", ""), ("unacked_rows", "902"),
                             ("acked_rows_preserved", False),
                             ("local_only_absent_on_promoted", False),
                             ("no_dual_writable_rows", False)):
            report = valid_report()
            report[field] = value
            self.assertTrue(render_fails(report), field)
        for field, value in (("wait_event", "IO"),
                             ("canceled_without_sync_ack", False),
                             ("local_commit_after_cancel", False),
                             ("local_only_row", 900)):
            report = valid_report()
            report["blocked_sync"][field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_rejoin_and_rto_rpo_tampering(self):
        for field, value in (("rebuilt_via_pg_basebackup", False),
                             ("pg_verifybackup", False),
                             ("timeline_replaced", False), ("received_tli", 1),
                             ("caught_up", False), ("checksum", ""),
                             ("async_state", "sync"), ("sync_state", "async"),
                             ("acked_rows_preserved", False),
                             ("local_only_excluded", False),
                             ("new_sync_rows", "910,911"),
                             ("new_sync_checksum", ""),
                             ("new_sync_rows_replicated", False),
                             ("final_checksum", "")):
            report = valid_report()
            report["rejoin"][field] = value
            self.assertTrue(render_fails(report), field)
        for field, value in (("scope", "production SLA"),
                             ("failure_injected_at_ms", 0),
                             ("failure_detected_at_ms", 900),
                             ("fence_completed_at_ms", 1050),
                             ("promotion_completed_at_ms", 2000),
                             ("failover_rto_ms", 999),
                             ("acked_rpo_rows_lost", 1),
                             ("acked_rows_preserved", False),
                             ("local_only_rows_excluded_on_promoted", False)):
            report = valid_report()
            report["rto_rpo"][field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_vote_and_step_tampering(self):
        report = valid_report()
        report["quorum_votes"] = report["quorum_votes"][:15]
        self.assertTrue(render_fails(report))
        report = valid_report()
        for vote in report["quorum_votes"]:
            if vote["scenario"] == "minority_promotion" and vote["decision"] == "GRANTED":
                vote["decision"] = "REFUSED"
        self.assertTrue(render_fails(report))
        report = valid_report()
        for vote in report["quorum_votes"]:
            if vote["scenario"] == "stale_epoch_promotion":
                vote["code"] = "NO_MAJORITY"
        self.assertTrue(render_fails(report))
        report = valid_report()
        for vote in report["quorum_votes"]:
            if vote["scenario"] == "auto_failover_quorum":
                vote["epoch"] = 1
        self.assertTrue(render_fails(report))
        report = valid_report()
        del report["quorum_votes"][0]["decision"]
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["steps"] = [s for s in report["steps"]
                           if s["name"] != "negative_fence_unconfirmed_refusal"]
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["steps"][0]["status"] = "FAIL"
        self.assertTrue(render_fails(report))


    def test_accepts_w220_fencing_rto_rpo_sla_fields(self):
        report = add_w220_fields(valid_report())
        text = render_ok(report)
        self.assertIn("fencing_provider=local_process_stop", text)
        self.assertIn("rto_ms=1600", text)
        self.assertIn("not production sla", text.lower())
        # explicit NOT_CONFIGURED when no operator thresholds are configured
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
        self.assertIn("rto_ms=1600", text)
        # timeout negative variant accepted when exit=124/result/timeout consistent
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
                             ("fencing_command_configured", True),
                             ("fencing_command_configured", "false")):
            report = add_w220_fields(valid_report())
            report[field] = value
            self.assertTrue(render_fails(report), (field, value))
        for field, value in (("fencing_timeout_seconds", 0),
                             ("fencing_timeout_seconds", 121),
                             ("fencing_timeout_seconds", True)):
            report = add_w220_fields(valid_report())
            report["config"][field] = value
            self.assertTrue(render_fails(report), (field, value))
        for field, value in (("provider", "external_command"),
                             ("scope", "operator_supplied_external_command"),
                             ("command_configured", True),
                             ("timeout_seconds", 5),
                             ("result", "unconfirmed"),
                             ("timed_out", True),
                             ("evidence_captured", "false"),
                             ("durations_ms", -1),
                             ("output_excerpt", "x" * 1300),
                             ("exit_code", "1"),
                             ("action", "kill"),
                             ("confirmation_method", "assumed")):
            report = add_w220_fields(valid_report())
            report["fence"][field] = value
            self.assertTrue(render_fails(report), (field, value))
        for field, value in (("fence_provider", "external_command"),
                             ("fence_command_configured", True),
                             ("fence_timeout_seconds", 0),
                             ("fence_exit_code", "0"),
                             ("fence_result", "confirmed"),
                             ("fence_timed_out", True),
                             ("fence_evidence_captured", True),
                             ("fence_output_excerpt", "x" * 1300)):
            report = add_w220_fields(valid_report())
            report["negative_fence_failure"][field] = value
            self.assertTrue(render_fails(report), (field, value))

    def test_rejects_external_fencing_provider_tampering(self):
        for field, value in (("fencing_provider", "ipmi"),
                             ("fencing_provider", "local_process_stop"),
                             ("fencing_kind", "local_process_stop"),
                             ("fencing_scope", "local_process_tree"),
                             ("fencing_command_configured", False)):
            report = external_fence_report()
            report[field] = value
            self.assertTrue(render_fails(report), (field, value))
        for field, value in (("provider", "local_process_stop"),
                             ("kind", "local_process_stop"),
                             ("scope", "local_process_tree"),
                             ("policy", "automatic-local-process-stop"),
                             ("command_configured", False),
                             ("timeout_seconds", 5),
                             ("result", "unconfirmed"),
                             ("timed_out", True),
                             ("evidence_captured", False),
                             ("durations_ms", -1),
                             ("output_excerpt", "x" * 1300),
                             ("exit_code", "1"),
                             ("confirmation_method", "process-table empty + bounded write probe rejected"),
                             ("action", "SIGCONT+SIGKILL old-primary process tree"),
                             ("process_count_after", -1)):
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
        for field, value in (("fence_provider", "local_process_stop"),
                             ("fence_command_configured", False),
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
                           ("fence_started_at_ms", 2301),
                           ("promotion_started_at_ms", 0),
                           ("client_success_at_ms", 2699),
                           ("rto_ms", 1599),
                           ("rto_ms", 0),
                           ("rto_definition", ""),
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
        report["failure_detection"]["positive"]["detected_at_ms"] = 1099
        self.assertTrue(render_fails(report))
        for key, value in (("scope", "production SLA"),
                           ("rto_ms_limit", 0),
                           ("rto_ms_limit", 600001),
                           ("rpo_rows_limit", -1),
                           ("rpo_rows_limit", 1000001),
                           ("observed_rto_ms", 1601),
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
        self.assertTrue(render_ok(report))  # report-only FAIL still PASS report
        report["sla"]["enforce"] = True
        report["sla"]["report_only"] = False
        self.assertTrue(render_fails(report))  # enforced FAIL cannot be PASS
        report = add_w220_fields(valid_report())
        report["sla"]["rpo_rows_limit"] = None
        report["sla"]["rpo_check"] = "NOT_CONFIGURED"
        self.assertTrue(render_ok(report))
        report["sla"]["rpo_check"] = "PASS"
        self.assertTrue(render_fails(report))

    def test_legacy_report_without_w220_fields_still_valid(self):
        report = valid_report()
        for key in ("fencing_provider", "fencing_command_configured",
                    "fencing_scope", "sla"):
            self.assertNotIn(key, report)
        self.assertNotIn("fencing_timeout_seconds", report["config"])
        self.assertNotIn("rto_ms", report["rto_rpo"])
        self.assertNotIn("rpo", report["rto_rpo"])
        self.assertTrue(render_ok(report))

    def test_cli_uses_fail_closed_exit_codes(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(experimental_report.main(["experimental_report.py", "--help"]), 0)
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(experimental_report.main(["experimental_report.py", "ha-auto-failover"]), 2)
            self.assertEqual(experimental_report.main(["experimental_report.py", "bogus", "x"]), 2)


if __name__ == "__main__":
    unittest.main()
