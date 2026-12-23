#!/usr/bin/env python3
"""Validate and summarize experimental live-drill JSON reports.

Used by .github/workflows/experimental-live-drills.yml so the scheduled
experimental jobs fail closed when a drill unexpectedly SKIPs, drops an
experimental gate, or loses its "not production evidence" markers. The
Markdown printed to stdout always labels the result as experimental.

Usage:
  scripts/ci/experimental_report.py <kind> <report.json>

Kinds:
  self-pitr-gate     gated default self-pitr run (no experimental flag)
  self-pitr          experimental pgrust -> pgrust self-PITR run (requires
                     full-feature library-backed extension coverage)
  replication-gate   gated default pgrust physical failover run
  replication-tls    experimental TLS/SCRAM + pgrust promotion run
  sync-rep           synchronous replication live drill (trust/default path)
  sync-rep-tls       synchronous replication live drill (--tls-scram path)
  split-brain        experimental HA split-brain/fencing characterization
  walgen-fault-repair experimental WALGEN publish fault-injection + offline
                     repair drill (error-return fault injection only)

Exit codes: 0 valid report and summary printed, 1 validation failure,
2 usage error.
"""

import json
import sys


def fail(message):
    print("experimental_report.py: error: %s" % message, file=sys.stderr)
    raise SystemExit(1)


def load_report(path):
    try:
        with open(path, encoding="utf-8") as handle:
            report = json.load(handle)
    except OSError as exc:
        fail("cannot read report %s: %s" % (path, exc))
    except json.JSONDecodeError as exc:
        fail("report %s is not valid JSON: %s" % (path, exc))
    if not isinstance(report, dict):
        fail("report %s is not a JSON object" % path)
    return report


def step_by_name(report, name):
    steps = report.get("steps")
    if not isinstance(steps, list):
        fail("report is missing a steps array")
    for step in steps:
        if isinstance(step, dict) and step.get("name") == name:
            return step
    fail("report is missing step %r" % name)


def check(condition, message):
    if not condition:
        fail(message)


def summary_header(title, path):
    print("### %s (EXPERIMENTAL — not production evidence)" % title)
    print("")
    print("- Report: `%s`" % path)
    print("- Status label: experimental disposable-cluster drill; **not** a production-support claim and not a PR/production gate.")


def require_live_pgrust_report(report, label):
    check(report.get("kind") == "live-pgrust-drills", "%s report has unexpected kind %r" % (label, report.get("kind")))
    check(report.get("dry_run") is False, "%s report unexpectedly has dry_run=true" % label)


def render_self_pitr_gate(report, path):
    require_live_pgrust_report(report, "self-pitr gate")
    check(report.get("status") == "PASS_WITH_SKIPS", "self-pitr gate status must be PASS_WITH_SKIPS, got %r" % report.get("status"))
    check(report.get("fail") == 0, "self-pitr gate must have fail=0, got %r" % report.get("fail"))
    check(report.get("skip") == 1, "self-pitr gate must have skip=1 (the gated drill), got %r" % report.get("skip"))
    step = step_by_name(report, "self-pitr")
    check(step.get("status") == "SKIP", "self-pitr gate step must be SKIP, got %r" % step.get("status"))
    detail = str(step.get("detail", ""))
    check("exit 3" in detail, "self-pitr gate detail does not record the exit-3 gate: %s" % detail)
    check("not production evidence" in detail.lower(), "self-pitr gate detail lost the not-production-evidence marker")
    summary_header("Self-PITR default gate (SKIP preserved)", path)
    print("- Result: **PASS_WITH_SKIPS** (pass=%s fail=%s skip=%s); gated `self-pitr` step is **SKIP**, not PASS."
          % (report.get("pass"), report.get("fail"), report.get("skip")))
    print("- Gate detail: %s" % detail)


def render_self_pitr(report, path):
    require_live_pgrust_report(report, "experimental self-pitr")
    check(report.get("status") == "PASS", "experimental self-pitr must be PASS with no SKIPs, got %r" % report.get("status"))
    check(report.get("fail") == 0, "experimental self-pitr must have fail=0, got %r" % report.get("fail"))
    check(report.get("skip") == 0, "experimental self-pitr must have skip=0, got %r" % report.get("skip"))
    check((report.get("pass") or 0) >= 1, "experimental self-pitr reported no PASS steps")
    step = step_by_name(report, "self-pitr")
    check(step.get("status") == "PASS", "experimental self-pitr step must be PASS, got %r" % step.get("status"))
    detail = str(step.get("detail", ""))
    check("experimental pgrust self-PITR passed" in detail, "self-pitr detail lacks experimental pass marker: %s" % detail)
    check("NOT production evidence" in detail, "self-pitr detail lost the NOT-production-evidence marker")
    # W153: the workflow stages a --features main_main/full artifact and runs
    # self-pitr with --require-library-extensions. Fail closed if a future
    # artifact/harness change silently skips the library-backed extension
    # scenario (pgcrypto/hstore/uuid-ossp) instead of executing it.
    check("library-backed extension PITR skipped" not in detail,
          "self-pitr skipped library-backed extension PITR; full-feature artifact/--require-library-extensions not enforced: %s" % detail)
    check("library-backed extensions pgcrypto=1.4/hstore=1.8/uuid-ossp=1.1" in detail,
          "self-pitr detail lacks full-feature library-backed extension coverage: %s" % detail)
    summary_header("Experimental pgrust -> pgrust self-PITR drill", path)
    print("- Result: **PASS** (pass=%s fail=%s skip=%s, %ss); all experimental scenarios and expected negatives behaved as documented."
          % (report.get("pass"), report.get("fail"), report.get("skip"), report.get("duration_seconds")))
    print("- Scope marker: `%s`" % detail)


def require_physical_report(report, label):
    check(report.get("drill") == "physical_failover", "%s report has unexpected drill %r" % (label, report.get("drill")))
    check(report.get("replica_flavor") == "pgrust", "%s must run with replica_flavor=pgrust, got %r" % (label, report.get("replica_flavor")))


def render_replication_gate(report, path):
    require_physical_report(report, "physical failover gate")
    check(report.get("status") == "PASS_WITH_GATED_PROMOTE", "gated physical failover status must be PASS_WITH_GATED_PROMOTE, got %r" % report.get("status"))
    check(report.get("exit_code") == 3, "gated physical failover must record exit_code=3, got %r" % report.get("exit_code"))
    promotion = report.get("promotion", {})
    check(promotion.get("gated") is True, "gated run must report promotion.gated=true")
    check(promotion.get("performed") is False, "gated run must report promotion.performed=false")
    check(promotion.get("experimental_pgrust_promote") is False, "gated run must not enable experimental pgrust promotion")
    check(promotion.get("production_supported") is False, "gated run must report production_supported=false")
    step = step_by_name(report, "promote")
    check(step.get("status") == "GATED", "gated run promote step must be GATED, got %r" % step.get("status"))
    summary_header("Physical failover default pgrust gate (exit 3 preserved)", path)
    print("- Result: **PASS_WITH_GATED_PROMOTE** (exit_code=3); streaming/read-only checks passed and `promote` stayed **GATED** (`performed=false`, no `pg_promote()` call).")
    print("- Step detail: %s" % step.get("detail", ""))


def render_replication_tls(report, path):
    require_physical_report(report, "TLS/SCRAM experimental promotion")
    check(report.get("status") == "PASS", "experimental TLS/SCRAM promotion status must be PASS, got %r" % report.get("status"))
    check(report.get("exit_code") == 0, "experimental TLS/SCRAM promotion must record exit_code=0, got %r" % report.get("exit_code"))
    check(step_by_name(report, "promote").get("status") == "PASS", "experimental promotion step must be PASS")
    promotion = report.get("promotion", {})
    check(promotion.get("performed") is True, "experimental run must report promotion.performed=true")
    check(promotion.get("gated") is False, "experimental run must report promotion.gated=false")
    check(promotion.get("experimental_pgrust_promote") is True, "experimental run must report experimental_pgrust_promote=true")
    check(promotion.get("production_supported") is False, "experimental run must report production_supported=false")
    check(promotion.get("timeline_bumped") is True, "experimental run must verify the timeline bump")
    tls = report.get("tls", {})
    check(tls.get("enabled") is True, "TLS/SCRAM run must report tls.enabled=true")
    check(tls.get("mode") == "self-signed-disposable", "TLS mode must be self-signed-disposable, got %r" % tls.get("mode"))
    check(tls.get("auth") == "scram-sha-256", "TLS auth must be scram-sha-256, got %r" % tls.get("auth"))
    check(tls.get("sslmode") == "verify-full", "TLS sslmode must be verify-full, got %r" % tls.get("sslmode"))
    check(tls.get("nonssl_rejected") is True, "TLS run must reject non-SSL TCP")
    check(tls.get("walsender_ssl") is True, "TLS run must observe an SSL walsender")
    summary_header("Experimental TLS/SCRAM + pgrust promotion drill", path)
    print("- Result: **PASS** (exit_code=0); `experimental_pgrust_promote=true`, `production_supported=false`; promotion/performed=true, timeline bump=%s (`%s` -> `%s`)."
          % (promotion.get("timeline_bumped"), promotion.get("primary_timeline"), promotion.get("promoted_timeline")))
    print("- TLS/SCRAM: enabled=%s mode=%s auth=%s sslmode=%s nonssl_rejected=%s client=%s replica=%s walsender=%s post_promote=%s."
          % (tls.get("enabled"), tls.get("mode"), tls.get("auth"), tls.get("sslmode"),
             tls.get("nonssl_rejected"), tls.get("client_ssl_version"),
             tls.get("replica_client_ssl_version"), tls.get("walsender_tls_version"),
             tls.get("post_promote_ssl_version")))


def require_sync_report(report, label):
    check(report.get("drill") == "sync_replication", "%s report has unexpected drill %r" % (label, report.get("drill")))
    check(report.get("status") == "PASS", "%s status must be PASS, got %r" % (label, report.get("status")))
    check(report.get("exit_code") == 0, "%s must record exit_code=0, got %r" % (label, report.get("exit_code")))
    check(report.get("production_supported") is False, "%s must report production_supported=false" % label)
    for name in ("start_primary", "basebackup_and_standbys", "config_validation",
                 "priority_takeover", "quorum", "remote_apply", "cancel_wait",
                 "twophase_sync", "high_load_sync", "promotion_rpo0"):
        step = step_by_name(report, name)
        check(step.get("status") == "PASS", "%s step %s must be PASS, got %r" % (label, name, step.get("status")))
    two_phase = report.get("two_phase", {})
    check(two_phase.get("prepare_waited") is True, "%s must record PREPARE TRANSACTION SyncRep wait" % label)
    check(two_phase.get("prepare_wait_event") == "SyncRep", "%s PREPARE wait event must be SyncRep, got %r" % (label, two_phase.get("prepare_wait_event")))
    check(two_phase.get("commit_prepared_waited") is True, "%s must record COMMIT PREPARED SyncRep wait" % label)
    check(two_phase.get("commit_prepared_wait_event") == "SyncRep", "%s COMMIT PREPARED wait event must be SyncRep, got %r" % (label, two_phase.get("commit_prepared_wait_event")))
    check(two_phase.get("dead_standby_waited") is True, "%s must record dead-standby 2PC SyncRep wait" % label)
    check((two_phase.get("rows_applied") or 0) >= 1, "%s must verify the 2PC row applied after COMMIT PREPARED" % label)
    load = report.get("high_load", {})
    check(load.get("total_commits", 0) >= 1, "%s high-load must commit at least 1 row" % label)
    check(load.get("acked_commits") == load.get("total_commits"), "%s high-load acked commits must equal total commits" % label)
    check(load.get("all_rows_present_primary") is True, "%s high-load acked rows must be present on primary" % label)
    check(load.get("all_rows_present_standby") is True, "%s high-load acked rows must be present on sync standby" % label)
    check(load.get("sync_standby_state") == "sync", "%s high-load sync standby state must be sync, got %r" % (label, load.get("sync_standby_state")))
    check(load.get("latency_ms_avg", 0) <= load.get("avg_latency_threshold_ms", 0), "%s high-load average latency exceeded its sanity bound" % label)
    check(load.get("elapsed_ms", 0) > 0, "%s high-load must record elapsed_ms" % label)
    tls = report.get("tls", {})
    cascade = report.get("cascade", {})
    chain = report.get("promotion_chain", {})
    if cascade.get("enabled") is True:
        step = step_by_name(report, "cascade_sync")
        check(step.get("status") == "PASS", "%s cascade_sync step must be PASS" % label)
        check(bool(cascade.get("rows")), "%s cascade must record acked cascade rows" % label)
        check(bool(cascade.get("checksum")), "%s cascade must record acked-row checksum" % label)
        check(cascade.get("standby_sync_priority") == 0, "%s cascading walsender sync_priority must be 0" % label)
        check(cascade.get("standby_sync_state") == "async", "%s cascading walsender sync_state must be async" % label)
        check(cascade.get("sync_names_on_standby_ignored") is True, "%s cascade must show sync names on standby are ignored for cascading sender" % label)
        check(cascade.get("remote_apply_wait_event") == "SyncRep", "%s cascade remote_apply wait event must be SyncRep" % label)
        check(cascade.get("cascade_received_while_upstream_replay_paused") is True, "%s cascade must receive WAL while upstream replay is paused" % label)
        check(cascade.get("dead_cascade_async_commit_acked") is True, "%s dead cascaded standby must not block primary sync commits" % label)
        check(cascade.get("caught_up") is True, "%s restarted cascaded standby must catch up" % label)
        check(cascade.get("followed_promotion") is True, "%s cascaded standby must follow promotion" % label)
        check((cascade.get("followed_timeline") or 0) >= 2, "%s cascaded standby must report followed timeline >= 2" % label)
        if label.endswith("TLS/SCRAM"):
            check(bool(cascade.get("client_ssl_version")), "sync-rep-tls cascade must record client TLS version")
            check(cascade.get("walsender_ssl") is True, "sync-rep-tls cascade must observe TLS cascading walsender")
            check(bool(cascade.get("walsender_tls_version")), "sync-rep-tls cascade must record cascading walsender TLS version")
    if chain.get("enabled") is True:
        step = step_by_name(report, "promotion_chain")
        check(step.get("status") == "PASS", "%s promotion_chain step must be PASS" % label)
        check(chain.get("rebuilt_from_promoted") is True, "%s chain must rebuild standby from promoted node" % label)
        check((chain.get("first_timeline") or 0) >= 2, "%s chain first timeline must be >= 2" % label)
        check(chain.get("second_timeline") == (chain.get("first_timeline") or 0) + 1, "%s chain timeline must bump by 1" % label)
        check(bool(chain.get("acked_rows")), "%s chain must record acked rows" % label)
        check(bool(chain.get("checksum")), "%s chain must record checksum" % label)
        check(chain.get("sync_standby_state") == "sync", "%s rebuilt standby must be sync" % label)
        check(chain.get("copied_sync_blocked") is True, "%s chain copied sync names must block until cleared" % label)
        check(chain.get("copied_sync_cleared") is True, "%s chain copied sync names must be cleared and wake waiter" % label)
        check((chain.get("post_promote_rows") or 0) >= 1, "%s chain must commit rows after clearing sync names" % label)
        if label.endswith("TLS/SCRAM"):
            check(chain.get("walsender_ssl") is True, "sync-rep-tls chain must observe TLS chain walsender")
            check(bool(chain.get("post_promote_ssl_version")), "sync-rep-tls chain must record post-promote TLS version")
    proxy = report.get("partition_proxy", {})
    if proxy.get("enabled") is True:
        step = step_by_name(report, "partition_proxy")
        check(step.get("status") == "PASS", "%s partition_proxy step must be PASS" % label)
        check(proxy.get("streaming_through_proxy") is True, "%s must stream sync standby through partition proxy" % label)
        check(proxy.get("freeze_injected") is True, "%s must inject proxy freeze" % label)
        check(proxy.get("freeze_wait_event") == "SyncRep", "%s frozen-proxy commit must wait on SyncRep" % label)
        check(proxy.get("freeze_blocked") is True and proxy.get("freeze_resumed") is True, "%s proxy freeze must block then resume" % label)
        check(proxy.get("freeze_acked") is True and proxy.get("freeze_standby_ok") is True, "%s frozen-proxy acked row must reach standby" % label)
        check(proxy.get("drop_injected") is True, "%s must inject proxy drop" % label)
        check(proxy.get("drop_wait_event") == "SyncRep", "%s dropped-proxy commit must wait on SyncRep" % label)
        check(proxy.get("drop_blocked") is True, "%s proxy drop must block sync commit" % label)
        check(proxy.get("drop_local_acked") is True, "%s local commit should succeed during proxy partition" % label)
        check(proxy.get("old_primary_writable_while_partitioned") is True, "%s must record unfenced old primary writable" % label)
        check(proxy.get("standby_still_in_recovery") is True, "%s partitioned standby must stay in recovery" % label)
        check(proxy.get("automatic_failover") is False, "%s must not claim automatic failover" % label)
        check(proxy.get("automatic_fencing") is False, "%s must not claim automatic fencing" % label)
        check(proxy.get("reconnected") is True and proxy.get("resume_acked") is True, "%s must reconnect and resume commits" % label)
        check(proxy.get("drop_rows") == "500,510,511,512", "%s partition acked rows must be 500,510,511,512, got %r" % (label, proxy.get("drop_rows")))
        check(bool(proxy.get("acked_checksum")), "%s partition must record acked-row checksum" % label)
        check((proxy.get("connections_accepted") or 0) >= 2, "%s proxy must observe initial + reconnected connections" % label)
        check((proxy.get("latency_commits") or 0) >= 1, "%s proxy latency must measure at least 1 commit" % label)
        check((proxy.get("latency_ms_avg") or 0) > 0, "%s proxy latency average must be > 0" % label)
        check((proxy.get("latency_ms_p99") or 0) >= (proxy.get("latency_ms_avg") or 0), "%s proxy p99 must be >= average" % label)
        check((proxy.get("latency_ms_avg") or 0) <= (proxy.get("latency_sanity_bound_ms") or 0), "%s proxy latency exceeded sanity bound" % label)
        check(bool(proxy.get("latency_rows_checksum")), "%s proxy latency rows checksum must be recorded" % label)
        if label.endswith("TLS/SCRAM"):
            check(proxy.get("tls_through_proxy") is True, "sync-rep-tls must verify TLS through proxy")
            check(proxy.get("walsender_ssl") is True, "sync-rep-tls must observe TLS walsender through proxy")
    pf = report.get("partition_failover", {})
    if pf.get("enabled") is True:
        step = step_by_name(report, "partition_failover")
        check(step.get("status") == "PASS", "%s partition_failover step must be PASS" % label)
        check(pf.get("fence_policy") in ("unfenced", "stop"), "%s partition failover fence_policy must be unfenced/stop, got %r" % (label, pf.get("fence_policy")))
        check(pf.get("automatic_failover") is False, "%s partition failover must not claim automatic failover" % label)
        check(pf.get("automatic_fencing") is False, "%s partition failover must not claim automatic fencing" % label)
        check(pf.get("old_primary_writable_while_partitioned") is True, "%s old primary must accept local-only commit during partition" % label)
        if pf.get("fence_policy") == "stop":
            check(pf.get("old_primary_stopped_before_promotion") is True, "%s stop policy must record manual SIGSTOP before promotion" % label)
        if pf.get("fence_policy") == "unfenced":
            check(pf.get("old_primary_writable_after_promote") is True, "%s unfenced old primary must record post-promotion local write" % label)
        check(pf.get("blocked_wait_event") == "SyncRep", "%s partition-failover blocked commit wait event must be SyncRep" % label)
        check(pf.get("blocked_canceled") is True, "%s partition-failover blocked commit must be canceled without silent ack" % label)
        check(pf.get("blocked_local_commit_after_cancel") is True, "%s canceled SyncRep wait must characterize local commit without sync ack" % label)
        check(pf.get("old_primary_timeline") == 1, "%s partition-failover old primary must stay on timeline 1" % label)
        check((pf.get("promoted_timeline") or 0) == 2, "%s partition-failover promoted timeline must be 2" % label)
        check(pf.get("timeline_diverged") is True, "%s partition-failover timelines must diverge" % label)
        check(pf.get("acked_rows") == "800,801", "%s partition-failover acked rows must be 800,801, got %r" % (label, pf.get("acked_rows")))
        check(bool(pf.get("acked_checksum")), "%s partition-failover must record acked checksum" % label)
        check(pf.get("promoted_acked_ok") is True, "%s promoted node must preserve acked rows/checksum" % label)
        check(bool(pf.get("local_only_rows")), "%s partition-failover must record old-primary local-only rows" % label)
        check(pf.get("local_only_absent_on_promoted") is True, "%s local-only rows must be absent on promoted node" % label)
        check(pf.get("copied_sync_names") == "s1", "%s promoted node must inherit copied sync names=s1" % label)
        check(pf.get("copied_sync_blocked") is True, "%s copied sync names on promoted node must block until cleared" % label)
        check(pf.get("copied_sync_cleared") is True, "%s copied sync names on promoted node must be cleared" % label)
        check(pf.get("copied_sync_local_commit_after_cancel") is True, "%s canceled copied-sync wait must be characterized as local commit" % label)
        check(pf.get("rebuild_basebackup") is True and pf.get("rebuild_verifybackup") is True, "%s old primary rebuild must use pg_basebackup + pg_verifybackup" % label)
        check(pf.get("rejoin_async_state") == "async", "%s rebuilt old primary must first rejoin async" % label)
        check(pf.get("rejoin_timeline_replaced") is True, "%s rebuilt old primary must receive promoted timeline" % label)
        check(pf.get("rejoin_caught_up") is True, "%s rebuilt old primary must catch up" % label)
        check(bool(pf.get("rejoin_checksum")), "%s rebuild must record full-table checksum" % label)
        check(pf.get("rejoin_sync_state") == "sync", "%s rebuilt old primary must become sync standby" % label)
        check(pf.get("rejoin_sync_rows") == "820,821,822", "%s post-rejoin sync rows must be 820,821,822, got %r" % (label, pf.get("rejoin_sync_rows")))
        check(bool(pf.get("rejoin_sync_checksum")), "%s post-rejoin sync rows checksum must be recorded" % label)
        check((pf.get("second_promotion_timeline") or 0) == 3, "%s second promotion timeline must be 3, got %r" % (label, pf.get("second_promotion_timeline")))
        check(pf.get("second_acked_rows") == "800,801,820,821,822", "%s second promotion acked rows mismatch: %r" % (label, pf.get("second_acked_rows")))
        check(pf.get("second_promoted_acked_ok") is True, "%s second promotion must preserve acked rows" % label)
        check(bool(pf.get("second_promoted_checksum")), "%s second promotion must preserve full checksum" % label)
        check((pf.get("second_post_promote_rows") or 0) >= 1, "%s second promoted node must commit post-promotion rows" % label)
        check(pf.get("second_local_only_absent") is True, "%s second promoted node must not contain local-only rows" % label)
        if pf.get("second_copied_sync_names"):
            check(pf.get("second_copied_sync_blocked") is True, "%s second copied sync names must block until cleared" % label)
            check(pf.get("second_copied_sync_cleared") is True, "%s second copied sync names must be cleared" % label)
            check(pf.get("second_copied_sync_local_commit_after_cancel") is True, "%s second canceled copied-sync wait must be characterized as local commit" % label)
        if label.endswith("TLS/SCRAM"):
            check(pf.get("rejoin_walsender_ssl") is True, "sync-rep-tls partition failover must observe TLS rejoin walsender")
            check(bool(pf.get("rejoin_catchup_tls_version")), "sync-rep-tls partition failover must record rejoin TLS version")
            check(bool(pf.get("second_promote_post_tls_version")), "sync-rep-tls partition failover must record second-promote client TLS version")
    rotation = report.get("cert_rotation", {})
    if rotation.get("enabled") is True:
        step = step_by_name(report, "tls_cert_rotation")
        check(step.get("status") == "PASS", "%s tls_cert_rotation step must be PASS" % label)
        check(bool(rotation.get("old_serial")) and bool(rotation.get("new_serial")), "%s cert rotation must record serials" % label)
        check(rotation.get("old_serial") != rotation.get("new_serial"), "%s cert rotation serial must change" % label)
        check(rotation.get("old_fingerprint_sha256") != rotation.get("new_fingerprint_sha256"), "%s cert rotation fingerprint must change" % label)
        check(rotation.get("old_not_after") != rotation.get("new_not_after"), "%s cert rotation not_after must change" % label)
        check(rotation.get("peer_new_serial") == rotation.get("new_serial"), "%s s_client must observe new peer cert serial" % label)
        check(rotation.get("peer_new_fingerprint_sha256") == rotation.get("new_fingerprint_sha256"), "%s s_client must observe new peer fingerprint" % label)
        check(rotation.get("peer_new_not_after") == rotation.get("new_not_after"), "%s s_client must observe new peer not_after" % label)
        for key in ("reload_signaled", "old_connection_preserved", "old_connection_pid_same",
                    "old_ca_rejected", "standbys_reloaded", "walsender_reconnected",
                    "walsender_ssl", "sync_acked_after_rotation", "credential_rotated",
                    "old_password_rejected", "new_password_accepted",
                    "passfile_mode_0600", "secret_leak_checked"):
            check(rotation.get(key) is True, "%s cert rotation must record %s=true" % (label, key))
        check(rotation.get("secret_leak_found") is False, "%s cert rotation must not leak secrets" % label)
        check(rotation.get("rows_after_rotation") == "480,481,482", "%s cert rotation acked rows must be 480,481,482, got %r" % (label, rotation.get("rows_after_rotation")))
    if label.endswith("TLS/SCRAM"):
        step = step_by_name(report, "tls_scram")
        check(step.get("status") == "PASS", "sync-rep-tls tls_scram step must be PASS")
        check(tls.get("enabled") is True, "sync-rep-tls must report tls.enabled=true")
        check(tls.get("mode") == "self-signed-disposable", "sync-rep-tls TLS mode must be self-signed-disposable, got %r" % tls.get("mode"))
        check(tls.get("auth") == "scram-sha-256", "sync-rep-tls TLS auth must be scram-sha-256, got %r" % tls.get("auth"))
        check(tls.get("sslmode") == "verify-full", "sync-rep-tls sslmode must be verify-full, got %r" % tls.get("sslmode"))
        check(tls.get("nonssl_rejected") is True, "sync-rep-tls must reject non-SSL TCP")
        check(tls.get("walsender_ssl") is True, "sync-rep-tls must observe TLS walsenders")
        for key in ("client_ssl_version", "replica1_client_ssl_version",
                    "replica2_client_ssl_version", "walsender_tls_version",
                    "post_promote_ssl_version"):
            check(bool(tls.get(key)), "sync-rep-tls must record %s" % key)
    else:
        check(tls.get("enabled") is False, "sync-rep default run must report tls.enabled=false")
    return load, two_phase, tls, cascade, chain


def render_sync_rep(report, path):
    load, two_phase, tls, cascade, chain = require_sync_report(report, "sync-rep")
    summary_header("Synchronous replication live drill (default trust path)", path)
    print("- Result: **PASS** (exit_code=0); disposable pgrust primary + two standbys; `production_supported=false`; not production HA/failover evidence.")
    print("- 2PC: PREPARE waited=%s (%s), COMMIT PREPARED waited=%s (%s), dead-standby PREPARE waited=%s, rows_applied=%s."
          % (two_phase.get("prepare_waited"), two_phase.get("prepare_wait_event"),
             two_phase.get("commit_prepared_waited"), two_phase.get("commit_prepared_wait_event"),
             two_phase.get("dead_standby_waited"), two_phase.get("rows_applied")))
    print("- Bounded high-load: workers=%s x commits=%s total=%s acked=%s elapsed=%sms throughput=%s/s latency_ms min=%s avg=%s p95=%s max=%s (sanity bound %sms, not a production SLA); all_rows primary=%s standby=%s sync_state=%s."
          % (load.get("workers"), load.get("commits_per_worker"), load.get("total_commits"),
             load.get("acked_commits"), load.get("elapsed_ms"), load.get("commits_per_second"),
             load.get("latency_ms_min"), load.get("latency_ms_avg"), load.get("latency_ms_p95"),
             load.get("latency_ms_max"), load.get("avg_latency_threshold_ms"),
             load.get("all_rows_present_primary"), load.get("all_rows_present_standby"),
             load.get("sync_standby_state")))
    print("- TLS: enabled=%s (default trust path)." % tls.get("enabled"))
    if cascade.get("enabled") is True:
        print("- Cascade (primary -> s1 -> s3): rows=%s checksum=%s; cascading walsender priority=%s state=%s; upstream replay paused with remote_apply wait=%s and cascade received WAL=%s; dead cascade commit acked=%s; caught_up=%s; followed_promotion=%s timeline=%s."
              % (cascade.get("rows"), cascade.get("checksum"), cascade.get("standby_sync_priority"),
                 cascade.get("standby_sync_state"), cascade.get("remote_apply_wait_event"),
                 cascade.get("cascade_received_while_upstream_replay_paused"),
                 cascade.get("dead_cascade_async_commit_acked"), cascade.get("caught_up"),
                 cascade.get("followed_promotion"), cascade.get("followed_timeline")))
    if chain.get("enabled") is True:
        print("- Promotion chain: rebuilt_from_promoted=%s timeline=%s->%s; acked_rows=%s checksum=%s; sync_state=%s; copied_sync blocked=%s cleared=%s; post_promote_rows=%s."
              % (chain.get("rebuilt_from_promoted"), chain.get("first_timeline"),
                 chain.get("second_timeline"), chain.get("acked_rows"), chain.get("checksum"),
                 chain.get("sync_standby_state"), chain.get("copied_sync_blocked"),
                 chain.get("copied_sync_cleared"), chain.get("post_promote_rows")))
    proxy = report.get("partition_proxy", {})
    if proxy.get("enabled") is True:
        print("- Partition proxy: streaming=%s freeze_waited=%s acked=%s drop_waited=%s old_primary_writable=%s standby_in_recovery=%s reconnected=%s rows=%s checksum=%s; latency commits=%s delay=%sms min/avg/p50/p95/p99/max=%s/%s/%s/%s/%s/%s ms (disposable, not production SLA)."
              % (proxy.get("streaming_through_proxy"), proxy.get("freeze_wait_event"),
                 proxy.get("freeze_acked"), proxy.get("drop_wait_event"),
                 proxy.get("old_primary_writable_while_partitioned"),
                 proxy.get("standby_still_in_recovery"), proxy.get("reconnected"),
                 proxy.get("drop_rows"), proxy.get("acked_checksum"),
                 proxy.get("latency_commits"), proxy.get("delay_ms"),
                 proxy.get("latency_ms_min"), proxy.get("latency_ms_avg"),
                 proxy.get("latency_ms_p50"), proxy.get("latency_ms_p95"),
                 proxy.get("latency_ms_p99"), proxy.get("latency_ms_max")))
    pf = report.get("partition_failover", {})
    if pf.get("enabled") is True:
        print("- Partition failover (experimental split-brain/rejoin characterization): policy=%s automatic_failover=%s automatic_fencing=%s; blocked_wait=%s canceled_without_ack=%s; old TLI%s vs promoted TLI%s diverged=%s; acked_rows=%s checksum=%s preserved=%s; local_only_rows=%s absent_on_promoted=%s; copied_sync_names=%s blocked=%s cleared=%s; rebuild basebackup=%s verify=%s; rejoin async=%s sync=%s timeline_replaced=%s caught_up=%s full_checksum=%s; post-rejoin sync_rows=%s checksum=%s; second_promotion TLI%s acked_rows=%s acked_ok=%s checksum=%s post_rows=%s local_only_absent=%s."
              % (pf.get("fence_policy"), pf.get("automatic_failover"), pf.get("automatic_fencing"),
                 pf.get("blocked_wait_event"), pf.get("blocked_canceled"),
                 pf.get("old_primary_timeline"), pf.get("promoted_timeline"), pf.get("timeline_diverged"),
                 pf.get("acked_rows"), pf.get("acked_checksum"), pf.get("promoted_acked_ok"),
                 pf.get("local_only_rows"), pf.get("local_only_absent_on_promoted"),
                 pf.get("copied_sync_names"), pf.get("copied_sync_blocked"), pf.get("copied_sync_cleared"),
                 pf.get("rebuild_basebackup"), pf.get("rebuild_verifybackup"),
                 pf.get("rejoin_async_state"), pf.get("rejoin_sync_state"),
                 pf.get("rejoin_timeline_replaced"), pf.get("rejoin_caught_up"), pf.get("rejoin_checksum"),
                 pf.get("rejoin_sync_rows"), pf.get("rejoin_sync_checksum"),
                 pf.get("second_promotion_timeline"), pf.get("second_acked_rows"),
                 pf.get("second_promoted_acked_ok"), pf.get("second_promoted_checksum"),
                 pf.get("second_post_promote_rows"), pf.get("second_local_only_absent")))
    rotation = report.get("cert_rotation", {})
    if rotation.get("enabled") is True:
        print("- Cert rotation: serial %s->%s, not_after %s->%s, old_connection_preserved=%s old_ca_rejected=%s standbys_reloaded=%s walsender_reconnected=%s credential_rotated=%s old_password_rejected=%s new_password_accepted=%s rows=%s secret_leak=%s."
              % (rotation.get("old_serial"), rotation.get("peer_new_serial"),
                 rotation.get("old_not_after"), rotation.get("peer_new_not_after"),
                 rotation.get("old_connection_preserved"), rotation.get("old_ca_rejected"),
                 rotation.get("standbys_reloaded"), rotation.get("walsender_reconnected"),
                 rotation.get("credential_rotated"), rotation.get("old_password_rejected"),
                 rotation.get("new_password_accepted"), rotation.get("rows_after_rotation"),
                 rotation.get("secret_leak_found")))


def render_sync_rep_tls(report, path):
    load, two_phase, tls, cascade, chain = require_sync_report(report, "sync-rep-tls TLS/SCRAM")
    summary_header("Synchronous replication live drill (--tls-scram path)", path)
    print("- Result: **PASS** (exit_code=0); disposable pgrust primary + two standbys over TLS/SCRAM; `production_supported=false`; not production HA/failover evidence.")
    print("- TLS/SCRAM: enabled=%s mode=%s auth=%s sslmode=%s nonssl_rejected=%s client=%s replica1=%s replica2=%s walsender=%s post_promote=%s."
          % (tls.get("enabled"), tls.get("mode"), tls.get("auth"), tls.get("sslmode"),
             tls.get("nonssl_rejected"), tls.get("client_ssl_version"),
             tls.get("replica1_client_ssl_version"), tls.get("replica2_client_ssl_version"),
             tls.get("walsender_tls_version"), tls.get("post_promote_ssl_version")))
    print("- 2PC: PREPARE waited=%s (%s), COMMIT PREPARED waited=%s (%s), dead-standby PREPARE waited=%s, rows_applied=%s."
          % (two_phase.get("prepare_waited"), two_phase.get("prepare_wait_event"),
             two_phase.get("commit_prepared_waited"), two_phase.get("commit_prepared_wait_event"),
             two_phase.get("dead_standby_waited"), two_phase.get("rows_applied")))
    print("- Bounded high-load: workers=%s x commits=%s total=%s acked=%s elapsed=%sms throughput=%s/s latency_ms min=%s avg=%s p95=%s max=%s (sanity bound %sms, not a production SLA); all_rows primary=%s standby=%s sync_state=%s."
          % (load.get("workers"), load.get("commits_per_worker"), load.get("total_commits"),
             load.get("acked_commits"), load.get("elapsed_ms"), load.get("commits_per_second"),
             load.get("latency_ms_min"), load.get("latency_ms_avg"), load.get("latency_ms_p95"),
             load.get("latency_ms_max"), load.get("avg_latency_threshold_ms"),
             load.get("all_rows_present_primary"), load.get("all_rows_present_standby"),
             load.get("sync_standby_state")))
    if cascade.get("enabled") is True:
        print("- Cascade (primary -> s1 -> s3): rows=%s checksum=%s; cascading walsender priority=%s state=%s; upstream replay paused with remote_apply wait=%s and cascade received WAL=%s; dead cascade commit acked=%s; caught_up=%s; followed_promotion=%s timeline=%s; TLS client=%s walsender=%s."
              % (cascade.get("rows"), cascade.get("checksum"), cascade.get("standby_sync_priority"),
                 cascade.get("standby_sync_state"), cascade.get("remote_apply_wait_event"),
                 cascade.get("cascade_received_while_upstream_replay_paused"),
                 cascade.get("dead_cascade_async_commit_acked"), cascade.get("caught_up"),
                 cascade.get("followed_promotion"), cascade.get("followed_timeline"),
                 cascade.get("client_ssl_version"), cascade.get("walsender_tls_version")))
    if chain.get("enabled") is True:
        print("- Promotion chain: rebuilt_from_promoted=%s timeline=%s->%s; acked_rows=%s checksum=%s; sync_state=%s; copied_sync blocked=%s cleared=%s; post_promote_rows=%s; walsender_ssl=%s post_promote_tls=%s."
              % (chain.get("rebuilt_from_promoted"), chain.get("first_timeline"),
                 chain.get("second_timeline"), chain.get("acked_rows"), chain.get("checksum"),
                 chain.get("sync_standby_state"), chain.get("copied_sync_blocked"),
                 chain.get("copied_sync_cleared"), chain.get("post_promote_rows"),
                 chain.get("walsender_ssl"), chain.get("post_promote_ssl_version")))
    proxy = report.get("partition_proxy", {})
    if proxy.get("enabled") is True:
        print("- Partition proxy: TLS through proxy=%s walsender_ssl=%s freeze_waited=%s acked=%s drop_waited=%s old_primary_writable=%s standby_in_recovery=%s reconnected=%s rows=%s checksum=%s; latency commits=%s delay=%sms min/avg/p50/p95/p99/max=%s/%s/%s/%s/%s/%s ms (disposable, not production SLA)."
              % (proxy.get("tls_through_proxy"), proxy.get("walsender_ssl"),
                 proxy.get("freeze_wait_event"), proxy.get("freeze_acked"),
                 proxy.get("drop_wait_event"), proxy.get("old_primary_writable_while_partitioned"),
                 proxy.get("standby_still_in_recovery"), proxy.get("reconnected"),
                 proxy.get("drop_rows"), proxy.get("acked_checksum"),
                 proxy.get("latency_commits"), proxy.get("delay_ms"),
                 proxy.get("latency_ms_min"), proxy.get("latency_ms_avg"),
                 proxy.get("latency_ms_p50"), proxy.get("latency_ms_p95"),
                 proxy.get("latency_ms_p99"), proxy.get("latency_ms_max")))
    pf = report.get("partition_failover", {})
    if pf.get("enabled") is True:
        print("- Partition failover (experimental split-brain/rejoin characterization): policy=%s automatic_failover=%s automatic_fencing=%s; blocked_wait=%s canceled_without_ack=%s; old TLI%s vs promoted TLI%s diverged=%s; acked_rows=%s checksum=%s preserved=%s; local_only_rows=%s absent_on_promoted=%s; copied_sync_names=%s blocked=%s cleared=%s; rebuild basebackup=%s verify=%s; rejoin async=%s sync=%s timeline_replaced=%s caught_up=%s full_checksum=%s; post-rejoin sync_rows=%s checksum=%s; second_promotion TLI%s acked_rows=%s acked_ok=%s checksum=%s post_rows=%s local_only_absent=%s; rejoin_walsender_ssl=%s rejoin_tls=%s second_promote_tls=%s."
              % (pf.get("fence_policy"), pf.get("automatic_failover"), pf.get("automatic_fencing"),
                 pf.get("blocked_wait_event"), pf.get("blocked_canceled"),
                 pf.get("old_primary_timeline"), pf.get("promoted_timeline"), pf.get("timeline_diverged"),
                 pf.get("acked_rows"), pf.get("acked_checksum"), pf.get("promoted_acked_ok"),
                 pf.get("local_only_rows"), pf.get("local_only_absent_on_promoted"),
                 pf.get("copied_sync_names"), pf.get("copied_sync_blocked"), pf.get("copied_sync_cleared"),
                 pf.get("rebuild_basebackup"), pf.get("rebuild_verifybackup"),
                 pf.get("rejoin_async_state"), pf.get("rejoin_sync_state"),
                 pf.get("rejoin_timeline_replaced"), pf.get("rejoin_caught_up"), pf.get("rejoin_checksum"),
                 pf.get("rejoin_sync_rows"), pf.get("rejoin_sync_checksum"),
                 pf.get("second_promotion_timeline"), pf.get("second_acked_rows"),
                 pf.get("second_promoted_acked_ok"), pf.get("second_promoted_checksum"),
                 pf.get("second_post_promote_rows"), pf.get("second_local_only_absent"),
                 pf.get("rejoin_walsender_ssl"), pf.get("rejoin_catchup_tls_version"),
                 pf.get("second_promote_post_tls_version")))
    rotation = report.get("cert_rotation", {})
    if rotation.get("enabled") is True:
        print("- Cert rotation: serial %s->%s, not_after %s->%s, old_connection_preserved=%s old_ca_rejected=%s standbys_reloaded=%s walsender_reconnected=%s credential_rotated=%s old_password_rejected=%s new_password_accepted=%s rows=%s secret_leak=%s."
              % (rotation.get("old_serial"), rotation.get("peer_new_serial"),
                 rotation.get("old_not_after"), rotation.get("peer_new_not_after"),
                 rotation.get("old_connection_preserved"), rotation.get("old_ca_rejected"),
                 rotation.get("standbys_reloaded"), rotation.get("walsender_reconnected"),
                 rotation.get("credential_rotated"), rotation.get("old_password_rejected"),
                 rotation.get("new_password_accepted"), rotation.get("rows_after_rotation"),
                 rotation.get("secret_leak_found")))


def render_split_brain(report, path):
    check(report.get("drill") == "ha_splitbrain_fencing", "split-brain report has unexpected drill %r" % report.get("drill"))
    check(report.get("status") == "PASS", "HA split-brain status must be PASS, got %r" % report.get("status"))
    check(report.get("exit_code") == 0, "HA split-brain must record exit_code=0, got %r" % report.get("exit_code"))
    check(report.get("experimental_split_brain") is True, "HA split-brain must report experimental_split_brain=true")
    check(report.get("production_supported") is False, "HA split-brain must report production_supported=false")
    split = report.get("split_brain", {})
    check(split.get("old_primary_writable_after_promote") is True, "HA drill should observe the unfenced old primary staying writable")
    check(split.get("automatic_fencing") is False, "HA drill must observe no automatic fencing")
    check(split.get("automatic_split_brain_resolution") is False, "HA drill must observe no automatic split-brain resolution")
    check(split.get("divergence_detected") is True, "HA drill must observe timeline/data divergence")
    check(split.get("timeline_history_present") is True, "HA drill must observe timeline history on the promoted node")
    rpo_rto = report.get("rpo_rto", {})
    check(rpo_rto.get("replication_gap_injected") is True, "HA drill should inject the simulated replication gap")
    summary_header("Experimental HA split-brain/fencing characterization", path)
    print("- Result: **PASS** (exit_code=0); `experimental_split_brain=true`, `production_supported=false`; this is characterization only, not automatic failover/fencing.")
    print("- Observed split-brain: old_primary_writable_after_promote=%s automatic_fencing=%s automatic_split_brain_resolution=%s divergence_detected=%s timeline_history_present=%s."
          % (split.get("old_primary_writable_after_promote"), split.get("automatic_fencing"),
             split.get("automatic_split_brain_resolution"), split.get("divergence_detected"),
             split.get("timeline_history_present")))
    print("- Bounded RPO/RTO under injected gap: rows_lost_observed=%s lag_bytes_at_promote=%s rto_promote_call_ms=%s rto_write_probe_ms=%s."
          % (rpo_rto.get("rows_lost_observed"), rpo_rto.get("lag_bytes_at_promote"),
             rpo_rto.get("rto_promote_call_ms"), rpo_rto.get("rto_write_probe_ms")))


def render_walgen_fault_repair(report, path):
    check(report.get("drill") == "walgen_fault_repair", "WALGEN fault/repair report has unexpected drill %r" % report.get("drill"))
    check(report.get("status") == "PASS", "WALGEN fault/repair status must be PASS, got %r" % report.get("status"))
    check(report.get("production_supported") is False, "WALGEN fault/repair must report production_supported=false")
    check(report.get("experimental") is True, "WALGEN fault/repair must report experimental=true")
    check(report.get("error_return_only") is True, "WALGEN fault/repair must report error_return_only=true")
    check(report.get("pass_stages") == 22, "WALGEN fault/repair must record exactly 22 PASS stages, got %r" % report.get("pass_stages"))
    check(report.get("fault_cases") == ["fsync_tmp-EIO", "fsync_tmp-ENOSPC", "rename-EIO", "fsync_dir-EIO", "open_tmp-EACCES"],
          "WALGEN fault/repair publish fault case list changed or incomplete: %r" % report.get("fault_cases"))
    check(report.get("repair_positives") == ["missing", "corrupt", "stale", "tampered"],
          "WALGEN fault/repair positive case list changed or incomplete: %r" % report.get("repair_positives"))
    check(report.get("repair_negatives") == ["wal-ahead", "wal-behind", "broken-current", "broken-manifest"],
          "WALGEN fault/repair negative case list changed or incomplete: %r" % report.get("repair_negatives"))
    check(report.get("repair_fault_cases") == ["open_tmp-EACCES", "write_tmp-EIO", "fsync_tmp-ENOSPC", "rename-EIO", "fsync_dir-EIO", "stale-tmp"],
          "WALGEN fault/repair repair-fault case list changed or incomplete: %r" % report.get("repair_fault_cases"))
    scope = str(report.get("scope", ""))
    check("error-return" in scope and "not power-loss" in scope,
          "WALGEN fault/repair report lost its error-return/not-power-loss scope marker: %s" % scope)
    summary_header("Experimental WALGEN publish fault-injection + offline repair drill", path)
    print("- Result: **PASS** (pass_stages=22); `production_supported=false`, `error_return_only=true`.")
    print("- Publish fault cases: %s." % ", ".join(report.get("fault_cases", [])))
    print("- Repair positives: %s; negatives: %s; repair write faults/stale tmp: %s."
          % (", ".join(report.get("repair_positives", [])),
             ", ".join(report.get("repair_negatives", [])),
             ", ".join(report.get("repair_fault_cases", []))))
    print("- Scope: %s" % scope)


RENDERERS = {
    "self-pitr-gate": render_self_pitr_gate,
    "self-pitr": render_self_pitr,
    "replication-gate": render_replication_gate,
    "replication-tls": render_replication_tls,
    "sync-rep": render_sync_rep,
    "sync-rep-tls": render_sync_rep_tls,
    "split-brain": render_split_brain,
    "walgen-fault-repair": render_walgen_fault_repair,
}


def usage():
    print("usage: scripts/ci/experimental_report.py <%s> <report.json>" % "|".join(sorted(RENDERERS)), file=sys.stderr)


def main(argv):
    if len(argv) == 2 and argv[1] in ("-h", "--help"):
        print(__doc__.strip())
        return 0
    if len(argv) != 3:
        usage()
        return 2
    kind, path = argv[1], argv[2]
    if kind not in RENDERERS:
        usage()
        return 2
    report = load_report(path)
    RENDERERS[kind](report, path)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
