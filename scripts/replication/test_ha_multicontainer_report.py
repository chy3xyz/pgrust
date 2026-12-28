#!/usr/bin/env python3
"""Offline tests for experimental_report.py ha-multicontainer fail-closed validation.

Builds a synthetic valid W181 single-Docker-host multi-container HA + quorum +
container-stop fencing report in memory, checks it passes, then tampers with
flags, topology, quorum/lease, fence-before-promote, no-silent-ack, checksums,
negatives, rejoin, RTO/RPO, cleanup and anti-production markers and asserts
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
    vote_specs = {
        "initial_lease": (1, "primary", ["GRANTED"] * 3, ""),
        "primary_renewal_healthy": (1, "primary", ["GRANTED"] * 6, ""),
        "positive_promotion_quorum": (2, "standby", ["GRANTED"] * 3, ""),
        "minority_renewal": (2, "standby", ["GRANTED", "UNAVAILABLE", "UNAVAILABLE"], ""),
        "minority_promotion": (3, "primary", ["GRANTED", "UNAVAILABLE", "UNAVAILABLE"], ""),
        "stale_epoch_promotion": (1, "standby", ["REFUSED"] * 3, "STALE_EPOCH"),
        "fence_failure_quorum": (4, "primary", ["GRANTED"] * 3, ""),
    }
    for scenario, (epoch, candidate, decisions, code) in vote_specs.items():
        for idx, decision in enumerate(decisions, start=1):
            witness = "w%d" % (((idx - 1) % 3) + 1)
            code_val = code
            if decision == "UNAVAILABLE":
                code_val = "CONNECT_FAILED"
            elif decision == "GRANTED":
                code_val = ""
            votes.append({
                "scenario": scenario,
                "epoch": epoch,
                "candidate": candidate,
                "witness": witness,
                "port": 7000,
                "decision": decision,
                "code": code_val,
                "response": "%s term=%d candidate=%s" % (decision, epoch, candidate),
            })
    transitions = [
        {"scenario": "positive_auto_failover", "from": "STABLE", "to": "SUSPECT",
         "reason": "failure_signal=primary_sql_probe_failed_lease_expired_replication_partitioned: sql_probe=timeout; lease_age_ms=1200; replication_sync=false; container_network_disconnected=true",
         "at_ms": 1000, "elapsed_ms": 10},
        {"scenario": "positive_auto_failover", "from": "SUSPECT", "to": "FENCING",
         "reason": "quorum_majority=true epoch=2 candidate=standby grants=3/3; kind=container_stop scope=local_docker_daemon; invoking automatic container-stop fence on old primary container",
         "at_ms": 2000, "elapsed_ms": 1010},
        {"scenario": "positive_auto_failover", "from": "FENCING", "to": "PROMOTING",
         "reason": "fence_confirmed=true kind=container_stop container_stop_running_after=false exit_code=0 write_probe=timeout; quorum_majority=true",
         "at_ms": 2100, "elapsed_ms": 1110},
        {"scenario": "positive_auto_failover", "from": "PROMOTING", "to": "REJOIN",
         "reason": "promotion_performed=true timeline=1->2; acked_checksum_preserved=true; local_only_row_excluded=true; fence_before_promote=true",
         "at_ms": 2400, "elapsed_ms": 1410},
        {"scenario": "positive_auto_failover", "from": "REJOIN", "to": "STABLE",
         "reason": "rejoin_complete=true async=async sync=sync received_tli=2 checksum_matched=true final_checksum=7:abc",
         "at_ms": 3000, "elapsed_ms": 2010},
        {"scenario": "negative_minority", "from": "STABLE", "to": "SUSPECT",
         "reason": "failure_signal=lease_renewal_majority_lost: grants=1/3 code=NO_MAJORITY; witness containers 2/3 stopped; replication_sync=false",
         "at_ms": 4000, "elapsed_ms": 10},
        {"scenario": "negative_minority", "from": "SUSPECT", "to": "REFUSED",
         "reason": "refusal=NO_MAJORITY: epoch=3 candidate=primary grants=1/3; fence_attempted=false promote_attempted=false; timeline_unchanged=true",
         "at_ms": 4100, "elapsed_ms": 110},
        {"scenario": "negative_fence_failure", "from": "STABLE", "to": "SUSPECT",
         "reason": "failure_signal=primary_sql_probe_failed_network_partitioned: sql_probe=timeout; container_stop_injected_failure; fence unconfirmed",
         "at_ms": 5000, "elapsed_ms": 10},
        {"scenario": "negative_fence_failure", "from": "SUSPECT", "to": "FENCING",
         "reason": "quorum_majority=true epoch=4 grants=3/3; kind=container_stop; invoking automatic container-stop fence with injected command failure",
         "at_ms": 5100, "elapsed_ms": 110},
        {"scenario": "negative_fence_failure", "from": "FENCING", "to": "REFUSED",
         "reason": "refusal=FENCE_UNCONFIRMED: injected container stop command failed rc=1; fence_confirmed=false; promotion_attempted=false; old_primary_alive=true; timeline_unchanged=true",
         "at_ms": 5200, "elapsed_ms": 210},
    ]
    steps = []
    for name in ("initial_lease", "cluster_sync_acked", "healthy_lease_renewal",
                 "positive_container_fence_promotion", "client_reconnect_retry",
                 "rebuild_rejoin_sync", "negative_minority_refusal",
                 "negative_fence_unconfirmed_refusal",
                 "syncrep_timeout_semantics",
                 "ha_multicontainer_drill_complete"):
        steps.append({"name": name, "status": "PASS", "seconds": 1, "detail": "synthetic"})
    return {
        "schema_version": 1,
        "drill": "ha_multicontainer_failover",
        "status": "PASS",
        "exit_code": 0,
        "started_at_utc": "2026-12-23T00:00:00Z",
        "finished_at_utc": "2026-12-23T00:00:20Z",
        "duration_seconds": 20,
        "error": "",
        "experimental_ha_multicontainer": True,
        "production_supported": False,
        "automatic_failover": True,
        "automatic_fencing": True,
        "fencing_kind": "container_stop",
        "fencing_scope": "local_docker_daemon",
        "multi_host": False,
        "consensus_simulation": True,
        "stonith_proof": False,
        "production_fencing": False,
        "topology": ("single-Docker-host disposable containers on an isolated user-defined bridge network "
                     "(separate containers/PID namespaces/network namespaces for primary, standby, "
                     "3 Perl TCP witness containers and coordinator; no published host ports; "
                     "not multi-host/physical network separation, not production consensus, "
                     "not STONITH/hardware fencing, not production failure detector or HA/SLA evidence)"),
        "gate": {
            "flag": "--experimental-ha-multicontainer",
            "default_exit_code": 3,
            "live_flag_enabled": True,
            "bounded_config": True,
        },
        "config": {
            "timeout_seconds": 60,
            "lease_ms": 3000,
            "renew_ms": 300,
            "failure_timeout_ms": 1000,
            "bounded": True,
            "rto_scope": "single-Docker-host disposable lab observation only; not production SLA",
        },
        "docker": {
            "network": "w181-ha-demo-net",
            "network_driver": "bridge",
            "subnet": "192.168.147.0/24",
            "containers": {
                "primary": "w181-ha-demo-primary",
                "standby": "w181-ha-demo-standby",
                "coordinator": "w181-ha-demo-coordinator",
                "witness1": "w181-ha-demo-w1",
                "witness2": "w181-ha-demo-w2",
                "witness3": "w181-ha-demo-w3",
            },
            "container_ips": {"primary": "192.168.147.6", "standby": "192.168.147.7"},
            "volumes": ["w181-ha-demo-primary-data", "w181-ha-demo-standby-data",
                        "w181-ha-demo-w1-state", "w181-ha-demo-w2-state",
                        "w181-ha-demo-w3-state"],
            "published_host_ports": [],
            "server_user": "postgres",
            "pgrust_bin_mount": "read_only",
            "container_isolation": ("separate containers with separate PID and network namespaces "
                                    "on user-defined Docker bridge"),
            "single_docker_host": True,
            "multi_host": False,
        },
        "pg_tools_version": "psql (PostgreSQL) 18.7 (Debian 18.7-1.pgdg13+5)",
        "pgrust_version": "pgrust 0.4-beta (PostgreSQL 18.6 compatible)",
        "pgrust_initdb_version": "initdb (pgrust) 18.6",
        "witnesses": {
            "voters": 3,
            "majority": 2,
            "model": "3-independent-container-perl-tcp-witnesses",
            "port": 7000,
            "persistent_state_volumes": True,
            "transport": "tcp-over-isolated-docker-bridge",
        },
        "lease": {
            "voters": 3,
            "majority": 2,
            "model": "container-perl-tcp-witness-simulation",
            "initial_epoch": 1,
            "new_epoch": 2,
            "minority_attempt_epoch": 3,
            "stale_epoch": 1,
            "fence_failure_attempt_epoch": 4,
            "epochs_monotonic": True,
            "initial": {
                "epoch": 1, "candidate": "primary", "grants": 3, "available": 3,
                "votes_required": 2, "majority": True, "granted": True,
            },
            "renewal_loop": {
                "enabled": True, "healthy_renewals": 3, "renew_interval_ms": 300,
                "last_good_ms": 1000, "stopped": True,
            },
            "healthy_renewal": {
                "epoch": 1, "candidate": "primary", "grants": 3,
                "votes_required": 2, "majority": True, "granted": True,
            },
            "positive_promotion_quorum": {
                "epoch": 2, "candidate": "standby", "grants": 3,
                "votes_required": 2, "majority": True, "granted": True,
            },
            "minority_renewal": {
                "epoch": 2, "candidate": "standby", "grants": 1, "available": 1,
                "votes_required": 2, "majority": False, "granted": False,
                "refusal_code": "NO_MAJORITY", "refusal_reason": "witness containers 2/3 stopped",
            },
            "minority_promotion_attempt": {
                "epoch": 3, "candidate": "primary", "grants": 1,
                "votes_required": 2, "majority": False, "granted": False,
                "refusal_code": "NO_MAJORITY", "refusal_reason": "witness minority 1/3",
            },
            "stale_epoch_promotion_attempt": {
                "epoch": 1, "candidate": "standby", "grants": 0,
                "votes_required": 2, "majority": False, "granted": False,
                "refusal_code": "STALE_EPOCH", "refusal_reason": "witness terms advanced",
            },
            "fence_failure_quorum": {
                "epoch": 4, "candidate": "primary", "grants": 3,
                "votes_required": 2, "majority": True, "granted": True,
            },
        },
        "quorum_votes": votes,
        "state_machine": {
            "name": "experimental_multicontainer_failover_state_machine",
            "states": ["STABLE", "SUSPECT", "FENCING", "PROMOTING", "REJOIN"],
            "terminal_refusal_state": "REFUSED",
            "bounded": True,
            "transition_count": len(transitions),
            "transitions": transitions,
        },
        "failure_detection": {
            "model": "bounded-probe-disposable-auto-coordinator",
            "probes": ["primary_sql_bounded", "primary_container_network_state",
                       "lease_renewal_majority", "lease_expiry", "sync_standby_state",
                       "container_running_state"],
            "positive": {
                "detected": True,
                "signal": "primary_sql_probe_failed_lease_expired_replication_partitioned",
                "primary_sql_probe": "timeout",
                "lease_expired": True,
                "replication_sync": False,
                "failure_timeout_ms": 1000,
                "failure_injected_at_ms": 100000,
                "detected_at_ms": 101100,
            },
            "minority": {
                "detected": True,
                "signal": "lease_renewal_majority_lost: grants=1/3 code=NO_MAJORITY; witness containers 2/3 stopped",
                "lease_grants": 1,
                "refusal_code": "NO_MAJORITY",
            },
            "fence_failure": {
                "detected": True,
                "signal": "primary_sql_probe_failed_network_partitioned; container_stop_injected_failure; fence unconfirmed",
                "lease_expired": False,
                "primary_sql_alive": False,
                "fence_injected_failure": True,
                "failure_injected_at_ms": 200000,
                "detected_at_ms": 201000,
            },
        },
        "fence": {
            "kind": "container_stop",
            "scope": "local_docker_daemon",
            "policy": "automatic-container-stop",
            "action": "docker stop --timeout 5 container w181-ha-demo-primary",
            "attempted": True,
            "performed": True,
            "confirmed": True,
            "confirmation_method": "docker inspect State.Running=false + bounded write probe rejected",
            "container_running_before": True,
            "container_running_after": False,
            "exit_code": "0",
            "before_promotion": True,
            "fence_confirmed_before_promotion": True,
            "post_fence_write_probe": "timeout",
            "old_primary_accepted_write_after_fence": False,
            "post_promotion_write_probe": "timeout",
            "old_primary_accepted_write_after_promotion": False,
        },
        "promotion": {
            "allowed": True,
            "performed": True,
            "allowed_reason": "quorum majority epoch 2 granted (3/3 witness containers) and external container_stop fence confirmed before promote",
            "pg_promote_result": "t",
            "fence_before_promote": True,
            "fence_confirmed_before_promote": True,
            "quorum_majority": True,
            "quorum_epoch": 2,
            "automatic_failover": True,
            "refused_minority": True,
            "refused_minority_reason": "NO_MAJORITY",
            "refused_fence_unconfirmed": True,
            "refused_fence_unconfirmed_reason": "FENCE_UNCONFIRMED",
            "refused_stale_epoch": True,
            "refused_stale_epoch_reason": "STALE_EPOCH",
            "refused_attempt_created_timeline": False,
            "copied_sync_names": "s1",
            "copied_sync_names_cleared": True,
            "post_promote_rows": "904",
        },
        "old_timeline": 1,
        "new_timeline": 2,
        "timeline_bumped": True,
        "acked_rows": "900,901",
        "acked_checksum": "2:630ae18318c6127c910e2e6091bc1702",
        "local_only_rows": "902",
        "unacked_rows": "",
        "unacked_sync_attempt": {
            "row": 903,
            "wait_event": "SyncRep",
            "timed_out": True,
            "committed": False,
            "no_silent_ack": True,
            "output": "client timed out without sync ack; row 903 not committed",
        },
        "acked_rows_preserved": True,
        "local_only_absent_on_promoted": True,
        "no_dual_writable_rows": True,
        "blocked_sync": {
            "wait_event": "SyncRep",
            "unacked_row": 903,
            "timeout_without_sync_ack": True,
            "committed_after_timeout": False,
            "local_only_row": 902,
            "local_commit_after_partition": True,
        },
        "syncrep_timeout": {
            "status": "PASS",
            "scenario": "sync standby container network-disconnected; real SyncRep timeout/cancel semantics checked against PostgreSQL 18 C contract",
            "standby_partitioned": True,
            "standby_container": "w181-ha-demo-primary",
            "c_contract_verified": True,
            "statement_timeout_commit_ignored": True,
            "normal_sync_commit": {
                "row": 920,
                "statement_timeout_ms": 500,
                "observed_ms": 1200,
                "timeout_ignored": True,
                "alive_after_1200ms": True,
                "wait_event": "SyncRep",
                "row_committed_before_release": False,
                "release": "pg_cancel_backend",
                "release_rc": 0,
                "release_elapsed_ms": 7,
                "warning": True,
                "local_commit": True,
            },
            "commit_prepared": {
                "iterations": 5,
                "big_savepoints": 8000,
                "statement_timeout_ms": 1,
                "all_rc_zero": True,
                "all_warning": True,
                "all_local_commit": True,
                "duration_min_ms": 5,
                "duration_max_ms": 12,
                "hang_detected": False,
                "waiters_final": 0,
                "prepared_final": 0,
                "normal_500ms": {
                    "rc": 0,
                    "elapsed_ms": 509,
                    "warning": True,
                    "local_commit": True,
                    "prepared_left": 0,
                },
            },
            "cancel": {
                "row": 927,
                "wait_event": "SyncRep",
                "rc": 0,
                "elapsed_ms": 6,
                "warning": True,
                "local_commit": True,
            },
            "terminate": {
                "row": 928,
                "wait_event": "SyncRep",
                "rc": 2,
                "elapsed_ms": 5,
                "warning": True,
                "local_commit": True,
                "backend_gone": True,
                "connection_lost": True,
            },
            "client_disconnect": {
                "row": 929,
                "wait_event": "SyncRep",
                "backend_still_waiting": True,
                "replicated_after_resume": True,
            },
            "primary_rows_before_resume": 9,
            "standby_rows_before_resume": 0,
            "restored": True,
            "replication_resumed": True,
            "post_resume_sync_row": 930,
            "post_resume_sync_ok": True,
            "rows": "920,921,922,923,924,925,926,927,928,929",
            "rows_checksum": "10:0123456789abcdef0123456789abcdef",
            "primary_checksum": "12:fedcba9876543210fedcba9876543210",
            "standby_checksum": "12:fedcba9876543210fedcba9876543210",
            "checksums_match": True,
            "waiters_final": 0,
            "prepared_final": 0,
            "no_silent_sync_ack": True,
        },
        "negative_minority": {
            "injected": True,
            "scenario": "stop witness containers w2/w3 (2/3 unavailable)",
            "failure_signal": "lease_renewal_majority_lost: grants=1/3 code=NO_MAJORITY; witnesses w2/w3 containers stopped",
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
            "scenario": "partition current primary and inject container stop command failure",
            "failure_signal": "primary_sql_probe_failed_network_partitioned; container_stop_injected_failure; fence unconfirmed",
            "quorum_granted": True,
            "quorum_epoch": 4,
            "quorum_grants": 3,
            "fence_attempted": True,
            "fence_confirmed": False,
            "fence_action": "container_stop (injected failure: docker stop missing target failed rc=1)",
            "fence_error": "No such container",
            "old_primary_running_after_fence": True,
            "old_primary_alive": True,
            "write_probe": "timeout",
            "refused": True,
            "refusal_code": "FENCE_UNCONFIRMED",
            "refusal_reason": "refusal=FENCE_UNCONFIRMED: fence_attempted=true; fence_confirmed=false",
            "promotion_attempted": False,
            "promotion_not_attempted": True,
            "promotion_performed": False,
            "standby_in_recovery": True,
            "timeline_unchanged": True,
            "no_dual_writable": True,
            "standby_rejected_write_probe": True,
            "restored": True,
            "replication_resumed": True,
        },
        "client_retry": {
            "from": "host-orchestrated coordinator container",
            "target": "192.168.147.7",
            "bounded": True,
            "attempts": 2,
            "failed_attempts": 1,
            "elapsed_ms": 1961,
            "succeeded": True,
            "row": 904,
            "last_error": "cannot execute INSERT in a read-only transaction",
        },
        "rejoin": {
            "rebuilt_via_pg_basebackup": True,
            "pg_verifybackup": True,
            "timeline_replaced": True,
            "received_tli": 2,
            "caught_up": True,
            "checksum": "4:9be9392bee8337f36a9b9d32cc2a6372",
            "async_state": "async",
            "sync_state": "sync",
            "acked_rows_preserved": True,
            "local_only_excluded": True,
            "new_sync_rows": "910,911,912",
            "new_sync_checksum": "3:f13045110ca89aebeca4da1b541c2c20",
            "new_sync_rows_replicated": True,
            "final_checksum": "7:5875c2f0a55ea4f453755e87e533b242",
            "final_timeline": 2,
        },
        "rto_rpo": {
            "scope": "single-Docker-host disposable lab observation only; not production SLA",
            "failure_injected_at_ms": 100000,
            "failure_detected_at_ms": 101100,
            "fence_completed_at_ms": 102000,
            "promotion_completed_at_ms": 103000,
            "failover_rto_ms": 3000,
            "client_reconnect_ms": 1961,
            "acked_rpo_rows_lost": 0,
            "acked_rows_preserved": True,
            "local_only_rows_excluded_on_promoted": True,
        },
        "cleanup": {
            "performed": True,
            "kept": False,
            "containers_removed": True,
            "network_removed": True,
            "volumes_removed": True,
            "published_host_ports": [],
            "leftover_containers": 0,
            "leftover_networks": 0,
            "leftover_volumes": 0,
            "error": "",
        },
        "steps": steps,
    }


def add_w206_fields(report):
    """Attach W206 RTO/RPO definition + SLA/failure-detector fields."""
    report["config"].update({
        "probe_interval_ms": 200,
        "failure_threshold": 2,
        "promote_timeout_ms": 30000,
        "fencing_timeout_seconds": 5,
    })
    report["failure_detection"]["positive"].update({
        "failure_threshold": 2,
        "consecutive_failed_probes": 2,
        "probe_interval_ms": 200,
    })
    report["rto_rpo"].update({
        "fence_started_at_ms": 101900,
        "promotion_started_at_ms": 102900,
        "client_success_at_ms": 104500,
        "rto_ms": 3400,
        "rto_definition": "failure_detected_at_ms to first successful client write/read on promoted primary (row 904)",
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
        "rto_ms_limit": 4000,
        "rpo_rows_limit": 0,
        "observed_rto_ms": 3400,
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
    report = add_w206_fields(valid_report())
    report["fencing_provider"] = "external_command"
    report["fencing_kind"] = "external_command"
    report["fencing_scope"] = "operator_supplied_external_command"
    report["fencing_command_configured"] = True
    report["config"]["fencing_timeout_seconds"] = 10
    for entry in report["state_machine"]["transitions"]:
        if entry.get("scenario") == "positive_auto_failover":
            if entry.get("to") == "FENCING":
                entry["reason"] = ("quorum_majority=true epoch=2 candidate=standby grants=3/3; "
                                   "kind=external_command scope=operator_supplied_external_command; "
                                   "invoking external fencing command hook on old primary container "
                                   "(command redacted, timeout_s=10)")
            elif entry.get("from") == "FENCING" and entry.get("to") == "PROMOTING":
                entry["reason"] = ("fence_confirmed=true kind=external_command provider=external_command "
                                   "exit_code=0 timed_out=false timeout_s=10 write_probe=timeout; quorum_majority=true")
        elif entry.get("scenario") == "negative_fence_failure":
            if entry.get("to") == "FENCING":
                entry["reason"] = ("quorum_majority=true epoch=4 grants=3/3; kind=external_command; "
                                   "invoking external fencing command hook with injected failure (nonexistent target, command redacted)")
            elif entry.get("to") == "REFUSED":
                entry["reason"] = ("refusal=FENCE_UNCONFIRMED: injected external_command fence command failed rc=1 "
                                   "timed_out=false; fence_confirmed=false; promotion_attempted=false; "
                                   "old_primary_alive=true; timeline_unchanged=true")
    report["fence"] = {
        "kind": "external_command",
        "provider": "external_command",
        "scope": "operator_supplied_external_command",
        "policy": "automatic-external-command",
        "action": ("external fence command (operator-supplied, raw command redacted): "
                   "PGRUST_FENCE_NODE=primary PGRUST_FENCE_EPOCH=2 "
                   "PGRUST_FENCE_TARGET=w181-ha-demo-primary"),
        "command_configured": True,
        "timeout_seconds": 10,
        "result": "confirmed",
        "timed_out": False,
        "evidence_captured": True,
        "durations_ms": 120,
        "output_excerpt": "fenced container w181-ha-demo-primary rc=0",
        "attempted": True,
        "performed": True,
        "confirmed": True,
        "confirmation_method": "external fencing command exit 0 within timeout + bounded write probe rejected",
        "container_running_before": True,
        "container_running_after": False,
        "exit_code": "0",
        "before_promotion": True,
        "fence_confirmed_before_promotion": True,
        "post_fence_write_probe": "timeout",
        "old_primary_accepted_write_after_fence": False,
        "post_promotion_write_probe": "timeout",
        "old_primary_accepted_write_after_promotion": False,
    }
    report["promotion"]["allowed_reason"] = (
        "quorum majority epoch 2 granted (3/3 witness containers) and external_command fence "
        "confirmed before promote (provider exit 0 within timeout, write probe rejected)")
    report["negative_fence_failure"].update({
        "scenario": "partition current primary and inject external_command fence command failure (nonexistent target) with witness majority epoch 4 available",
        "failure_signal": ("primary_sql_probe_failed_network_partitioned: sql_probe=timeout; "
                           "external_command_injected_failure; fence unconfirmed"),
        "fence_provider": "external_command",
        "fence_action": ("external_command (injected failure: redacted operator command rc=1 timeout_s=10 "
                         "timed_out=false; real target w181-ha-demo-standby not passed/stopped)"),
        "fence_error": "fence target nonexistent rc=1",
        "fence_exit_code": "1",
        "fence_result": "unconfirmed_exit_rc_1",
        "fence_timed_out": False,
        "fence_evidence_captured": True,
        "fence_output_excerpt": "target not found rc=1",
        "refusal_reason": ("refusal=FENCE_UNCONFIRMED: fence_attempted=true kind=external_command "
                           "provider=external_command injected failure rc=1 timed_out=false confirmed=false; "
                           "promotion_attempted=false; old_primary_alive=true"),
    })
    return report


def render_ok(report):
    out = io.StringIO()
    err = io.StringIO()
    try:
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            experimental_report.RENDERERS["ha-multicontainer"](report, "synthetic.json")
    except SystemExit:
        return False
    return True


def render_fails(report):
    return not render_ok(report)


class HaMulticontainerReportTest(unittest.TestCase):
    def test_valid_report_passes_and_summarizes(self):
        report = valid_report()
        self.assertTrue(render_ok(report))
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            experimental_report.RENDERERS["ha-multicontainer"](report, "x.json")
        text = buf.getvalue()
        self.assertIn("EXPERIMENTAL", text)
        self.assertIn("not production", text.lower())
        self.assertIn("single Docker host", text)
        self.assertIn("container_stop", text)
        self.assertIn("SyncRep timeout/cancel", text)
        self.assertIn("no_silent_sync_ack=True", text)

    def test_rejects_flags_and_anti_production_claims(self):
        for field, value in (
                ("experimental_ha_multicontainer", False),
                ("production_supported", True),
                ("automatic_failover", False),
                ("automatic_fencing", False),
                ("fencing_kind", "local_process_stop"),
                ("fencing_scope", "multi_host_daemon"),
                ("multi_host", True),
                ("consensus_simulation", False),
                ("stonith_proof", True),
                ("production_fencing", True),
                ("drill", "ha_quorum_fencing"),
                ("status", "FAIL"),
                ("exit_code", 1),
                ("error", "boom")):
            report = valid_report()
            report[field] = value
            self.assertTrue(render_fails(report), field)
        for needle in ("single-docker-host", "isolated", "bridge", "no published host ports",
                       "not multi-host", "not production", "not stonith", "consensus"):
            report = valid_report()
            report["topology"] = report["topology"].lower().replace(needle, "redacted")
            self.assertTrue(render_fails(report), needle)

    def test_rejects_gate_config_and_rto_scope_tampering(self):
        for field, value in (("flag", "--experimental-ha-quorum"),
                             ("default_exit_code", 0),
                             ("live_flag_enabled", False),
                             ("bounded_config", False)):
            report = valid_report()
            report["gate"][field] = value
            self.assertTrue(render_fails(report), field)
        for field, value in (("timeout_seconds", 0), ("lease_ms", 100),
                             ("renew_ms", 10), ("failure_timeout_ms", 1),
                             ("renew_ms", 4000), ("bounded", False),
                             ("rto_scope", "production SLA")):
            report = valid_report()
            report["config"][field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_docker_topology_and_isolation_tampering(self):
        for field, value in (("network", ""), ("network_driver", "host"), ("subnet", ""),
                             ("published_host_ports", ["0.0.0.0:55432:55432"]),
                             ("server_user", "root"), ("pgrust_bin_mount", "read_write"),
                             ("single_docker_host", False), ("multi_host", True),
                             ("container_isolation", "single container")):
            report = valid_report()
            report["docker"][field] = value
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["docker"]["containers"]["witness2"] = report["docker"]["containers"]["witness1"]
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["docker"]["container_ips"]["standby"] = report["docker"]["container_ips"]["primary"]
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["docker"]["volumes"] = report["docker"]["volumes"][:4]
        self.assertTrue(render_fails(report))

    def test_rejects_tools_versions_witnesses_tampering(self):
        for field, value in (("pg_tools_version", "psql 17"),
                             ("pgrust_version", "postgres 18"),
                             ("pgrust_initdb_version", "initdb 18")):
            report = valid_report()
            report[field] = value
            self.assertTrue(render_fails(report), field)
        for field, value in (("voters", 5), ("majority", 3),
                             ("model", "single-host-localhost-tcp-witness-simulation"),
                             ("port", 5432), ("persistent_state_volumes", False)):
            report = valid_report()
            report["witnesses"][field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_lease_and_quorum_tampering(self):
        for field, value in (("voters", 5), ("majority", 3), ("model", "raft"),
                             ("initial_epoch", 0), ("new_epoch", 3),
                             ("minority_attempt_epoch", 2), ("stale_epoch", 2),
                             ("fence_failure_attempt_epoch", 3), ("epochs_monotonic", False)):
            report = valid_report()
            report["lease"][field] = value
            self.assertTrue(render_fails(report), field)
        for block, field, value in (
                ("initial", "granted", False), ("initial", "grants", 2),
                ("renewal_loop", "healthy_renewals", 1),
                ("renewal_loop", "enabled", False),
                ("healthy_renewal", "granted", False),
                ("positive_promotion_quorum", "grants", 1),
                ("positive_promotion_quorum", "epoch", 1),
                ("minority_renewal", "grants", 2),
                ("minority_renewal", "refusal_code", "STALE_EPOCH"),
                ("minority_promotion_attempt", "grants", 2),
                ("minority_promotion_attempt", "candidate", "standby"),
                ("stale_epoch_promotion_attempt", "grants", 1),
                ("stale_epoch_promotion_attempt", "refusal_code", "NO_MAJORITY"),
                ("fence_failure_quorum", "grants", 1),
                ("fence_failure_quorum", "epoch", 3)):
            report = valid_report()
            report["lease"][block][field] = value
            self.assertTrue(render_fails(report), block + "." + field)

    def test_rejects_vote_tampering(self):
        report = valid_report()
        report["quorum_votes"] = report["quorum_votes"][:-1]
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
            if vote["scenario"] == "fence_failure_quorum":
                vote["epoch"] = 2
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["quorum_votes"][0]["witness"] = "w9"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["quorum_votes"][0]["port"] = 1234
        self.assertTrue(render_fails(report))
        report = valid_report()
        del report["quorum_votes"][0]["response"]
        self.assertTrue(render_fails(report))

    def test_rejects_state_machine_tampering(self):
        report = valid_report()
        report["state_machine"]["name"] = "production_ha"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["state_machine"]["states"] = ["STABLE", "SUSPECT"]
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["state_machine"]["transition_count"] = 9
        self.assertTrue(render_fails(report))
        report = valid_report()
        del report["state_machine"]["transitions"][0]
        report["state_machine"]["transition_count"] = len(report["state_machine"]["transitions"])
        self.assertTrue(render_fails(report))
        report = valid_report()
        for entry in report["state_machine"]["transitions"]:
            if entry["scenario"] == "negative_fence_failure" and entry["to"] == "REFUSED":
                entry["to"] = "PROMOTING"
        self.assertTrue(render_fails(report))
        report = valid_report()
        for entry in report["state_machine"]["transitions"]:
            if entry["scenario"] == "positive_auto_failover" and entry["from"] == "FENCING":
                entry["reason"] = "promoted without fence"
        self.assertTrue(render_fails(report))
        report = valid_report()
        for entry in report["state_machine"]["transitions"]:
            if entry["scenario"] == "negative_minority" and entry["to"] == "REFUSED":
                entry["reason"] = "refused"
        self.assertTrue(render_fails(report))

    def test_rejects_failure_detection_tampering(self):
        report = valid_report()
        report["failure_detection"]["model"] = "production_failure_detector"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["failure_detection"]["probes"].remove("lease_expiry")
        self.assertTrue(render_fails(report))
        for field, value in (("detected", False), ("primary_sql_probe", "success"),
                             ("lease_expired", False), ("replication_sync", True),
                             ("failure_timeout_ms", 999)):
            report = valid_report()
            report["failure_detection"]["positive"][field] = value
            self.assertTrue(render_fails(report), field)
        for field, value in (("detected", False), ("lease_grants", 2),
                             ("refusal_code", "STALE_EPOCH")):
            report = valid_report()
            report["failure_detection"]["minority"][field] = value
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["failure_detection"]["fence_failure"]["fence_injected_failure"] = False
        self.assertTrue(render_fails(report))

    def test_rejects_fence_and_before_promotion_tampering(self):
        for field, value in (("kind", "local_process_stop"),
                             ("scope", "host_root"),
                             ("policy", "manual"),
                             ("action", "kill -9 process"),
                             ("attempted", False), ("performed", False),
                             ("confirmed", False),
                             ("confirmation_method", "assumed"),
                             ("container_running_before", False),
                             ("container_running_after", True),
                             ("exit_code", "137"),
                             ("before_promotion", False),
                             ("fence_confirmed_before_promotion", False),
                             ("post_fence_write_probe", ""),
                             ("old_primary_accepted_write_after_fence", True),
                             ("post_promotion_write_probe", ""),
                             ("old_primary_accepted_write_after_promotion", True)):
            report = valid_report()
            report["fence"][field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_promotion_tampering(self):
        for field, value in (("allowed", False), ("performed", False),
                             ("allowed_reason", "promoted"),
                             ("pg_promote_result", "f"),
                             ("fence_before_promote", False),
                             ("fence_confirmed_before_promote", False),
                             ("quorum_majority", False), ("quorum_epoch", 1),
                             ("automatic_failover", False),
                             ("refused_minority", False),
                             ("refused_minority_reason", "ALLOWED"),
                             ("refused_fence_unconfirmed", False),
                             ("refused_fence_unconfirmed_reason", "ALLOWED"),
                             ("refused_stale_epoch", False),
                             ("refused_stale_epoch_reason", "ALLOWED"),
                             ("refused_attempt_created_timeline", True),
                             ("copied_sync_names", ""),
                             ("copied_sync_names_cleared", False),
                             ("post_promote_rows", "")):
            report = valid_report()
            report["promotion"][field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_timeline_acked_local_and_no_silent_ack_tampering(self):
        for field, value in (("old_timeline", 0), ("new_timeline", 3),
                             ("timeline_bumped", False),
                             ("acked_rows", "900"),
                             ("acked_checksum", ""),
                             ("local_only_rows", "903"),
                             ("unacked_rows", "903"),
                             ("acked_rows_preserved", False),
                             ("local_only_absent_on_promoted", False),
                             ("no_dual_writable_rows", False)):
            report = valid_report()
            report[field] = value
            self.assertTrue(render_fails(report), field)
        for field, value in (("row", 902), ("wait_event", "IO"),
                             ("timed_out", False), ("committed", True),
                             ("no_silent_ack", False), ("output", "")):
            report = valid_report()
            report["unacked_sync_attempt"][field] = value
            self.assertTrue(render_fails(report), field)
        for field, value in (("wait_event", "IO"), ("unacked_row", 902),
                             ("timeout_without_sync_ack", False),
                             ("committed_after_timeout", True),
                             ("local_only_row", 901),
                             ("local_commit_after_partition", False)):
            report = valid_report()
            report["blocked_sync"][field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_syncrep_timeout_hang_and_silent_ack(self):
        report = valid_report()
        del report["syncrep_timeout"]
        self.assertTrue(render_fails(report), "missing block")
        report = valid_report()
        report["syncrep_timeout"]["commit_prepared"]["hang_detected"] = True
        self.assertTrue(render_fails(report), "hang_detected")
        report = valid_report()
        report["syncrep_timeout"]["commit_prepared"]["duration_max_ms"] = 3500
        self.assertTrue(render_fails(report), "duration bound")
        report = valid_report()
        report["syncrep_timeout"]["commit_prepared"]["all_rc_zero"] = False
        self.assertTrue(render_fails(report), "rc")
        report = valid_report()
        report["syncrep_timeout"]["commit_prepared"]["all_warning"] = False
        self.assertTrue(render_fails(report), "missing warning")
        report = valid_report()
        report["syncrep_timeout"]["commit_prepared"]["waiters_final"] = 1
        self.assertTrue(render_fails(report), "waiters_final")
        report = valid_report()
        report["syncrep_timeout"]["commit_prepared"]["prepared_final"] = 1
        self.assertTrue(render_fails(report), "prepared_final")
        report = valid_report()
        report["syncrep_timeout"]["commit_prepared"]["normal_500ms"]["prepared_left"] = 1
        self.assertTrue(render_fails(report), "prepared_left")
        report = valid_report()
        report["syncrep_timeout"]["normal_sync_commit"]["row_committed_before_release"] = True
        self.assertTrue(render_fails(report), "silent normal ack")
        report = valid_report()
        report["syncrep_timeout"]["no_silent_sync_ack"] = False
        self.assertTrue(render_fails(report), "no_silent_sync_ack")
        report = valid_report()
        report["syncrep_timeout"]["standby_rows_before_resume"] = 9
        self.assertTrue(render_fails(report), "pre-resume leak")
        report = valid_report()
        report["syncrep_timeout"]["waiters_final"] = 1
        self.assertTrue(render_fails(report), "top-level waiters_final")
        report = valid_report()
        report["syncrep_timeout"]["prepared_final"] = 1
        self.assertTrue(render_fails(report), "top-level prepared_final")

    def test_rejects_syncrep_timeout_semantics_tampering(self):
        for field, value in (("status", "FAIL"), ("scenario", "sync"),
                             ("standby_partitioned", False),
                             ("standby_container", ""),
                             ("c_contract_verified", False),
                             ("statement_timeout_commit_ignored", False),
                             ("primary_rows_before_resume", 10),
                             ("restored", False), ("replication_resumed", False),
                             ("post_resume_sync_row", 931),
                             ("post_resume_sync_ok", False),
                             ("rows", "920,921"),
                             ("rows_checksum", "9:0123456789abcdef0123456789abcdef"),
                             ("primary_checksum", ""),
                             ("checksums_match", False)):
            report = valid_report()
            report["syncrep_timeout"][field] = value
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["syncrep_timeout"]["standby_checksum"] = "12:00000000000000000000000000000000"
        self.assertTrue(render_fails(report), "checksum mismatch")
        for field, value in (("row", 921), ("statement_timeout_ms", 0),
                             ("observed_ms", 200), ("timeout_ignored", False),
                             ("alive_after_1200ms", False), ("wait_event", "IO"),
                             ("release", "none"), ("release_rc", 1),
                             ("release_elapsed_ms", -1), ("warning", False),
                             ("local_commit", False)):
            report = valid_report()
            report["syncrep_timeout"]["normal_sync_commit"][field] = value
            self.assertTrue(render_fails(report), "normal." + field)
        for field, value in (("iterations", 4), ("iterations", 9),
                             ("big_savepoints", 100), ("statement_timeout_ms", 500),
                             ("all_local_commit", False), ("duration_min_ms", 0),
                             ("duration_max_ms", 0), ("duration_min_ms", 20)):
            report = valid_report()
            report["syncrep_timeout"]["commit_prepared"][field] = value
            self.assertTrue(render_fails(report), "cp." + field)
        report = valid_report()
        report["syncrep_timeout"]["commit_prepared"]["duration_min_ms"] = 20
        report["syncrep_timeout"]["commit_prepared"]["duration_max_ms"] = 10
        self.assertTrue(render_fails(report), "cp.min>max")
        for field, value in (("rc", 1), ("elapsed_ms", 100), ("elapsed_ms", 3500),
                             ("warning", False), ("local_commit", False)):
            report = valid_report()
            report["syncrep_timeout"]["commit_prepared"]["normal_500ms"][field] = value
            self.assertTrue(render_fails(report), "cp500." + field)
        for field, value in (("row", 928), ("wait_event", "IO"), ("rc", 1),
                             ("elapsed_ms", 3500), ("warning", False),
                             ("local_commit", False)):
            report = valid_report()
            report["syncrep_timeout"]["cancel"][field] = value
            self.assertTrue(render_fails(report), "cancel." + field)
        for field, value in (("row", 929), ("wait_event", "IO"), ("rc", 0),
                             ("elapsed_ms", 3500), ("warning", False),
                             ("local_commit", False), ("backend_gone", False),
                             ("connection_lost", False)):
            report = valid_report()
            report["syncrep_timeout"]["terminate"][field] = value
            self.assertTrue(render_fails(report), "terminate." + field)
        for field, value in (("row", 930), ("wait_event", "IO"),
                             ("backend_still_waiting", False),
                             ("replicated_after_resume", False)):
            report = valid_report()
            report["syncrep_timeout"]["client_disconnect"][field] = value
            self.assertTrue(render_fails(report), "disconnect." + field)

    def test_rejects_negative_minority_and_fence_failure_tampering(self):
        for field, value in (("injected", False), ("scenario", ""),
                             ("failure_signal", "timeout"),
                             ("refused", False), ("refusal_code", "STALE_EPOCH"),
                             ("grants", 2), ("votes_required", 3),
                             ("fence_attempted", True),
                             ("fence_not_attempted", False),
                             ("promotion_attempted", True),
                             ("promotion_not_attempted", False),
                             ("standby_in_recovery", False),
                             ("timeline_unchanged", False),
                             ("stale_epoch_refused", False),
                             ("stale_epoch_code", "NO_MAJORITY"),
                             ("stale_epoch_grants", 1),
                             ("stale_epoch_timeline_unchanged", False),
                             ("stale_epoch_standby_in_recovery", False)):
            report = valid_report()
            report["negative_minority"][field] = value
            self.assertTrue(render_fails(report), field)
        for field, value in (("injected", False), ("scenario", ""),
                             ("failure_signal", "partition"),
                             ("quorum_granted", False), ("quorum_epoch", 3),
                             ("quorum_grants", 1),
                             ("fence_attempted", False),
                             ("fence_confirmed", True),
                             ("fence_action", "skipped"),
                             ("fence_error", ""),
                             ("old_primary_running_after_fence", False),
                             ("old_primary_alive", False),
                             ("refused", False),
                             ("refusal_code", "NO_MAJORITY"),
                             ("refusal_reason", "allowed"),
                             ("promotion_attempted", True),
                             ("promotion_not_attempted", False),
                             ("promotion_performed", True),
                             ("standby_in_recovery", False),
                             ("timeline_unchanged", False),
                             ("no_dual_writable", False),
                             ("standby_rejected_write_probe", False),
                             ("restored", False),
                             ("replication_resumed", False)):
            report = valid_report()
            report["negative_fence_failure"][field] = value
            self.assertTrue(render_fails(report), field)

    def test_rejects_client_retry_rejoin_and_rto_tampering(self):
        report = valid_report()
        report["client_retry"]["attempts"] = 1
        report["client_retry"]["failed_attempts"] = 0
        self.assertTrue(render_fails(report))
        for field, value in (("bounded", False), ("succeeded", False),
                             ("row", 910), ("elapsed_ms", -1),
                             ("last_error", ""), ("target", "")):
            report = valid_report()
            report["client_retry"][field] = value
            self.assertTrue(render_fails(report), field)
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
                             ("final_checksum", ""), ("final_timeline", 3)):
            report = valid_report()
            report["rejoin"][field] = value
            self.assertTrue(render_fails(report), field)
        for field, value in (("scope", "production SLA"),
                             ("failure_injected_at_ms", 0),
                             ("failure_detected_at_ms", 99999),
                             ("fence_completed_at_ms", 100999),
                             ("promotion_completed_at_ms", 101999),
                             ("failover_rto_ms", 999),
                             ("client_reconnect_ms", -1),
                             ("acked_rpo_rows_lost", 1),
                             ("acked_rows_preserved", False),
                             ("local_only_rows_excluded_on_promoted", False)):
            report = valid_report()
            report["rto_rpo"][field] = value
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["failure_detection"]["positive"]["detected_at_ms"] = 101200
        self.assertTrue(render_fails(report))


    def test_accepts_w206_failure_detector_rto_rpo_sla_fields(self):
        report = add_w206_fields(valid_report())
        self.assertTrue(render_ok(report))
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            experimental_report.RENDERERS["ha-multicontainer"](report, "x.json")
        text = buf.getvalue()
        self.assertIn("rto_ms=3400", text)
        self.assertIn("SLA", text)
        self.assertIn("report-only", text)
        # optional SLA thresholds may be unset -> NOT_CONFIGURED with limits null
        report = add_w206_fields(valid_report())
        report["sla"].update({
            "rto_ms_limit": None,
            "rpo_rows_limit": None,
            "rto_check": "NOT_CONFIGURED",
            "rpo_check": "NOT_CONFIGURED",
            "overall": "NOT_CONFIGURED",
        })
        self.assertTrue(render_ok(report))

    def test_rejects_w206_failure_detector_tampering(self):
        for key, value in (("probe_interval_ms", 49), ("probe_interval_ms", 10001),
                           ("failure_threshold", 0), ("failure_threshold", 11),
                           ("promote_timeout_ms", 99), ("promote_timeout_ms", 600001),
                           ("fencing_timeout_seconds", 0), ("fencing_timeout_seconds", 121),
                           ("probe_interval_ms", True)):
            report = add_w206_fields(valid_report())
            report["config"][key] = value
            self.assertTrue(render_fails(report), (key, value))
        for key, value in (("failure_threshold", 1),
                           ("probe_interval_ms", 100),
                           ("consecutive_failed_probes", 0),
                           ("consecutive_failed_probes", 1)):
            report = add_w206_fields(valid_report())
            report["failure_detection"]["positive"][key] = value
            self.assertTrue(render_fails(report), (key, value))

    def test_rejects_w206_rto_rpo_extended_tampering(self):
        for key, value in (("rto_ms", 0),
                           ("rto_ms", 999),
                           ("rto_ms", -1),
                           ("fence_started_at_ms", 100),
                           ("promotion_started_at_ms", 0),
                           ("client_success_at_ms", 0),
                           ("client_success_at_ms", 104499),
                           ("rto_definition", ""),
                           ("rto_definition", "production SLA")):
            report = add_w206_fields(valid_report())
            report["rto_rpo"][key] = value
            self.assertTrue(render_fails(report), (key, value))
        for key, value in (("acked_rows_lost", 1),
                           ("rpo_rows_lost", 1),
                           ("unacked_rows_committed", 1),
                           ("acked_rows_preserved", False),
                           ("local_only_rows_excluded_on_promoted", False),
                           ("local_only_rows_excluded", 0),
                           ("acked_rows_committed", 9)):
            report = add_w206_fields(valid_report())
            report["rto_rpo"]["rpo"][key] = value
            self.assertTrue(render_fails(report), (key, value))
        report = add_w206_fields(valid_report())
        del report["rto_rpo"]["rpo"]
        self.assertTrue(render_fails(report))
        # legacy report without any W206 rto/rpo fields still passes
        self.assertTrue(render_ok(valid_report()))

    def test_rejects_w206_sla_tampering(self):
        for key, value in (("scope", "production SLA"),
                           ("rto_ms_limit", 0),
                           ("rto_ms_limit", 600001),
                           ("rpo_rows_limit", -1),
                           ("rpo_rows_limit", 1000001),
                           ("observed_rto_ms", 3401),
                           ("observed_rpo_rows", 1),
                           ("rto_check", "FAIL"),
                           ("rpo_check", "FAIL"),
                           ("overall", "FAIL"),
                           ("enforce", True),
                           ("report_only", False),
                           ("enforce", "false")):
            report = add_w206_fields(valid_report())
            report["sla"][key] = value
            self.assertTrue(render_fails(report), (key, value))
        report = add_w206_fields(valid_report())
        report["sla"]["rto_ms_limit"] = 3000
        report["sla"]["rto_check"] = "FAIL"
        report["sla"]["overall"] = "FAIL"
        self.assertTrue(render_ok(report))  # report-only FAIL still PASS report
        report["sla"]["enforce"] = True
        report["sla"]["report_only"] = False
        self.assertTrue(render_fails(report))  # enforced FAIL cannot be PASS
        report = add_w206_fields(valid_report())
        report["sla"]["rpo_rows_limit"] = None
        report["sla"]["rpo_check"] = "NOT_CONFIGURED"
        self.assertTrue(render_ok(report))
        report["sla"]["rpo_check"] = "PASS"
        self.assertTrue(render_fails(report))

    def test_accepts_external_fencing_provider_report(self):
        report = external_fence_report()
        self.assertTrue(render_ok(report))
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            experimental_report.RENDERERS["ha-multicontainer"](report, "x.json")
        text = buf.getvalue()
        self.assertIn("external_command", text)
        self.assertIn("not production", text.lower())
        self.assertIn("stonith_proof=false", text)

    def test_rejects_external_fencing_provider_tampering(self):
        for field, value in (("fencing_provider", "ipmi"),
                             ("fencing_provider", "container_stop"),
                             ("fencing_kind", "container_stop"),
                             ("fencing_scope", "local_docker_daemon"),
                             ("fencing_command_configured", False),
                             ("fencing_command_configured", "true")):
            report = external_fence_report()
            report[field] = value
            self.assertTrue(render_fails(report), (field, value))
        for field, value in (("provider", "container_stop"),
                             ("kind", "container_stop"),
                             ("scope", "local_docker_daemon"),
                             ("policy", "automatic-container-stop"),
                             ("command_configured", False),
                             ("timeout_seconds", 5),
                             ("result", "unconfirmed_exit_rc_1"),
                             ("timed_out", True),
                             ("evidence_captured", False),
                             ("durations_ms", -1),
                             ("output_excerpt", "x" * 1300),
                             ("confirmation_method", "docker inspect State.Running=false + bounded write probe rejected"),
                             ("exit_code", "1"),
                             ("action", "docker stop container w181-ha-demo-primary"),
                             ("container_running_before", "true")):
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
        report["fence"]["output_excerpt"] = None
        self.assertTrue(render_fails(report))
        for field, value in (("fence_provider", "container_stop"),
                             ("fence_exit_code", "0"),
                             ("fence_timed_out", "false"),
                             ("fence_result", "confirmed"),
                             ("fence_evidence_captured", False),
                             ("fence_output_excerpt", None)):
            report = external_fence_report()
            report["negative_fence_failure"][field] = value
            self.assertTrue(render_fails(report), (field, value))
        # timeout negative variant accepted when exit=124/result/timeout consistent
        report = external_fence_report()
        report["negative_fence_failure"].update({
            "fence_exit_code": "124",
            "fence_result": "unconfirmed_timeout",
            "fence_timed_out": True,
        })
        self.assertTrue(render_ok(report))

    def test_legacy_report_without_w206_fields_still_valid(self):
        report = valid_report()
        for key in ("fencing_provider", "fencing_command_configured", "sla"):
            self.assertNotIn(key, report)
        for key in ("probe_interval_ms", "failure_threshold",
                    "promote_timeout_ms", "fencing_timeout_seconds"):
            self.assertNotIn(key, report["config"])
        for key in ("rto_ms", "rpo", "client_success_at_ms"):
            self.assertNotIn(key, report["rto_rpo"])
        self.assertTrue(render_ok(report))

    def test_rejects_cleanup_steps_and_cli_usage(self):
        for field, value in (("performed", False), ("kept", True),
                             ("containers_removed", False),
                             ("network_removed", False),
                             ("volumes_removed", False),
                             ("published_host_ports", ["55432:55432"]),
                             ("leftover_containers", 1),
                             ("leftover_networks", 1),
                             ("leftover_volumes", 1),
                             ("error", "leftover")):
            report = valid_report()
            report["cleanup"][field] = value
            self.assertTrue(render_fails(report), field)
        report = valid_report()
        report["steps"][0]["status"] = "FAIL"
        self.assertTrue(render_fails(report))
        report = valid_report()
        report["steps"] = [s for s in report["steps"]
                           if s["name"] != "negative_fence_unconfirmed_refusal"]
        self.assertTrue(render_fails(report))
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(experimental_report.main(["experimental_report.py", "--help"]), 0)
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(experimental_report.main(["experimental_report.py", "ha-multicontainer"]), 2)
            self.assertEqual(experimental_report.main(["experimental_report.py", "bogus", "x"]), 2)


if __name__ == "__main__":
    unittest.main()
