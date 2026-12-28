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
  ha-quorum          experimental single-host quorum+fencing coordinator
                     characterization (disposable witness simulation)
  ha-auto-failover   experimental single-host automatic failover state machine
                     characterization (localhost witnesses + local process-stop
                     fencing only; not production HA/STONITH/consensus)
  walgen-fault-repair experimental WALGEN publish fault-injection + offline
                     repair drill (error-return fault injection only)
  netns-partition    experimental real kernel network-namespace/netem/iptables
                     network-partition drill for sync replication
  ha-multicontainer  experimental single-Docker-host multi-container HA +
                     quorum + local Docker-daemon container-stop fencing
                     automatic failover drill (not multi-host/STONITH/
                     production consensus or HA)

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


def _is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _validate_fence_evidence(fence, label, external, timeout_cfg=None):
    """Validate optional W206/W220 external fencing evidence fields."""
    excerpt = fence.get("output_excerpt")
    check(isinstance(excerpt, str) and len(excerpt.encode("utf-8")) <= 1280,
          "%s output_excerpt must be bounded string: %r" % (label, excerpt))
    durations = fence.get("durations_ms")
    check(_is_int(durations) and durations >= 0,
          "%s durations_ms invalid: %r" % (label, durations))
    if external:
        check(fence.get("command_configured") is True,
              "%s external fence must record command_configured=true" % label)
        check(fence.get("result") == "confirmed" and fence.get("timed_out") is False,
              "%s external fence must record result=confirmed timed_out=false: %r"
              % (label, fence))
        check(fence.get("exit_code") == "0",
              "%s external fence exit_code must be 0, got %r" % (label, fence.get("exit_code")))
        check(fence.get("evidence_captured") is True,
              "%s external fence must record evidence_captured=true" % label)
        to_val = fence.get("timeout_seconds")
        check(_is_int(to_val) and 1 <= to_val <= 120,
              "%s external fence timeout_seconds invalid: %r" % (label, to_val))
        if timeout_cfg is not None:
            check(to_val == timeout_cfg,
                  "%s external fence timeout_seconds must match config: %r != %r"
                  % (label, to_val, timeout_cfg))
    else:
        if "timeout_seconds" in fence:
            to_val = fence.get("timeout_seconds")
            check(_is_int(to_val) and 1 <= to_val <= 120,
                  "%s fence timeout_seconds invalid: %r" % (label, to_val))
            if timeout_cfg is not None:
                check(to_val == timeout_cfg,
                      "%s fence timeout_seconds must match config: %r != %r"
                      % (label, to_val, timeout_cfg))
        if "result" in fence:
            check(fence.get("result") == "confirmed",
                  "%s fence result must be confirmed: %r" % (label, fence.get("result")))
        if "timed_out" in fence:
            check(fence.get("timed_out") is False,
                  "%s fence timed_out must be false: %r" % (label, fence.get("timed_out")))
        if "command_configured" in fence:
            check(fence.get("command_configured") is False,
                  "%s default fence command_configured must be false" % label)
        if "evidence_captured" in fence:
            check(isinstance(fence.get("evidence_captured"), bool),
                  "%s fence evidence_captured must be bool" % label)
        if "exit_code" in fence:
            check(fence.get("exit_code") == "0",
                  "%s default fence exit_code must be 0, got %r"
                  % (label, fence.get("exit_code")))


def _validate_rto_rpo_extended(report, label):
    rto = report.get("rto_rpo")
    check(isinstance(rto, dict), "%s rto_rpo block must be an object" % label)
    scope = str(rto.get("scope", "")).lower()
    check("single-host" in scope and "not production" in scope,
          "%s rto_rpo scope must be single-host/not-production: %r"
          % (label, rto.get("scope")))
    for key in ("failure_injected_at_ms", "failure_detected_at_ms",
                "fence_started_at_ms", "fence_completed_at_ms",
                "promotion_started_at_ms", "promotion_completed_at_ms",
                "client_success_at_ms", "rto_ms", "failover_rto_ms"):
        val = rto.get(key)
        check(_is_int(val) and val > 0,
              "%s rto_rpo.%s must be a positive integer, got %r" % (label, key, val))
    check(rto.get("failure_injected_at_ms") <= rto.get("failure_detected_at_ms")
          <= rto.get("fence_started_at_ms") <= rto.get("fence_completed_at_ms")
          <= rto.get("promotion_started_at_ms") <= rto.get("promotion_completed_at_ms")
          <= rto.get("client_success_at_ms"),
          "%s rto_rpo timestamps out of order: %r" % (label, rto))
    definition = str(rto.get("rto_definition", "")).lower()
    check("failure_detected" in definition and "client" in definition,
          "%s rto_ms must document failure_detected->client definition: %r"
          % (label, rto.get("rto_definition")))
    check(rto.get("rto_ms") ==
          rto.get("client_success_at_ms") - rto.get("failure_detected_at_ms"),
          "%s rto_ms must equal client_success_at_ms - failure_detected_at_ms" % label)
    check(rto.get("failover_rto_ms") ==
          rto.get("promotion_completed_at_ms") - rto.get("failure_injected_at_ms"),
          "%s failover_rto_ms must equal promotion_completed - failure_injected" % label)
    rpo = rto.get("rpo")
    check(isinstance(rpo, dict),
          "%s rto_rpo.rpo must be an object when rto_ms is present" % label)
    for key in ("acked_rows_committed", "local_only_rows_excluded",
                "unacked_rows_committed", "rpo_rows_lost"):
        val = rpo.get(key)
        check(_is_int(val) and val >= 0,
              "%s rto_rpo.rpo.%s must be non-negative int, got %r" % (label, key, val))
    check(rpo.get("acked_rows_lost") == 0 and rpo.get("rpo_rows_lost") == 0
          and rpo.get("unacked_rows_committed") == 0
          and rpo.get("acked_rows_preserved") is True
          and rpo.get("local_only_rows_excluded_on_promoted") is True
          and rpo.get("acked_rows_committed") == rto.get("acked_rows_committed")
          and rpo.get("local_only_rows_excluded") == rto.get("local_only_rows_committed")
          and rpo.get("rpo_rows_lost") == rto.get("rpo_rows_lost"),
          "%s rto_rpo.rpo inconsistent: %r vs %r" % (label, rpo, rto))
    for key in ("acked_rows_committed", "local_only_rows_committed",
                "unacked_rows_committed", "rpo_rows_lost"):
        check(_is_int(rto.get(key)) and rto.get(key) >= 0,
              "%s rto_rpo.%s must be non-negative int, got %r"
              % (label, key, rto.get(key)))
    check(rto.get("acked_rpo_rows_lost") == 0
          and rto.get("acked_rows_preserved") is True
          and rto.get("local_only_rows_excluded_on_promoted") is True,
          "%s must record acked RPO=0/lost=0 + local-only excluded: %r" % (label, rto))
    fd = report.get("failure_detection", {})
    if isinstance(fd, dict):
        fdp = fd.get("positive")
        if isinstance(fdp, dict) and "failure_injected_at_ms" in fdp:
            check(fdp.get("failure_injected_at_ms") == rto.get("failure_injected_at_ms")
                  and fdp.get("detected_at_ms") == rto.get("failure_detected_at_ms"),
                  "%s failure_detection positive timestamps must match rto_rpo" % label)


def _validate_sla_block(report, label):
    sla = report.get("sla")
    check(isinstance(sla, dict), "%s sla block must be an object" % label)
    sla_scope = str(sla.get("scope", "")).lower()
    check("not production" in sla_scope and "report-only" in sla_scope,
          "%s sla.scope must be lab/report-only/not-production: %r"
          % (label, sla.get("scope")))
    rto = report.get("rto_rpo")
    check(isinstance(rto, dict), "%s sla requires rto_rpo block" % label)
    rto_lim = sla.get("rto_ms_limit")
    rpo_lim = sla.get("rpo_rows_limit")
    if rto_lim is not None:
        check(_is_int(rto_lim) and 1 <= rto_lim <= 600000,
              "%s sla.rto_ms_limit invalid: %r" % (label, rto_lim))
    if rpo_lim is not None:
        check(_is_int(rpo_lim) and 0 <= rpo_lim <= 1000000,
              "%s sla.rpo_rows_limit invalid: %r" % (label, rpo_lim))
    check(rto_lim is not None or rpo_lim is not None
          or (sla.get("rto_check") == "NOT_CONFIGURED"
              and sla.get("rpo_check") == "NOT_CONFIGURED"),
          "%s sla must configure a threshold or record NOT_CONFIGURED checks" % label)
    check(sla.get("observed_rto_ms") == rto.get("rto_ms"),
          "%s sla.observed_rto_ms must match rto_rpo.rto_ms" % label)
    check(sla.get("observed_rpo_rows") == rto.get("rpo_rows_lost"),
          "%s sla.observed_rpo_rows must match rto_rpo.rpo_rows_lost" % label)
    if rto_lim is None:
        check(sla.get("rto_check") == "NOT_CONFIGURED",
              "%s sla.rto_check must be NOT_CONFIGURED without limit" % label)
    else:
        expected_rto = ("PASS" if sla.get("observed_rto_ms") <= rto_lim else "FAIL")
        check(sla.get("rto_check") == expected_rto,
              "%s sla.rto_check %r != %r" % (label, sla.get("rto_check"), expected_rto))
    if rpo_lim is None:
        check(sla.get("rpo_check") == "NOT_CONFIGURED",
              "%s sla.rpo_check must be NOT_CONFIGURED without limit" % label)
    else:
        expected_rpo = ("PASS" if sla.get("observed_rpo_rows") <= rpo_lim else "FAIL")
        check(sla.get("rpo_check") == expected_rpo,
              "%s sla.rpo_check %r != %r" % (label, sla.get("rpo_check"), expected_rpo))
    configured = rto_lim is not None or rpo_lim is not None
    expected_overall = ("NOT_CONFIGURED" if not configured else
                        ("FAIL" if "FAIL" in (sla.get("rto_check"), sla.get("rpo_check"))
                         else "PASS"))
    check(sla.get("overall") == expected_overall,
          "%s sla.overall %r != %r" % (label, sla.get("overall"), expected_overall))
    enforce_val = sla.get("enforce")
    report_only_val = sla.get("report_only")
    check(isinstance(enforce_val, bool) and isinstance(report_only_val, bool)
          and report_only_val is (not enforce_val),
          "%s sla.enforce/report_only invalid: %r/%r"
          % (label, enforce_val, report_only_val))
    check(not (enforce_val and sla.get("overall") == "FAIL"),
          "%s enforced failing SLA must not produce PASS report" % label)


def render_ha_quorum(report, path):
    # Fail-closed validation of the W163 experimental quorum+fencing
    # coordinator drill. This is a single-host disposable safety-property
    # simulation, never production HA/consensus/fencing evidence.
    check(report.get("drill") == "ha_quorum_fencing",
          "HA quorum report has unexpected drill %r" % report.get("drill"))
    check(report.get("status") == "PASS",
          "HA quorum status must be PASS, got %r" % report.get("status"))
    check(report.get("exit_code") == 0,
          "HA quorum must record exit_code=0, got %r" % report.get("exit_code"))
    check(report.get("experimental_ha_quorum") is True,
          "HA quorum must report experimental_ha_quorum=true")
    check(report.get("production_supported") is False,
          "HA quorum must report production_supported=false")
    check(report.get("automatic_failover") is False,
          "HA quorum must not claim automatic failover")
    check(report.get("automatic_fencing") is False,
          "HA quorum must not claim automatic fencing")
    check(report.get("consensus_simulation") is True,
          "HA quorum must report consensus_simulation=true")
    topology = str(report.get("topology", "")).lower()
    check("simulation" in topology and "consensus" in topology
          and "not byzantine/network-partition consensus" in topology
          and "no stonith" in topology and "single-host" in topology,
          "HA quorum report lost its single-host simulation/not-consensus/not-STONITH scope marker: %r"
          % report.get("topology"))
    gate = report.get("gate", {})
    check(isinstance(gate, dict), "HA quorum gate block must be an object")
    check(gate.get("flag") == "--experimental-ha-quorum",
          "HA quorum gate flag must be --experimental-ha-quorum, got %r" % gate.get("flag"))
    check(gate.get("default_exit_code") == 3,
          "HA quorum gate must record default_exit_code=3, got %r" % gate.get("default_exit_code"))
    check(gate.get("live_flag_enabled") is True,
          "HA quorum gate must report live_flag_enabled=true")
    check(gate.get("manual_gated_promotion") is True,
          "HA quorum gate must report manual_gated_promotion=true")
    fence_provider = report.get("fencing_provider", "manual_sigstop")
    check(fence_provider in ("manual_sigstop", "external_command"),
          "HA quorum fencing_provider must be manual_sigstop or external_command, got %r"
          % fence_provider)
    expected_fence_scope = ("operator_supplied_external_command"
                            if fence_provider == "external_command"
                            else "local_process_tree")
    if "fencing_kind" in report:
        check(report.get("fencing_kind") == fence_provider,
              "HA quorum fencing_kind must be %r for provider %r, got %r"
              % (fence_provider, fence_provider, report.get("fencing_kind")))
    if "fencing_scope" in report:
        check(report.get("fencing_scope") == expected_fence_scope,
              "HA quorum fencing_scope must be %r for provider %r, got %r"
              % (expected_fence_scope, fence_provider, report.get("fencing_scope")))
    elif fence_provider == "external_command":
        fail("HA quorum external_command report must record fencing_scope")
    if "fencing_command_configured" in report:
        cmd_cfg = report.get("fencing_command_configured")
        check(isinstance(cmd_cfg, bool),
              "HA quorum fencing_command_configured must be bool, got %r" % cmd_cfg)
        check(cmd_cfg is (fence_provider == "external_command"),
              "HA quorum fencing_command_configured=%r inconsistent with provider %r"
              % (cmd_cfg, fence_provider))
    elif fence_provider == "external_command":
        fail("HA quorum external_command report must record fencing_command_configured")
    cfg = report.get("config")
    if cfg is not None:
        check(isinstance(cfg, dict), "HA quorum config block must be an object")
        if "timeout_seconds" in cfg:
            val = cfg.get("timeout_seconds")
            check(_is_int(val) and 1 <= val <= 600,
                  "HA quorum config.timeout_seconds invalid: %r" % val)
        if "fencing_timeout_seconds" in cfg:
            val = cfg.get("fencing_timeout_seconds")
            check(_is_int(val) and 1 <= val <= 120,
                  "HA quorum config.fencing_timeout_seconds invalid: %r" % val)
        if "bounded" in cfg:
            check(cfg.get("bounded") is True, "HA quorum config must record bounded=true")
        if "rto_scope" in cfg:
            scope_s = str(cfg.get("rto_scope", "")).lower()
            check("single-host" in scope_s and "not production" in scope_s,
                  "HA quorum config.rto_scope lost single-host/not-production marker: %r"
                  % cfg.get("rto_scope"))
        if fence_provider == "external_command" and "fencing_timeout_seconds" not in cfg:
            fail("HA quorum external_command report must record config.fencing_timeout_seconds")
    elif fence_provider == "external_command":
        fail("HA quorum external_command report must record config.fencing_timeout_seconds")
    quorum = report.get("quorum", {})
    check(isinstance(quorum, dict), "HA quorum quorum block must be an object")
    check(quorum.get("voters") == 3 and quorum.get("majority") == 2,
          "HA quorum must model 3 voters with majority 2, got voters=%r majority=%r"
          % (quorum.get("voters"), quorum.get("majority")))
    check(quorum.get("model") == "single-host-localhost-tcp-witness-simulation",
          "HA quorum model marker changed: %r" % quorum.get("model"))
    check(quorum.get("normal_available_voters") == 3,
          "HA quorum normal scenario must have 3 available voters, got %r"
          % quorum.get("normal_available_voters"))
    initial = quorum.get("initial_lease", {})
    check(initial.get("epoch") == 1 and initial.get("candidate") == "primary",
          "HA quorum initial lease must be epoch 1 for primary")
    check(initial.get("majority") is True and initial.get("granted") is True
          and (initial.get("grants") or 0) >= 2,
          "HA quorum initial lease must be granted by majority, got %r" % initial)
    check(initial.get("votes_required") == 2,
          "HA quorum initial lease votes_required must be 2")
    renewal = quorum.get("primary_renewal_minority", {})
    check(renewal.get("majority") is False and renewal.get("granted") is False,
          "HA quorum primary minority renewal must be refused")
    check((renewal.get("grants") or 0) < 2,
          "HA quorum primary minority renewal must have <2 grants, got %r" % renewal.get("grants"))
    check(renewal.get("refusal_code") == "NO_MAJORITY" and bool(renewal.get("refusal_reason")),
          "HA quorum primary minority renewal must record NO_MAJORITY reason")
    minority = quorum.get("minority_promotion", {})
    check(minority.get("epoch") == 2 and minority.get("candidate") == "standby",
          "HA quorum minority promotion must request epoch 2 for standby")
    check(minority.get("majority") is False and minority.get("granted") is False,
          "HA quorum minority promotion must be refused")
    check(minority.get("grants") == 1,
          "HA quorum minority promotion must record exactly 1/3 grant, got %r" % minority.get("grants"))
    check(minority.get("refusal_code") == "NO_MAJORITY" and bool(minority.get("refusal_reason")),
          "HA quorum minority promotion must record NO_MAJORITY reason")
    stale = quorum.get("stale_epoch_promotion", {})
    check(stale.get("epoch") == 1 and stale.get("candidate") == "standby",
          "HA quorum stale promotion must request epoch 1 for standby")
    check(stale.get("majority") is False and stale.get("granted") is False,
          "HA quorum stale epoch promotion must be refused")
    check(stale.get("grants") == 0,
          "HA quorum stale epoch promotion must record 0/3 grants, got %r" % stale.get("grants"))
    check(stale.get("refusal_code") == "STALE_EPOCH" and bool(stale.get("refusal_reason")),
          "HA quorum stale epoch promotion must record STALE_EPOCH reason")
    majority = quorum.get("majority_promotion", {})
    check(majority.get("epoch") == 2 and majority.get("candidate") == "standby",
          "HA quorum majority promotion must request epoch 2 for standby")
    check(majority.get("majority") is True and majority.get("granted") is True
          and (majority.get("grants") or 0) >= 2,
          "HA quorum majority promotion must be granted by majority, got %r" % majority)
    check(majority.get("votes_required") == 2,
          "HA quorum majority promotion votes_required must be 2")
    lease = report.get("lease_epochs", {})
    check(isinstance(lease, dict), "HA quorum lease_epochs must be an object")
    check(lease.get("initial") == 1 and lease.get("new") == 2,
          "HA quorum lease epochs must be 1 -> 2, got %r -> %r"
          % (lease.get("initial"), lease.get("new")))
    check(lease.get("monotonic") is True,
          "HA quorum lease_epochs.monotonic must be true")
    check(lease.get("primary_renewal_without_quorum") is True,
          "HA quorum must characterize primary renewal loss without quorum")
    check(lease.get("stale_epoch_rejected") is True,
          "HA quorum must record stale epoch rejection")
    votes = report.get("quorum_votes", [])
    check(isinstance(votes, list) and len(votes) >= 12,
          "HA quorum quorum_votes must be a list with vote records, got %r" % type(votes).__name__)
    by_scenario = {}
    for vote in votes:
        check(isinstance(vote, dict), "HA quorum vote entry must be an object")
        for field in ("scenario", "epoch", "candidate", "witness", "port", "decision", "code", "response"):
            check(field in vote, "HA quorum vote entry missing %s: %r" % (field, vote))
        check(vote.get("decision") in ("GRANTED", "REFUSED", "UNAVAILABLE"),
              "HA quorum vote decision invalid: %r" % vote.get("decision"))
        by_scenario.setdefault(vote.get("scenario"), []).append(vote)
    for scenario in ("initial_lease", "primary_renewal_minority", "minority_promotion",
                     "stale_epoch_promotion", "majority_promotion"):
        entries = by_scenario.get(scenario, [])
        check(len(entries) == 3,
              "HA quorum scenario %s must record 3 witness votes, got %d" % (scenario, len(entries)))
    initial_votes = by_scenario.get("initial_lease", [])
    check(all(v.get("decision") == "GRANTED" for v in initial_votes),
          "HA quorum initial lease votes must all be GRANTED")
    check(all(v.get("epoch") == 1 for v in initial_votes),
          "HA quorum initial lease votes must be epoch 1")
    minority_votes = by_scenario.get("minority_promotion", [])
    check(sum(1 for v in minority_votes if v.get("decision") == "GRANTED") == 1,
          "HA quorum minority promotion must record exactly 1 GRANTED vote")
    check(sum(1 for v in minority_votes if v.get("decision") == "UNAVAILABLE") == 2,
          "HA quorum minority promotion must record 2 UNAVAILABLE witnesses")
    stale_votes = by_scenario.get("stale_epoch_promotion", [])
    check(len(stale_votes) == 3 and all(v.get("decision") == "REFUSED" for v in stale_votes),
          "HA quorum stale epoch votes must all be REFUSED")
    check(all(v.get("code") == "STALE_EPOCH" for v in stale_votes),
          "HA quorum stale epoch votes must record code=STALE_EPOCH")
    majority_votes = by_scenario.get("majority_promotion", [])
    check(sum(1 for v in majority_votes if v.get("decision") == "GRANTED") >= 2,
          "HA quorum majority promotion must record at least 2 GRANTED votes")
    renewal_votes = by_scenario.get("primary_renewal_minority", [])
    check(sum(1 for v in renewal_votes if v.get("decision") == "GRANTED") == 1,
          "HA quorum primary minority renewal must record exactly 1 GRANTED vote")
    mr = report.get("minority_refusal", {})
    check(mr.get("attempted") is True and mr.get("refused") is True,
          "HA quorum minority_refusal must record attempted+refused")
    check(mr.get("grants") == 1 and mr.get("votes_required") == 2,
          "HA quorum minority_refusal grants/required mismatch: %r" % mr)
    check(mr.get("refusal_code") == "NO_MAJORITY" and bool(mr.get("refusal_reason")),
          "HA quorum minority_refusal must record NO_MAJORITY reason")
    check(mr.get("promotion_not_attempted") is True and mr.get("timeline_unchanged") is True
          and mr.get("standby_in_recovery") is True,
          "HA quorum minority refusal must prove promotion was gated and timeline unchanged")
    sr = report.get("stale_epoch_rejection", {})
    check(sr.get("attempted") is True and sr.get("refused") is True,
          "HA quorum stale_epoch_rejection must record attempted+refused")
    check(sr.get("grants") == 0 and sr.get("votes_required") == 2,
          "HA quorum stale_epoch_rejection grants/required mismatch: %r" % sr)
    check(sr.get("refusal_code") == "STALE_EPOCH" and bool(sr.get("refusal_reason")),
          "HA quorum stale_epoch_rejection must record STALE_EPOCH reason")
    check(sr.get("promotion_not_attempted") is True and sr.get("timeline_unchanged") is True
          and sr.get("standby_in_recovery") is True,
          "HA quorum stale epoch refusal must prove promotion was gated and timeline unchanged")
    fence = report.get("fence", {})
    check(isinstance(fence, dict), "HA quorum fence block must be an object")
    check(fence.get("performed") is True, "HA quorum fence must be performed")
    if fence_provider == "external_command":
        check(fence.get("kind") == "external_command"
              and fence.get("provider") == "external_command",
              "HA quorum external fence kind/provider must be external_command: %r" % fence)
        check(fence.get("scope") == "operator_supplied_external_command",
              "HA quorum external fence scope must be operator_supplied_external_command: %r"
              % fence.get("scope"))
        check(fence.get("policy") == "external-command",
              "HA quorum external fence policy must be external-command, got %r"
              % fence.get("policy"))
        action = str(fence.get("action", ""))
        check("external" in action.lower() and "redacted" in action.lower()
              and "PGRUST_FENCE_NODE" in action and "PGRUST_FENCE_TARGET" in action,
              "HA quorum external fence action must document redacted env contract: %r"
              % action)
        check(fence.get("result") == "confirmed" and fence.get("timed_out") is False
              and fence.get("exit_code") == "0",
              "HA quorum external fence must record result=confirmed/timed_out=false/exit=0: %r"
              % fence)
        check(fence.get("evidence_captured") is True,
              "HA quorum external fence must record evidence_captured=true")
        to_val = fence.get("timeout_seconds")
        check(_is_int(to_val) and 1 <= to_val <= 120,
              "HA quorum external fence timeout_seconds invalid: %r" % to_val)
        if isinstance(cfg, dict) and "fencing_timeout_seconds" in cfg:
            check(to_val == cfg.get("fencing_timeout_seconds"),
                  "HA quorum external fence timeout_seconds must match config: %r"
                  % to_val)
        if isinstance(cfg, dict):
            _validate_fence_evidence(fence, "HA quorum", True,
                                     cfg.get("fencing_timeout_seconds"))
    else:
        check(fence.get("action") == "SIGSTOP process tree",
              "HA quorum fence action must be manual SIGSTOP process tree, got %r"
              % fence.get("action"))
        check(fence.get("policy") == "manual-sigstop",
              "HA quorum fence policy must be manual-sigstop, got %r" % fence.get("policy"))
        if any(k in fence for k in ("kind", "provider", "scope", "command_configured",
                                    "timeout_seconds", "result", "timed_out",
                                    "evidence_captured", "durations_ms",
                                    "output_excerpt", "exit_code")):
            if "kind" in fence:
                check(fence.get("kind") == "manual_sigstop",
                      "HA quorum default fence kind must be manual_sigstop: %r"
                      % fence.get("kind"))
            if "provider" in fence:
                check(fence.get("provider") == "manual_sigstop",
                      "HA quorum default fence provider must be manual_sigstop: %r"
                      % fence.get("provider"))
            if "scope" in fence:
                check(fence.get("scope") == "local_process_tree",
                      "HA quorum default fence scope must be local_process_tree: %r"
                      % fence.get("scope"))
            if "command_configured" in fence:
                check(fence.get("command_configured") is False,
                      "HA quorum default fence command_configured must be false")
            if "result" in fence:
                check(fence.get("result") == "confirmed",
                      "HA quorum default fence result must be confirmed: %r"
                      % fence.get("result"))
            if "timed_out" in fence:
                check(fence.get("timed_out") is False,
                      "HA quorum default fence timed_out must be false")
            if "evidence_captured" in fence:
                check(isinstance(fence.get("evidence_captured"), bool),
                      "HA quorum default fence evidence_captured must be bool")
            if "output_excerpt" in fence:
                excerpt = fence.get("output_excerpt")
                check(isinstance(excerpt, str) and len(excerpt.encode("utf-8")) <= 1280,
                      "HA quorum default fence output_excerpt must be bounded string")
            if "durations_ms" in fence:
                check(_is_int(fence.get("durations_ms")) and fence.get("durations_ms") >= 0,
                      "HA quorum default fence durations_ms invalid")
            if "timeout_seconds" in fence:
                to_val = fence.get("timeout_seconds")
                check(_is_int(to_val) and 1 <= to_val <= 120,
                      "HA quorum default fence timeout_seconds invalid: %r" % to_val)
                if isinstance(cfg, dict) and "fencing_timeout_seconds" in cfg:
                    check(to_val == cfg.get("fencing_timeout_seconds"),
                          "HA quorum default fence timeout_seconds must match config")
            if "exit_code" in fence:
                check(fence.get("exit_code") == "0",
                      "HA quorum default fence exit_code must be 0: %r"
                      % fence.get("exit_code"))
    check(fence.get("before_promotion") is True
          and fence.get("old_primary_stopped_before_promotion") is True,
          "HA quorum fence must happen before promotion")
    if "fence_confirmed_before_promotion" in fence:
        check(fence.get("fence_confirmed_before_promotion") is True,
              "HA quorum fence_confirmed_before_promotion must be true")
    check(fence.get("old_primary_stopped_after_fence") is True,
          "HA quorum must record old primary stopped after fence")
    check(bool(fence.get("post_fence_write_probe")),
          "HA quorum must record post-fence write probe result")
    check(fence.get("old_primary_accepted_write_after_fence") is False,
          "HA quorum fenced old primary must not accept writes after fence")
    check(bool(fence.get("post_promotion_write_probe")),
          "HA quorum must record post-promotion old-primary write probe result")
    check(fence.get("old_primary_accepted_write_after_promotion") is False,
          "HA quorum fenced old primary must not accept writes after promotion")
    promo = report.get("promotion", {})
    check(isinstance(promo, dict), "HA quorum promotion block must be an object")
    check(promo.get("allowed") is True and promo.get("performed") is True,
          "HA quorum promotion must record allowed+performed")
    allowed_reason = str(promo.get("allowed_reason", "")).lower()
    check("majority" in allowed_reason and "fenc" in allowed_reason,
          "HA quorum promotion.allowed_reason must cite quorum majority and fencing: %r"
          % promo.get("allowed_reason"))
    check(promo.get("pg_promote_result") == "t",
          "HA quorum pg_promote_result must be t, got %r" % promo.get("pg_promote_result"))
    check(promo.get("fence_before_promote") is True,
          "HA quorum promotion must record fence_before_promote=true")
    check(promo.get("quorum_majority") is True and promo.get("quorum_epoch") == 2,
          "HA quorum promotion must record epoch 2 majority grant")
    check(promo.get("refused_minority") is True
          and promo.get("refused_minority_reason") == "NO_MAJORITY",
          "HA quorum promotion must record minority NO_MAJORITY refusal")
    check(promo.get("refused_stale_epoch") is True
          and promo.get("refused_stale_epoch_reason") == "STALE_EPOCH",
          "HA quorum promotion must record stale epoch STALE_EPOCH refusal")
    check(promo.get("refused_attempt_created_timeline") is False,
          "HA quorum refused/stale promotion attempts must not create a timeline")
    check(promo.get("copied_sync_names") == "s1" and promo.get("copied_sync_names_cleared") is True,
          "HA quorum promoted node must inherit and clear copied synchronous_standby_names")
    check(bool(promo.get("post_promote_rows")),
          "HA quorum must record post-promotion rows")
    if "refused_fence_unconfirmed" in promo:
        check(promo.get("refused_fence_unconfirmed") is True
              and promo.get("refused_fence_unconfirmed_reason") == "FENCE_UNCONFIRMED",
              "HA quorum promotion must record fence-unconfirmed refusal: %r" % promo)
    if "negative_fence_failure" in report:
        nf = report.get("negative_fence_failure")
        check(isinstance(nf, dict), "HA quorum negative_fence_failure must be an object")
        if not isinstance(nf, dict):
            nf = {}
        check(nf.get("injected") is True and bool(nf.get("scenario")),
              "HA quorum negative_fence_failure must record injected scenario")
        signal_s = str(nf.get("failure_signal", "")).lower()
        check("fence" in signal_s and "confirmation" in signal_s,
              "HA quorum negative_fence_failure signal invalid: %r"
              % nf.get("failure_signal"))
        check(nf.get("quorum_granted") is True and nf.get("quorum_epoch") == 2
              and (nf.get("quorum_grants") or 0) >= 2,
              "HA quorum negative_fence_failure must record majority epoch 2 quorum")
        check(nf.get("fence_provider", "manual_sigstop") == fence_provider,
              "HA quorum negative_fence_failure fence_provider mismatch: %r"
              % nf.get("fence_provider"))
        check(nf.get("fence_attempted") is True and nf.get("fence_confirmed") is False
              and bool(nf.get("fence_error")),
              "HA quorum negative_fence_failure must record attempted+unconfirmed+error")
        if fence_provider == "external_command":
            action = str(nf.get("fence_action", ""))
            check("external" in action.lower() and "redacted" in action.lower(),
                  "HA quorum external negative fence_action must note redacted command: %r"
                  % action)
            check(nf.get("fence_command_configured") is True,
                  "HA quorum external negative fence must record command_configured=true")
            exit_s = str(nf.get("fence_exit_code", ""))
            check(exit_s.isdigit() and int(exit_s) != 0,
                  "HA quorum external negative fence exit_code must be nonzero: %r" % exit_s)
            if exit_s == "124":
                check(nf.get("fence_timed_out") is True
                      and nf.get("fence_result") == "unconfirmed_timeout",
                      "HA quorum external negative timeout fields inconsistent: %r" % nf)
            else:
                check(nf.get("fence_timed_out") is False
                      and nf.get("fence_result") == "unconfirmed_exit_rc_%s" % exit_s,
                      "HA quorum external negative exit-rc fields inconsistent: %r" % nf)
            check(nf.get("fence_evidence_captured") is True,
                  "HA quorum external negative fence must capture evidence")
            excerpt = nf.get("fence_output_excerpt")
            check(isinstance(excerpt, str) and len(excerpt.encode("utf-8")) <= 1280,
                  "HA quorum external negative fence output_excerpt invalid: %r" % excerpt)
            to_val = nf.get("fence_timeout_seconds")
            check(_is_int(to_val) and 1 <= to_val <= 120,
                  "HA quorum external negative fence timeout_seconds invalid: %r" % to_val)
        else:
            check("simulated" in str(nf.get("fence_action", "")).lower(),
                  "HA quorum negative_fence_failure must record simulated fence refusal: %r"
                  % nf.get("fence_action"))
            if "fence_result" in nf:
                check(str(nf.get("fence_result")).startswith("unconfirmed"),
                      "HA quorum negative fence_result must be unconfirmed*: %r"
                      % nf.get("fence_result"))
            if "fence_provider" in nf:
                check(nf.get("fence_provider") == "manual_sigstop",
                      "HA quorum default negative fence_provider must be manual_sigstop")
            if "fence_command_configured" in nf:
                check(nf.get("fence_command_configured") is False,
                      "HA quorum default negative fence_command_configured must be false")
            if "fence_timeout_seconds" in nf:
                val = nf.get("fence_timeout_seconds")
                check(_is_int(val) and 1 <= val <= 120,
                      "HA quorum default negative fence_timeout_seconds invalid: %r" % val)
            if "fence_exit_code" in nf:
                exit_s = str(nf.get("fence_exit_code", ""))
                check(exit_s.isdigit() and int(exit_s) != 0,
                      "HA quorum default negative fence_exit_code must be nonzero: %r" % exit_s)
            if "fence_timed_out" in nf:
                check(nf.get("fence_timed_out") is False,
                      "HA quorum default negative fence_timed_out must be false")
            if "fence_evidence_captured" in nf:
                check(nf.get("fence_evidence_captured") is False,
                      "HA quorum default negative fence_evidence_captured must be false")
            if "fence_output_excerpt" in nf:
                excerpt = nf.get("fence_output_excerpt")
                check(isinstance(excerpt, str) and len(excerpt.encode("utf-8")) <= 1280,
                      "HA quorum default negative fence_output_excerpt invalid")
        check(nf.get("refused") is True and nf.get("refusal_code") == "FENCE_UNCONFIRMED"
              and "FENCE_UNCONFIRMED" in str(nf.get("refusal_reason", ""))
              and bool(nf.get("refusal_reason")),
              "HA quorum negative_fence_failure must refuse FENCE_UNCONFIRMED")
        check(nf.get("promotion_attempted") is False
              and nf.get("promotion_not_attempted") is True
              and nf.get("promotion_performed") is False
              and nf.get("standby_in_recovery") is True
              and nf.get("timeline_unchanged") is True
              and nf.get("old_primary_alive") is True
              and nf.get("no_dual_writable") is True,
              "HA quorum fence-unconfirmed refusal must not promote and keep old primary alive: %r"
              % nf)
        check(promo.get("refused_fence_unconfirmed") is True,
              "HA quorum negative_fence_failure requires promotion.refused_fence_unconfirmed=true")
    if "failure_detection" in report:
        fd = report.get("failure_detection")
        check(isinstance(fd, dict), "HA quorum failure_detection must be an object")
        model_s = str(fd.get("model", "")).lower()
        check("bounded" in model_s and "disposable" in model_s,
              "HA quorum failure_detection.model must be bounded/disposable: %r"
              % fd.get("model"))
        probes = fd.get("probes")
        check(isinstance(probes, list) and bool(probes),
              "HA quorum failure_detection.probes must be non-empty list")
        fdp = fd.get("positive")
        check(isinstance(fdp, dict) and fdp.get("detected") is True,
              "HA quorum failure_detection.positive must record detected=true")
        for key in ("failure_injected_at_ms", "detected_at_ms"):
            val = fdp.get(key)
            check(_is_int(val) and val > 0,
                  "HA quorum failure_detection.positive.%s invalid: %r" % (key, val))
        check(fdp.get("detected_at_ms") >= fdp.get("failure_injected_at_ms"),
              "HA quorum failure detection must follow injection")
    if "rto_rpo" in report:
        _validate_rto_rpo_extended(report, "HA quorum")
    if "sla" in report:
        _validate_sla_block(report, "HA quorum")
    check(report.get("old_timeline") == 1 and report.get("new_timeline") == 2
          and report.get("timeline_bumped") is True,
          "HA quorum timeline must bump 1 -> 2, got old=%r new=%r"
          % (report.get("old_timeline"), report.get("new_timeline")))
    check(report.get("acked_rows") == "900,901",
          "HA quorum acked_rows must be 900,901, got %r" % report.get("acked_rows"))
    check(bool(report.get("acked_checksum")),
          "HA quorum must record acked_checksum")
    check(report.get("local_only_rows") == "902",
          "HA quorum local_only_rows must be 902, got %r" % report.get("local_only_rows"))
    check(report.get("acked_rows_preserved") is True
          and report.get("local_only_absent_on_promoted") is True
          and report.get("no_dual_writable_rows") is True,
          "HA quorum must preserve acked rows, exclude local-only row, and prove no dual-writable rows")
    blocked = report.get("blocked_sync", {})
    check(isinstance(blocked, dict), "HA quorum blocked_sync block must be an object")
    check(blocked.get("wait_event") == "SyncRep",
          "HA quorum blocked sync wait_event must be SyncRep, got %r" % blocked.get("wait_event"))
    check(blocked.get("canceled_without_sync_ack") is True
          and blocked.get("local_commit_after_cancel") is True
          and blocked.get("local_only_row") == 902,
          "HA quorum canceled SyncRep wait must be characterized as local-only row 902")
    rejoin = report.get("rejoin", {})
    check(isinstance(rejoin, dict), "HA quorum rejoin block must be an object")
    for key in ("rebuilt_via_pg_basebackup", "pg_verifybackup", "timeline_replaced",
                "caught_up", "acked_rows_preserved", "local_only_excluded",
                "new_sync_rows_replicated"):
        check(rejoin.get(key) is True, "HA quorum rejoin must record %s=true" % key)
    check(rejoin.get("received_tli") == 2,
          "HA quorum rebuilt old primary must receive timeline 2, got %r" % rejoin.get("received_tli"))
    check(rejoin.get("async_state") == "async" and rejoin.get("sync_state") == "sync",
          "HA quorum rebuilt old primary must rejoin async then sync")
    check(bool(rejoin.get("checksum")),
          "HA quorum rejoin must record full checksum")
    check(rejoin.get("new_sync_rows") == "910,911,912",
          "HA quorum rejoin new_sync_rows must be 910,911,912, got %r" % rejoin.get("new_sync_rows"))
    check(bool(rejoin.get("new_sync_checksum")) and bool(rejoin.get("final_checksum")),
          "HA quorum rejoin must record new sync and final checksums")
    steps = report.get("steps", [])
    check(isinstance(steps, list) and steps, "HA quorum report must record steps")
    step_status = {}
    for step in steps:
        if isinstance(step, dict) and "name" in step:
            step_status[step.get("name")] = step.get("status")
    for name in ("initial_lease", "cluster_sync_acked", "lease_loss_minority",
                 "stale_epoch_refusal", "fence_old_primary",
                 "fenced_promotion_tli_bump", "rebuild_rejoin_sync",
                 "quorum_drill_complete"):
        check(step_status.get(name) == "PASS",
              "HA quorum step %s must be PASS, got %r" % (name, step_status.get(name)))
    if "negative_fence_failure" in report:
        check(step_status.get("negative_fence_unconfirmed_refusal") == "PASS",
              "HA quorum negative fence report must record negative_fence_unconfirmed_refusal PASS, got %r"
              % step_status.get("negative_fence_unconfirmed_refusal"))
    summary_header("Experimental quorum+fencing coordinator characterization (single-host simulation)", path)
    print("- Result: **PASS** (exit_code=0); `experimental_ha_quorum=true`, `production_supported=false`, `automatic_failover=false`, `automatic_fencing=false`; single-host 3-voter localhost witness simulation, **not** consensus/production HA/fencing/STONITH evidence.")
    _rto_sum = report.get("rto_rpo", {})
    _sla_sum = report.get("sla", {})
    if not isinstance(_rto_sum, dict):
        _rto_sum = {}
    if not isinstance(_sla_sum, dict):
        _sla_sum = {}
    print("- Fencing/SLA: fencing_provider=%s fencing_command_configured=%s; observed rto_ms=%s rpo_rows_lost=%s rpo_acked_lost=%s sla=%s rto_check=%s rpo_check=%s enforce=%s (single-host lab only, not production SLA)."
          % (fence_provider, report.get("fencing_command_configured", False),
             _rto_sum.get("rto_ms"), _rto_sum.get("rpo_rows_lost"),
             _rto_sum.get("acked_rpo_rows_lost"), _sla_sum.get("overall"),
             _sla_sum.get("rto_check"), _sla_sum.get("rpo_check"),
             _sla_sum.get("enforce")))
    print("- Lease/quorum: voters=%s majority=%s; initial lease epoch %s grants=%s; primary minority renewal grants=%s (%s); minority epoch %s promotion grants=%s (%s); stale epoch %s grants=%s (%s); majority epoch %s promotion grants=%s."
          % (quorum.get("voters"), quorum.get("majority"),
             initial.get("epoch"), initial.get("grants"),
             renewal.get("grants"), renewal.get("refusal_code"),
             minority.get("epoch"), minority.get("grants"), minority.get("refusal_code"),
             stale.get("epoch"), stale.get("grants"), stale.get("refusal_code"),
             majority.get("epoch"), majority.get("grants")))
    print("- Fence/promotion: action=`%s` policy=%s before_promotion=%s old_primary_accepted_write_after_fence=%s after_promotion=%s; timeline %s->%s; acked_rows=%s checksum=`%s` preserved=%s; local_only_rows=%s absent_on_promoted=%s; no_dual_writable_rows=%s."
          % (fence.get("action"), fence.get("policy"), fence.get("before_promotion"),
             fence.get("old_primary_accepted_write_after_fence"),
             fence.get("old_primary_accepted_write_after_promotion"),
             report.get("old_timeline"), report.get("new_timeline"),
             report.get("acked_rows"), report.get("acked_checksum"),
             report.get("acked_rows_preserved"), report.get("local_only_rows"),
             report.get("local_only_absent_on_promoted"), report.get("no_dual_writable_rows")))
    print("- Rejoin: basebackup=%s verifybackup=%s received_tli=%s async=%s sync=%s caught_up=%s acked_preserved=%s local_only_excluded=%s new_sync_rows=%s checksum=`%s` full_checksum=`%s`."
          % (rejoin.get("rebuilt_via_pg_basebackup"), rejoin.get("pg_verifybackup"),
             rejoin.get("received_tli"), rejoin.get("async_state"), rejoin.get("sync_state"),
             rejoin.get("caught_up"), rejoin.get("acked_rows_preserved"),
             rejoin.get("local_only_excluded"), rejoin.get("new_sync_rows"),
             rejoin.get("new_sync_checksum"), rejoin.get("final_checksum")))



def _transitions_for(transitions, scenario):
    return [t for t in transitions if t.get("scenario") == scenario]


def _require_transition_sequence(transitions, scenario, expected_pairs):
    entries = _transitions_for(transitions, scenario)
    check(len(entries) >= len(expected_pairs),
          "HA auto-failover scenario %s must record transitions %r, got %r"
          % (scenario, expected_pairs, [(t.get("from"), t.get("to")) for t in entries]))
    # Ordered subsequence match on (from, to) pairs with monotonic timestamps.
    idx = 0
    last_at = -1
    for expected in expected_pairs:
        found = False
        while idx < len(entries):
            entry = entries[idx]
            idx += 1
            if (entry.get("from"), entry.get("to")) == expected:
                at = entry.get("at_ms")
                check(isinstance(at, int) and not isinstance(at, bool) and at >= last_at,
                      "HA auto-failover scenario %s transitions must have monotonic at_ms timestamps" % scenario)
                last_at = at
                found = True
                break
        check(found, "HA auto-failover scenario %s missing ordered transition %s -> %s"
              % (scenario, expected[0], expected[1]))
    return entries


def render_ha_auto_failover(report, path):
    # Fail-closed validation of the W170 experimental automatic failover state
    # machine drill. Single-host disposable witness + local process-stop
    # fencing characterization only; never production HA/failure-detector/
    # consensus/STONITH evidence.
    check(report.get("drill") == "ha_auto_failover",
          "HA auto-failover report has unexpected drill %r" % report.get("drill"))
    check(report.get("status") == "PASS",
          "HA auto-failover status must be PASS, got %r" % report.get("status"))
    check(report.get("exit_code") == 0,
          "HA auto-failover must record exit_code=0, got %r" % report.get("exit_code"))
    check(report.get("experimental_ha_auto_failover") is True,
          "HA auto-failover must report experimental_ha_auto_failover=true")
    check(report.get("production_supported") is False,
          "HA auto-failover must report production_supported=false")
    check(report.get("automatic_failover") is True,
          "HA auto-failover must report automatic_failover=true (positive path exercised)")
    check(report.get("automatic_fencing") is True,
          "HA auto-failover must report automatic_fencing=true for the exercised fencing path")
    fence_provider = report.get("fencing_provider")
    if fence_provider is None:
        fence_provider = report.get("fencing_kind", "local_process_stop")
    check(fence_provider in ("local_process_stop", "external_command"),
          "HA auto-failover fencing_provider must be local_process_stop or external_command, got %r"
          % fence_provider)
    check(report.get("fencing_kind") == fence_provider,
          "HA auto-failover fencing_kind must be %r, got %r"
          % (fence_provider, report.get("fencing_kind")))
    expected_fence_scope = ("operator_supplied_external_command"
                            if fence_provider == "external_command"
                            else "local_process_tree")
    if "fencing_scope" in report:
        check(report.get("fencing_scope") == expected_fence_scope,
              "HA auto-failover fencing_scope must be %r, got %r"
              % (expected_fence_scope, report.get("fencing_scope")))
    elif fence_provider == "external_command":
        fail("HA auto-failover external_command report must record fencing_scope")
    if "fencing_command_configured" in report:
        cmd_cfg = report.get("fencing_command_configured")
        check(isinstance(cmd_cfg, bool),
              "HA auto-failover fencing_command_configured must be bool, got %r" % cmd_cfg)
        check(cmd_cfg is (fence_provider == "external_command"),
              "HA auto-failover fencing_command_configured=%r inconsistent with provider %r"
              % (cmd_cfg, fence_provider))
    elif fence_provider == "external_command":
        fail("HA auto-failover external_command report must record fencing_command_configured")
    check(report.get("consensus_simulation") is True,
          "HA auto-failover must report consensus_simulation=true")
    check(report.get("stonith_proof") is False,
          "HA auto-failover must report stonith_proof=false")
    check(report.get("production_fencing") is False,
          "HA auto-failover must report production_fencing=false")
    topology = str(report.get("topology", "")).lower()
    needles = ["single-host", "simulation", "not", "consensus", "stonith", "production ha"]
    if fence_provider == "external_command":
        needles.extend(["external", "redacted"])
    else:
        needles.append("local process-stop")
    for needle in needles:
        check(needle in topology,
              "HA auto-failover topology lost scope marker %r: %r"
              % (needle, report.get("topology")))
    gate = report.get("gate", {})
    check(isinstance(gate, dict), "HA auto-failover gate block must be an object")
    check(gate.get("flag") == "--experimental-ha-auto-failover",
          "HA auto-failover gate flag must be --experimental-ha-auto-failover, got %r"
          % gate.get("flag"))
    check(gate.get("default_exit_code") == 3,
          "HA auto-failover gate must record default_exit_code=3, got %r"
          % gate.get("default_exit_code"))
    check(gate.get("live_flag_enabled") is True,
          "HA auto-failover gate must report live_flag_enabled=true")
    check(gate.get("manual_gated_promotion") is False,
          "HA auto-failover gate must report manual_gated_promotion=false")
    check(gate.get("bounded_config") is True,
          "HA auto-failover gate must report bounded_config=true")
    cfg = report.get("config", {})
    check(isinstance(cfg, dict), "HA auto-failover config block must be an object")
    for key, lo, hi in (("lease_ms", 500, 60000), ("renew_ms", 50, 10000),
                        ("failure_timeout_ms", 100, 30000), ("timeout_seconds", 1, 600)):
        val = cfg.get(key)
        check(isinstance(val, int) and not isinstance(val, bool) and lo <= val <= hi,
              "HA auto-failover config.%s must be bounded integer %d..%d, got %r"
              % (key, lo, hi, val))
    check(cfg.get("renew_ms") <= cfg.get("lease_ms"),
          "HA auto-failover renew_ms must be <= lease_ms")
    check(cfg.get("bounded") is True, "HA auto-failover config must record bounded=true")
    if "fencing_timeout_seconds" in cfg:
        to_val = cfg.get("fencing_timeout_seconds")
        check(_is_int(to_val) and 1 <= to_val <= 120,
              "HA auto-failover config.fencing_timeout_seconds invalid: %r" % to_val)
    elif fence_provider == "external_command":
        fail("HA auto-failover external_command report must record config.fencing_timeout_seconds")
    scope = str(cfg.get("rt0_scope", "")).lower()
    check("single-host" in scope and "not production" in scope,
          "HA auto-failover config.rt0_scope lost single-host/not-production marker: %r"
          % cfg.get("rt0_scope"))
    sm = report.get("state_machine", {})
    check(isinstance(sm, dict), "HA auto-failover state_machine block must be an object")
    check(sm.get("name") == "experimental_auto_failover_state_machine",
          "HA auto-failover state_machine.name unexpected: %r" % sm.get("name"))
    check(sm.get("states") == ["STABLE", "SUSPECT", "FENCING", "PROMOTING", "REJOIN"],
          "HA auto-failover state_machine.states changed: %r" % sm.get("states"))
    check(sm.get("terminal_refusal_state") == "REFUSED",
          "HA auto-failover terminal refusal state must be REFUSED")
    check(sm.get("bounded") is True, "HA auto-failover state_machine must be bounded")
    transitions = sm.get("transitions", [])
    check(isinstance(transitions, list) and transitions,
          "HA auto-failover state_machine.transitions must be a non-empty list")
    check(sm.get("transition_count") == len(transitions),
          "HA auto-failover transition_count must match transitions length")
    for entry in transitions:
        check(isinstance(entry, dict), "HA auto-failover transition must be an object")
        for field in ("scenario", "from", "to", "reason", "at_ms", "elapsed_ms"):
            check(field in entry, "HA auto-failover transition missing %s: %r" % (field, entry))
        check(entry.get("from") in ("STABLE", "SUSPECT", "FENCING", "PROMOTING", "REJOIN", "REFUSED"),
              "HA auto-failover transition.from invalid: %r" % entry.get("from"))
        check(entry.get("to") in ("STABLE", "SUSPECT", "FENCING", "PROMOTING", "REJOIN", "REFUSED"),
              "HA auto-failover transition.to invalid: %r" % entry.get("to"))
        for field in ("at_ms", "elapsed_ms"):
            val = entry.get(field)
            check(isinstance(val, int) and not isinstance(val, bool) and val >= 0,
                  "HA auto-failover transition.%s invalid: %r" % (field, val))
    pos = _require_transition_sequence(
        transitions, "positive_auto_failover",
        [("STABLE", "SUSPECT"), ("SUSPECT", "FENCING"),
         ("FENCING", "PROMOTING"), ("PROMOTING", "REJOIN")])
    check(all(t.get("to") != "REFUSED" for t in pos),
          "HA auto-failover positive scenario must not enter REFUSED")
    pos_suspect = [t for t in pos if t.get("to") == "SUSPECT"][0]
    check("sql_probe" in str(pos_suspect.get("reason", "")).lower()
          and "lease" in str(pos_suspect.get("reason", "")).lower(),
          "HA auto-failover positive SUSPECT reason must cite SQL probe + lease expiry: %r"
          % pos_suspect.get("reason"))
    pos_fence = [t for t in pos if t.get("from") == "SUSPECT" and t.get("to") == "FENCING"][0]
    pos_fence_reason = str(pos_fence.get("reason", ""))
    check("quorum_majority=true" in pos_fence_reason
          and fence_provider in pos_fence_reason,
          "HA auto-failover positive FENCING transition must cite quorum majority + %s: %r"
          % (fence_provider, pos_fence.get("reason")))
    if fence_provider == "external_command":
        check("command redacted" in pos_fence_reason.lower(),
              "HA auto-failover external FENCING transition must note redacted command: %r"
              % pos_fence.get("reason"))
    pos_promote = [t for t in pos if t.get("from") == "FENCING" and t.get("to") == "PROMOTING"][0]
    check("fence_confirmed=true" in str(pos_promote.get("reason", "")),
          "HA auto-failover promotion gate must require fence_confirmed=true: %r"
          % pos_promote.get("reason"))
    pos_rejoin = [t for t in pos if t.get("from") == "PROMOTING" and t.get("to") == "REJOIN"][0]
    check("promotion_performed=true" in str(pos_rejoin.get("reason", "")),
          "HA auto-failover REJOIN transition must follow promotion_performed=true: %r"
          % pos_rejoin.get("reason"))
    neg = _require_transition_sequence(
        transitions, "negative_minority",
        [("STABLE", "SUSPECT"), ("SUSPECT", "REFUSED")])
    check(all(t.get("to") not in ("FENCING", "PROMOTING") for t in neg),
          "HA auto-failover negative minority scenario must not fence/promote")
    neg_ref = [t for t in neg if t.get("to") == "REFUSED"][0]
    check("NO_MAJORITY" in str(neg_ref.get("reason", "")),
          "HA auto-failover negative minority refusal must cite NO_MAJORITY: %r"
          % neg_ref.get("reason"))
    negf = _require_transition_sequence(
        transitions, "negative_fence_failure",
        [("STABLE", "SUSPECT"), ("SUSPECT", "FENCING"), ("FENCING", "REFUSED")])
    check(all(t.get("to") != "PROMOTING" for t in negf),
          "HA auto-failover negative fence-failure scenario must not enter PROMOTING")
    negf_ref = [t for t in negf if t.get("to") == "REFUSED"][0]
    check("FENCE_UNCONFIRMED" in str(negf_ref.get("reason", "")),
          "HA auto-failover negative fence refusal must cite FENCE_UNCONFIRMED: %r"
          % negf_ref.get("reason"))
    if fence_provider == "external_command":
        negf_fence = [t for t in negf if t.get("to") == "FENCING"][0]
        check("external_command" in str(negf_fence.get("reason", ""))
              and "redacted" in str(negf_fence.get("reason", "")).lower(),
              "HA auto-failover external negative FENCING transition must note redacted external hook: %r"
              % negf_fence.get("reason"))
    fd = report.get("failure_detection", {})
    check(isinstance(fd, dict), "HA auto-failover failure_detection block must be an object")
    check("bounded" in str(fd.get("model", "")).lower()
          and "disposable" in str(fd.get("model", "")).lower(),
          "HA auto-failover failure_detection model must be bounded/disposable: %r"
          % fd.get("model"))
    probes = fd.get("probes", [])
    check(isinstance(probes, list), "HA auto-failover failure_detection.probes must be a list")
    for probe in ("primary_sql_bounded", "old_primary_process_table",
                  "lease_renewal_majority", "lease_expiry", "sync_standby_state"):
        check(probe in probes, "HA auto-failover failure_detection missing probe %r" % probe)
    fdm = fd.get("minority", {})
    check(isinstance(fdm, dict) and fdm.get("detected") is True,
          "HA auto-failover failure_detection.minority must record detected=true")
    check("lease" in str(fdm.get("signal", "")).lower()
          and "NO_MAJORITY" in str(fdm.get("signal", ""))
          and fdm.get("refusal_code") == "NO_MAJORITY",
          "HA auto-failover minority detection signal/code invalid: %r" % fdm)
    fdp = fd.get("positive", {})
    check(isinstance(fdp, dict) and fdp.get("detected") is True,
          "HA auto-failover failure_detection.positive must record detected=true")
    check(str(fdp.get("primary_sql_probe", "")) in ("timeout",) or
          str(fdp.get("primary_sql_probe", "")).startswith("failed_rc="),
          "HA auto-failover positive primary_sql_probe must show bounded failure: %r"
          % fdp.get("primary_sql_probe"))
    check(fdp.get("lease_expired") is True and fdp.get("replication_sync") is False,
          "HA auto-failover positive detection must record lease_expired=true replication_sync=false")
    check(fdp.get("failure_timeout_ms") == cfg.get("failure_timeout_ms"),
          "HA auto-failover failure_detection failure_timeout_ms must match config")
    check("sql" in str(fdp.get("signal", "")).lower()
          and "lease" in str(fdp.get("signal", "")).lower(),
          "HA auto-failover positive failure signal must cite SQL probe + lease expiry: %r"
          % fdp.get("signal"))
    if "failure_injected_at_ms" in fdp or "detected_at_ms" in fdp:
        for key in ("failure_injected_at_ms", "detected_at_ms"):
            val = fdp.get(key)
            check(_is_int(val) and val > 0,
                  "HA auto-failover failure_detection.positive.%s invalid: %r" % (key, val))
        check(fdp.get("detected_at_ms") >= fdp.get("failure_injected_at_ms"),
              "HA auto-failover positive detection must follow injection")
    fdf = fd.get("fence_failure", {})
    check(isinstance(fdf, dict) and fdf.get("detected") is True
          and fdf.get("lease_expired") is True and fdf.get("primary_sql_alive") is True,
          "HA auto-failover fence_failure detection block invalid: %r" % fdf)
    lease = report.get("lease", {})
    check(isinstance(lease, dict), "HA auto-failover lease block must be an object")
    check(lease.get("voters") == 3 and lease.get("majority") == 2,
          "HA auto-failover lease voters/majority must be 3/2, got %r/%r"
          % (lease.get("voters"), lease.get("majority")))
    check(lease.get("model") == "single-host-localhost-tcp-witness-simulation",
          "HA auto-failover lease model changed: %r" % lease.get("model"))
    check(lease.get("initial_epoch") == 1 and lease.get("new_epoch") == 2,
          "HA auto-failover lease epochs must be 1 -> 2, got %r -> %r"
          % (lease.get("initial_epoch"), lease.get("new_epoch")))
    check(lease.get("epochs_monotonic") is True,
          "HA auto-failover lease.epochs_monotonic must be true")
    loop = lease.get("renewal_loop", {})
    check(isinstance(loop, dict) and loop.get("enabled") is True and loop.get("stopped") is True,
          "HA auto-failover lease renewal loop must record enabled+stopped")
    check(isinstance(loop.get("healthy_renewals"), int)
          and not isinstance(loop.get("healthy_renewals"), bool)
          and loop.get("healthy_renewals") >= 2,
          "HA auto-failover renewal loop must observe >=2 healthy renewals, got %r"
          % loop.get("healthy_renewals"))
    check(isinstance(loop.get("last_good_ms"), int) and loop.get("last_good_ms") > 0,
          "HA auto-failover renewal loop must record last_good_ms")
    initial = lease.get("initial", {})
    check(initial.get("epoch") == 1 and initial.get("candidate") == "primary"
          and initial.get("majority") is True and initial.get("granted") is True
          and (initial.get("grants") or 0) >= 2 and initial.get("votes_required") == 2,
          "HA auto-failover initial lease invalid: %r" % initial)
    healthy = lease.get("healthy_renewal", {})
    check(healthy.get("epoch") == 1 and healthy.get("candidate") == "primary"
          and healthy.get("majority") is True and healthy.get("granted") is True
          and (healthy.get("grants") or 0) >= 2,
          "HA auto-failover healthy renewal invalid: %r" % healthy)
    mren = lease.get("minority_renewal", {})
    check(mren.get("epoch") == 1 and mren.get("candidate") == "primary"
          and mren.get("majority") is False and mren.get("granted") is False
          and (mren.get("grants") or 0) <= 1 and mren.get("refusal_code") == "NO_MAJORITY"
          and bool(mren.get("refusal_reason")),
          "HA auto-failover minority renewal must fail with NO_MAJORITY: %r" % mren)
    mpro = lease.get("minority_promotion_attempt", {})
    check(mpro.get("epoch") == 2 and mpro.get("candidate") == "standby"
          and mpro.get("majority") is False and mpro.get("granted") is False
          and mpro.get("grants") == 1 and mpro.get("refusal_code") == "NO_MAJORITY"
          and bool(mpro.get("refusal_reason")),
          "HA auto-failover minority promotion attempt must be refused 1/3 NO_MAJORITY: %r" % mpro)
    stale = lease.get("stale_epoch_promotion_attempt", {})
    check(stale.get("epoch") == 1 and stale.get("candidate") == "standby"
          and stale.get("majority") is False and stale.get("granted") is False
          and stale.get("grants") == 0 and stale.get("refusal_code") == "STALE_EPOCH"
          and bool(stale.get("refusal_reason")),
          "HA auto-failover stale epoch attempt must be refused 0/3 STALE_EPOCH: %r" % stale)
    ffq = lease.get("fence_failure_quorum_attempt", {})
    check(ffq.get("epoch") == 2 and ffq.get("candidate") == "standby"
          and ffq.get("majority") is True and ffq.get("granted") is True
          and (ffq.get("grants") or 0) >= 2 and ffq.get("votes_required") == 2,
          "HA auto-failover fence-failure quorum attempt must be majority epoch 2: %r" % ffq)
    aq = lease.get("auto_failover_quorum_attempt", {})
    check(aq.get("epoch") == 2 and aq.get("candidate") == "standby"
          and aq.get("majority") is True and aq.get("granted") is True
          and (aq.get("grants") or 0) >= 2 and aq.get("votes_required") == 2,
          "HA auto-failover auto-failover quorum attempt must be majority epoch 2: %r" % aq)
    votes = report.get("quorum_votes", [])
    check(isinstance(votes, list) and len(votes) >= 18,
          "HA auto-failover quorum_votes must record >=18 votes, got %r"
          % (len(votes) if isinstance(votes, list) else type(votes).__name__))
    by_scenario = {}
    for vote in votes:
        check(isinstance(vote, dict), "HA auto-failover vote must be an object")
        for field in ("scenario", "epoch", "candidate", "witness", "port",
                      "decision", "code", "response"):
            check(field in vote, "HA auto-failover vote missing %s: %r" % (field, vote))
        check(vote.get("decision") in ("GRANTED", "REFUSED", "UNAVAILABLE"),
              "HA auto-failover vote decision invalid: %r" % vote.get("decision"))
        by_scenario.setdefault(vote.get("scenario"), []).append(vote)
    for scenario in ("initial_lease", "primary_renewal_healthy",
                     "minority_promotion", "stale_epoch_promotion",
                     "fence_failure_quorum", "auto_failover_quorum"):
        entries = by_scenario.get(scenario, [])
        check(len(entries) == 3,
              "HA auto-failover vote scenario %s must record 3 witness votes, got %d"
              % (scenario, len(entries)))
    check(all(v.get("decision") == "GRANTED" and v.get("epoch") == 1
              for v in by_scenario["initial_lease"]),
          "HA auto-failover initial_lease votes must all be epoch 1 GRANTED")
    check(all(v.get("decision") == "GRANTED" and v.get("epoch") == 1
              for v in by_scenario["primary_renewal_healthy"]),
          "HA auto-failover primary_renewal_healthy votes must all be epoch 1 GRANTED")
    mpv = by_scenario["minority_promotion"]
    check(all(v.get("epoch") == 2 and v.get("candidate") == "standby" for v in mpv)
          and sum(1 for v in mpv if v.get("decision") == "GRANTED") == 1
          and sum(1 for v in mpv if v.get("decision") == "UNAVAILABLE") == 2,
          "HA auto-failover minority_promotion votes must be 1 GRANTED + 2 UNAVAILABLE")
    sv = by_scenario["stale_epoch_promotion"]
    check(all(v.get("epoch") == 1 and v.get("decision") == "REFUSED"
              and v.get("code") == "STALE_EPOCH" for v in sv),
          "HA auto-failover stale_epoch_promotion votes must all be REFUSED STALE_EPOCH")
    for scenario in ("fence_failure_quorum", "auto_failover_quorum"):
        ev = by_scenario[scenario]
        check(all(v.get("epoch") == 2 and v.get("candidate") == "standby"
                  and v.get("decision") == "GRANTED" for v in ev),
              "HA auto-failover %s votes must all be epoch 2 GRANTED" % scenario)
    nm = report.get("negative_minority", {})
    check(isinstance(nm, dict), "HA auto-failover negative_minority block must be an object")
    check(nm.get("injected") is True and bool(nm.get("scenario")),
          "HA auto-failover negative_minority must record injected scenario")
    check("lease" in str(nm.get("failure_signal", "")).lower()
          and "partition" in str(nm.get("failure_signal", "")).lower(),
          "HA auto-failover negative_minority failure_signal invalid: %r"
          % nm.get("failure_signal"))
    check(nm.get("refused") is True and nm.get("refusal_code") == "NO_MAJORITY",
          "HA auto-failover negative_minority must refuse NO_MAJORITY")
    check(nm.get("grants") == 1 and nm.get("votes_required") == 2,
          "HA auto-failover negative_minority grants/required mismatch: %r" % nm)
    check(nm.get("fence_attempted") is False and nm.get("fence_not_attempted") is True
          and nm.get("promotion_attempted") is False
          and nm.get("promotion_not_attempted") is True,
          "HA auto-failover negative_minority must prove no fence/promotion attempt")
    check(nm.get("standby_in_recovery") is True and nm.get("timeline_unchanged") is True,
          "HA auto-failover negative_minority must prove standby in recovery + timeline unchanged")
    check(nm.get("stale_epoch_refused") is True
          and nm.get("stale_epoch_code") == "STALE_EPOCH"
          and nm.get("stale_epoch_grants") == 0
          and nm.get("stale_epoch_timeline_unchanged") is True
          and nm.get("stale_epoch_standby_in_recovery") is True,
          "HA auto-failover stale epoch refusal invalid: %r" % nm)
    nf = report.get("negative_fence_failure", {})
    check(isinstance(nf, dict), "HA auto-failover negative_fence_failure block must be an object")
    check(nf.get("injected") is True and bool(nf.get("scenario")),
          "HA auto-failover negative_fence_failure must record injected scenario")
    check("fence" in str(nf.get("failure_signal", "")).lower()
          or "lease" in str(nf.get("failure_signal", "")).lower(),
          "HA auto-failover negative_fence_failure signal invalid: %r"
          % nf.get("failure_signal"))
    check(nf.get("quorum_granted") is True and nf.get("quorum_epoch") == 2
          and (nf.get("quorum_grants") or 0) >= 2,
          "HA auto-failover negative_fence_failure must record majority epoch 2 quorum")
    check(nf.get("fence_attempted") is True and nf.get("fence_confirmed") is False
          and bool(nf.get("fence_error")),
          "HA auto-failover negative_fence_failure must record attempted+unconfirmed+error")
    if fence_provider == "external_command":
        check(nf.get("fence_provider", "local_process_stop") == "external_command",
              "HA auto-failover external negative fence must record fence_provider=external_command: %r"
              % nf.get("fence_provider"))
        check(nf.get("fence_command_configured") is True,
              "HA auto-failover external negative fence must record command_configured=true")
        action = str(nf.get("fence_action", ""))
        check("external" in action.lower() and "redacted" in action.lower()
              and "injected" in action.lower(),
              "HA auto-failover external negative fence_action invalid: %r" % action)
        exit_s = str(nf.get("fence_exit_code", ""))
        check(exit_s.isdigit() and int(exit_s) != 0,
              "HA auto-failover external negative fence exit_code must be nonzero: %r" % exit_s)
        if exit_s == "124":
            check(nf.get("fence_timed_out") is True
                  and nf.get("fence_result") == "unconfirmed_timeout",
                  "HA auto-failover external negative timeout fields inconsistent: %r" % nf)
        else:
            check(nf.get("fence_timed_out") is False
                  and nf.get("fence_result") == "unconfirmed_exit_rc_%s" % exit_s,
                  "HA auto-failover external negative exit-rc fields inconsistent: %r" % nf)
        check(nf.get("fence_evidence_captured") is True,
              "HA auto-failover external negative fence must capture evidence")
        excerpt = nf.get("fence_output_excerpt")
        check(isinstance(excerpt, str) and len(excerpt.encode("utf-8")) <= 1280,
              "HA auto-failover external negative fence output_excerpt invalid: %r" % excerpt)
        to_val = nf.get("fence_timeout_seconds")
        check(_is_int(to_val) and 1 <= to_val <= 120,
              "HA auto-failover external negative fence timeout_seconds invalid: %r" % to_val)
    else:
        check("simulated" in str(nf.get("fence_action", "")).lower(),
              "HA auto-failover negative_fence_failure must record unconfirmed simulated fence: %r"
              % nf.get("fence_action"))
        if "fence_result" in nf:
            check(str(nf.get("fence_result")).startswith("unconfirmed"),
                  "HA auto-failover negative simulated fence_result must be unconfirmed*: %r"
                  % nf.get("fence_result"))
        if "fence_provider" in nf:
            check(nf.get("fence_provider") == "local_process_stop",
                  "HA auto-failover default negative fence_provider must be local_process_stop")
        if "fence_command_configured" in nf:
            check(nf.get("fence_command_configured") is False,
                  "HA auto-failover default negative fence_command_configured must be false")
        if "fence_timeout_seconds" in nf:
            val = nf.get("fence_timeout_seconds")
            check(_is_int(val) and 1 <= val <= 120,
                  "HA auto-failover default negative fence_timeout_seconds invalid: %r" % val)
        if "fence_exit_code" in nf:
            exit_s = str(nf.get("fence_exit_code", ""))
            check(exit_s.isdigit() and int(exit_s) != 0,
                  "HA auto-failover default negative fence_exit_code must be nonzero: %r" % exit_s)
        if "fence_timed_out" in nf:
            check(nf.get("fence_timed_out") is False,
                  "HA auto-failover default negative fence_timed_out must be false")
        if "fence_evidence_captured" in nf:
            check(nf.get("fence_evidence_captured") is False,
                  "HA auto-failover default negative fence_evidence_captured must be false")
        if "fence_output_excerpt" in nf:
            excerpt = nf.get("fence_output_excerpt")
            check(isinstance(excerpt, str) and len(excerpt.encode("utf-8")) <= 1280,
                  "HA auto-failover default negative fence_output_excerpt invalid")
    check(nf.get("refused") is True and nf.get("refusal_code") == "FENCE_UNCONFIRMED"
          and "FENCE_UNCONFIRMED" in str(nf.get("refusal_reason", ""))
          and bool(nf.get("refusal_reason")),
          "HA auto-failover negative_fence_failure must refuse FENCE_UNCONFIRMED")
    check(nf.get("promotion_attempted") is False
          and nf.get("promotion_not_attempted") is True
          and nf.get("promotion_performed") is False
          and nf.get("standby_in_recovery") is True
          and nf.get("timeline_unchanged") is True,
          "HA auto-failover fence-unconfirmed refusal must not promote and keep standby in recovery")
    check(nf.get("old_primary_alive") is True and nf.get("no_dual_writable") is True,
          "HA auto-failover negative_fence_failure must record old primary alive + no dual-write")
    fence = report.get("fence", {})
    check(isinstance(fence, dict), "HA auto-failover fence block must be an object")
    check(fence.get("kind") == fence_provider,
          "HA auto-failover fence.kind must be %r, got %r"
          % (fence_provider, fence.get("kind")))
    check(fence.get("production_fencing") is False and fence.get("stonith_proof") is False,
          "HA auto-failover fence must record production_fencing=false stonith_proof=false")
    if fence_provider == "external_command":
        check(fence.get("provider") == "external_command",
              "HA auto-failover external fence.provider must be external_command")
        check(fence.get("scope") == "operator_supplied_external_command",
              "HA auto-failover external fence.scope must be operator_supplied_external_command: %r"
              % fence.get("scope"))
        check(fence.get("policy") == "automatic-external-command",
              "HA auto-failover external fence policy must be automatic-external-command: %r"
              % fence.get("policy"))
        action = str(fence.get("action", ""))
        check("external" in action.lower() and "redacted" in action.lower()
              and "PGRUST_FENCE_NODE" in action and "PGRUST_FENCE_TARGET" in action,
              "HA auto-failover external fence action must document redacted env contract: %r"
              % action)
        check(fence.get("confirmation_method") ==
              "external fencing command exit 0 within timeout + bounded write probe rejected",
              "HA auto-failover external fence confirmation_method invalid: %r"
              % fence.get("confirmation_method"))
        _validate_fence_evidence(fence, "HA auto-failover", True,
                                 cfg.get("fencing_timeout_seconds"))
    else:
        check(fence.get("policy") == "automatic-local-process-stop",
              "HA auto-failover fence policy must be automatic-local-process-stop, got %r"
              % fence.get("policy"))
        action = str(fence.get("action", ""))
        check("SIGKILL" in action and "SIGCONT" in action,
              "HA auto-failover fence action must be SIGCONT+SIGKILL local process stop: %r" % action)
        cm = str(fence.get("confirmation_method", "")).lower()
        check("process-table" in cm and "write probe" in cm,
              "HA auto-failover fence confirmation_method invalid: %r"
              % fence.get("confirmation_method"))
        if any(k in fence for k in ("provider", "scope", "command_configured",
                                    "timeout_seconds", "result", "timed_out",
                                    "evidence_captured", "durations_ms",
                                    "output_excerpt", "exit_code")):
            if "provider" in fence:
                check(fence.get("provider") == "local_process_stop",
                      "HA auto-failover default fence.provider must be local_process_stop: %r"
                      % fence.get("provider"))
            if "scope" in fence:
                check(fence.get("scope") == "local_process_tree",
                      "HA auto-failover default fence.scope must be local_process_tree: %r"
                      % fence.get("scope"))
            if "command_configured" in fence:
                check(fence.get("command_configured") is False,
                      "HA auto-failover default fence command_configured must be false")
            if "result" in fence:
                check(fence.get("result") == "confirmed",
                      "HA auto-failover default fence result must be confirmed: %r"
                      % fence.get("result"))
            if "timed_out" in fence:
                check(fence.get("timed_out") is False,
                      "HA auto-failover default fence timed_out must be false")
            if "evidence_captured" in fence:
                check(isinstance(fence.get("evidence_captured"), bool),
                      "HA auto-failover default fence evidence_captured must be bool")
            if "output_excerpt" in fence:
                excerpt = fence.get("output_excerpt")
                check(isinstance(excerpt, str) and len(excerpt.encode("utf-8")) <= 1280,
                      "HA auto-failover default fence output_excerpt invalid")
            if "durations_ms" in fence:
                check(_is_int(fence.get("durations_ms")) and fence.get("durations_ms") >= 0,
                      "HA auto-failover default fence durations_ms invalid")
            if "timeout_seconds" in fence:
                to_val = fence.get("timeout_seconds")
                check(_is_int(to_val) and 1 <= to_val <= 120,
                      "HA auto-failover default fence timeout_seconds invalid: %r" % to_val)
                if "fencing_timeout_seconds" in cfg:
                    check(to_val == cfg.get("fencing_timeout_seconds"),
                          "HA auto-failover default fence timeout_seconds must match config")
            if "exit_code" in fence:
                check(fence.get("exit_code") == "0",
                      "HA auto-failover default fence exit_code must be 0")
    check(fence.get("attempted") is True and fence.get("performed") is True
          and fence.get("confirmed") is True,
          "HA auto-failover fence must record attempted+performed+confirmed")
    check(isinstance(fence.get("process_count_before"), int)
          and not isinstance(fence.get("process_count_before"), bool)
          and fence.get("process_count_before") >= 1,
          "HA auto-failover fence process_count_before invalid: %r"
          % fence.get("process_count_before"))
    if fence_provider == "external_command":
        check(_is_int(fence.get("process_count_after")) and fence.get("process_count_after") >= 0,
              "HA auto-failover external fence process_count_after invalid: %r"
              % fence.get("process_count_after"))
    else:
        check(fence.get("process_count_after") == 0,
              "HA auto-failover fence process counts invalid: %r -> %r"
              % (fence.get("process_count_before"), fence.get("process_count_after")))
    check(fence.get("before_promotion") is True
          and fence.get("old_primary_stopped_before_promotion") is True
          and fence.get("fence_confirmed_before_promotion") is True,
          "HA auto-failover fence must be confirmed before promotion")
    check(bool(fence.get("post_fence_write_probe"))
          and fence.get("old_primary_accepted_write_after_fence") is False,
          "HA auto-failover fenced old primary must reject post-fence write probe")
    check(bool(fence.get("post_promotion_write_probe"))
          and fence.get("old_primary_accepted_write_after_promotion") is False,
          "HA auto-failover fenced old primary must reject post-promotion write probe")
    promo = report.get("promotion", {})
    check(isinstance(promo, dict), "HA auto-failover promotion block must be an object")
    check(promo.get("allowed") is True and promo.get("performed") is True,
          "HA auto-failover promotion must record allowed+performed")
    allowed_reason = str(promo.get("allowed_reason", "")).lower()
    check("majority" in allowed_reason and "fenc" in allowed_reason,
          "HA auto-failover promotion.allowed_reason must cite majority+fence: %r"
          % promo.get("allowed_reason"))
    if fence_provider == "external_command":
        check("external_command" in allowed_reason and "confirmed" in allowed_reason,
              "HA auto-failover external promotion.allowed_reason must cite external_command confirmation: %r"
              % promo.get("allowed_reason"))
    else:
        check("local process-stop" in allowed_reason,
              "HA auto-failover promotion.allowed_reason must cite local fence: %r"
              % promo.get("allowed_reason"))
    check(promo.get("pg_promote_result") == "t",
          "HA auto-failover pg_promote_result must be t, got %r"
          % promo.get("pg_promote_result"))
    check(promo.get("fence_before_promote") is True
          and promo.get("fence_confirmed_before_promote") is True,
          "HA auto-failover promotion must require confirmed fence before promote")
    check(promo.get("quorum_majority") is True and promo.get("quorum_epoch") == 2,
          "HA auto-failover promotion must record epoch 2 majority")
    check(promo.get("refused_minority") is True
          and promo.get("refused_minority_reason") == "NO_MAJORITY",
          "HA auto-failover promotion must record minority NO_MAJORITY refusal")
    check(promo.get("refused_fence_unconfirmed") is True
          and promo.get("refused_fence_unconfirmed_reason") == "FENCE_UNCONFIRMED",
          "HA auto-failover promotion must record fence-unconfirmed refusal")
    check(promo.get("copied_sync_names") == "s1"
          and promo.get("copied_sync_names_cleared") is True,
          "HA auto-failover promoted node must inherit+clear copied sync names")
    check(bool(promo.get("post_promote_rows")),
          "HA auto-failover must record post-promotion rows")
    check(report.get("old_timeline") == 1 and report.get("new_timeline") == 2
          and report.get("timeline_bumped") is True,
          "HA auto-failover timeline must bump 1 -> 2, got %r -> %r"
          % (report.get("old_timeline"), report.get("new_timeline")))
    check(report.get("acked_rows") == "900,901",
          "HA auto-failover acked_rows must be 900,901, got %r" % report.get("acked_rows"))
    check(bool(report.get("acked_checksum")),
          "HA auto-failover must record acked_checksum")
    check(report.get("local_only_rows") == "902",
          "HA auto-failover local_only_rows must be 902, got %r"
          % report.get("local_only_rows"))
    check(report.get("unacked_rows") == "",
          "HA auto-failover unacked_rows must be empty (no silent ack/unacked row), got %r"
          % report.get("unacked_rows"))
    check(report.get("acked_rows_preserved") is True
          and report.get("local_only_absent_on_promoted") is True
          and report.get("no_dual_writable_rows") is True,
          "HA auto-failover must preserve acked rows, exclude local-only row, prove no dual-writable rows")
    blocked = report.get("blocked_sync", {})
    check(isinstance(blocked, dict), "HA auto-failover blocked_sync block must be an object")
    check(blocked.get("wait_event") == "SyncRep"
          and blocked.get("canceled_without_sync_ack") is True
          and blocked.get("local_commit_after_cancel") is True
          and blocked.get("local_only_row") == 902,
          "HA auto-failover canceled SyncRep wait must be characterized as local-only row 902: %r"
          % blocked)
    rejoin = report.get("rejoin", {})
    check(isinstance(rejoin, dict), "HA auto-failover rejoin block must be an object")
    for key in ("rebuilt_via_pg_basebackup", "pg_verifybackup", "timeline_replaced",
                "caught_up", "acked_rows_preserved", "local_only_excluded",
                "new_sync_rows_replicated"):
        check(rejoin.get(key) is True, "HA auto-failover rejoin must record %s=true" % key)
    check(rejoin.get("received_tli") == 2,
          "HA auto-failover rebuilt old primary must receive timeline 2, got %r"
          % rejoin.get("received_tli"))
    check(rejoin.get("async_state") == "async" and rejoin.get("sync_state") == "sync",
          "HA auto-failover rebuilt old primary must rejoin async then sync")
    check(bool(rejoin.get("checksum")), "HA auto-failover rejoin must record checksum")
    check(rejoin.get("new_sync_rows") == "910,911,912",
          "HA auto-failover rejoin new_sync_rows must be 910,911,912, got %r"
          % rejoin.get("new_sync_rows"))
    check(bool(rejoin.get("new_sync_checksum")) and bool(rejoin.get("final_checksum")),
          "HA auto-failover rejoin must record new sync and final checksums")
    rto = report.get("rto_rpo", {})
    check(isinstance(rto, dict), "HA auto-failover rto_rpo block must be an object")
    rto_scope = str(rto.get("scope", "")).lower()
    check("single-host" in rto_scope and "not production" in rto_scope,
          "HA auto-failover rto_rpo scope must be single-host/not-production: %r"
          % rto.get("scope"))
    for key in ("failure_injected_at_ms", "failure_detected_at_ms",
                "fence_completed_at_ms", "promotion_completed_at_ms", "failover_rto_ms"):
        val = rto.get(key)
        check(isinstance(val, int) and not isinstance(val, bool) and val > 0,
              "HA auto-failover rto_rpo.%s must be a positive integer, got %r" % (key, val))
    check(rto.get("failure_detected_at_ms") >= rto.get("failure_injected_at_ms"),
          "HA auto-failover detection timestamp must be >= injection timestamp")
    check(rto.get("fence_completed_at_ms") >= rto.get("failure_detected_at_ms"),
          "HA auto-failover fence completion must follow failure detection")
    check(rto.get("promotion_completed_at_ms") >= rto.get("fence_completed_at_ms"),
          "HA auto-failover promotion completion must follow fence completion")
    check(rto.get("failover_rto_ms") ==
          rto.get("promotion_completed_at_ms") - rto.get("failure_injected_at_ms"),
          "HA auto-failover failover_rto_ms must equal promotion_completed - failure_injected")
    check(rto.get("acked_rpo_rows_lost") == 0
          and rto.get("acked_rows_preserved") is True
          and rto.get("local_only_rows_excluded_on_promoted") is True,
          "HA auto-failover must record acked RPO=0/lost=0 + local-only excluded: %r" % rto)
    if "rto_ms" in rto:
        _validate_rto_rpo_extended(report, "HA auto-failover")
    if "sla" in report:
        _validate_sla_block(report, "HA auto-failover")
    steps = report.get("steps", [])
    check(isinstance(steps, list) and steps, "HA auto-failover report must record steps")
    step_status = {}
    for step in steps:
        if isinstance(step, dict) and "name" in step:
            step_status[step.get("name")] = step.get("status")
    for name in ("initial_lease", "cluster_sync_acked", "negative_minority_refusal",
                 "negative_fence_unconfirmed_refusal", "auto_fence_promotion_tli_bump",
                 "rebuild_rejoin_sync", "auto_failover_drill_complete"):
        check(step_status.get(name) == "PASS",
              "HA auto-failover step %s must be PASS, got %r"
              % (name, step_status.get(name)))
    summary_header("Experimental automatic failover state machine characterization (single-host local process-stop fencing only)", path)
    print("- Result: **PASS** (exit_code=0); `experimental_ha_auto_failover=true`, `production_supported=false`, `automatic_failover=true` (positive path exercised), `automatic_fencing=true` **only** for `fencing_kind=%s` (`fencing_provider=%s`, `fencing_command_configured=%s`; external hook is an integration seam, not built-in STONITH), `stonith_proof=false`, `production_fencing=false`, `consensus_simulation=true`; localhost witness simulation, **not** production HA/failure-detector/consensus/STONITH evidence."
          % (fence_provider, fence_provider, report.get("fencing_command_configured", False)))
    print("- State machine: states=%s; transitions=%s across positive/negative scenarios; bounded failure_timeout_ms=%s lease_ms=%s renew_ms=%s."
          % ("->".join(sm.get("states")), len(transitions),
             cfg.get("failure_timeout_ms"), cfg.get("lease_ms"), cfg.get("renew_ms")))
    print("- Lease/quorum: voters=%s majority=%s epochs %s->%s monotonic=%s; renewal healthy=%s; minority renewal grants=%s (%s); minority epoch 2 promotion grants=%s (%s); stale epoch 1 grants=%s (%s); fence-failure epoch 2 grants=%s; auto-failover epoch 2 grants=%s."
          % (lease.get("voters"), lease.get("majority"),
             lease.get("initial_epoch"), lease.get("new_epoch"), lease.get("epochs_monotonic"),
             loop.get("healthy_renewals"), mren.get("grants"), mren.get("refusal_code"),
             mpro.get("grants"), mpro.get("refusal_code"),
             stale.get("grants"), stale.get("refusal_code"),
             ffq.get("grants"), aq.get("grants")))
    print("- Refusals: negative minority `%s` (fence_attempted=%s promote_attempted=%s standby_in_recovery=%s timeline_unchanged=%s); negative fence-failure `%s` (fence_confirmed=%s promote_attempted=%s old_primary_alive=%s no_dual_writable=%s)."
          % (nm.get("refusal_code"), nm.get("fence_attempted"),
             nm.get("promotion_attempted"), nm.get("standby_in_recovery"),
             nm.get("timeline_unchanged"), nf.get("refusal_code"),
             nf.get("fence_confirmed"), nf.get("promotion_attempted"),
             nf.get("old_primary_alive"), nf.get("no_dual_writable")))
    print("- Fence/promotion: kind=%s policy=%s action=`%s` confirmed=%s (%s processes %s->%s, post_fence_probe=`%s`); fence_before_promote=%s; pg_promote=%s timeline %s->%s; acked_rows=%s checksum=`%s` preserved=%s; local_only_rows=%s absent_on_promoted=%s; no_dual_writable=%s; copied_sync_names=%s cleared=%s."
          % (fence.get("kind"), fence.get("policy"), fence.get("action"),
             fence.get("confirmed"), fence.get("confirmation_method"),
             fence.get("process_count_before"), fence.get("process_count_after"),
             fence.get("post_fence_write_probe"), fence.get("before_promotion"),
             promo.get("pg_promote_result"), report.get("old_timeline"),
             report.get("new_timeline"), report.get("acked_rows"),
             report.get("acked_checksum"), report.get("acked_rows_preserved"),
             report.get("local_only_rows"), report.get("local_only_absent_on_promoted"),
             report.get("no_dual_writable_rows"), promo.get("copied_sync_names"),
             promo.get("copied_sync_names_cleared")))
    _sla_sum = report.get("sla", {})
    if not isinstance(_sla_sum, dict):
        _sla_sum = {}
    print("- Fencing/SLA: fencing_provider=%s fencing_command_configured=%s; observed rto_ms=%s rpo_rows_lost=%s rpo_acked_lost=%s sla=%s rto_check=%s rpo_check=%s enforce=%s (single-host lab only, not production SLA)."
          % (fence_provider, report.get("fencing_command_configured", False),
             rto.get("rto_ms"), rto.get("rpo_rows_lost"), rto.get("acked_rpo_rows_lost"),
             _sla_sum.get("overall"), _sla_sum.get("rto_check"),
             _sla_sum.get("rpo_check"), _sla_sum.get("enforce")))
    print("- Rejoin/RTO-RPO (single-host lab only, not SLA): basebackup=%s verifybackup=%s tli=%s async=%s sync=%s checksum=`%s` final_checksum=`%s`; failover_rto_ms=%s acked_rpo_rows_lost=%s."
          % (rejoin.get("rebuilt_via_pg_basebackup"), rejoin.get("pg_verifybackup"),
             rejoin.get("received_tli"), rejoin.get("async_state"), rejoin.get("sync_state"),
             rejoin.get("checksum"), rejoin.get("final_checksum"),
             rto.get("failover_rto_ms"), rto.get("acked_rpo_lost") if "acked_rpo_lost" in rto else rto.get("acked_rpo_rows_lost")))


def render_ha_multicontainer(report, path):
    # Fail-closed validation of the W181 experimental single-Docker-host
    # multi-container HA/quorum/container-stop-fencing drill. Separate
    # containers on an isolated bridge are NOT multi-host or physical network
    # separation, NOT production consensus/STONITH/fencing/HA evidence.
    check(report.get("drill") == "ha_multicontainer_failover",
          "HA multi-container report has unexpected drill %r" % report.get("drill"))
    check(report.get("status") == "PASS",
          "HA multi-container status must be PASS, got %r" % report.get("status"))
    check(report.get("exit_code") == 0,
          "HA multi-container must record exit_code=0, got %r" % report.get("exit_code"))
    check(report.get("error") == "",
          "HA multi-container PASS report must have empty error, got %r" % report.get("error"))
    for field, expected in (
            ("experimental_ha_multicontainer", True),
            ("production_supported", False),
            ("automatic_failover", True),
            ("automatic_fencing", True),
            ("multi_host", False),
            ("consensus_simulation", True),
            ("stonith_proof", False),
            ("production_fencing", False)):
        actual = report.get(field)
        if isinstance(expected, bool):
            ok = actual is expected
        else:
            ok = isinstance(actual, str) and actual == expected
        check(ok, "HA multi-container %s must be %r, got %r"
              % (field, expected, actual))
    # W206 external fencing provider hook is an optional schema extension;
    # legacy reports without fencing_provider are container_stop.
    fence_provider = report.get("fencing_provider", "container_stop")
    check(fence_provider in ("container_stop", "external_command"),
          "HA multi-container fencing_provider must be container_stop or external_command, got %r"
          % fence_provider)
    expected_fence_kind = fence_provider
    expected_fence_scope = ("operator_supplied_external_command"
                            if fence_provider == "external_command"
                            else "local_docker_daemon")
    check(report.get("fencing_kind") == expected_fence_kind,
          "HA multi-container fencing_kind must be %r for provider %r, got %r"
          % (expected_fence_kind, fence_provider, report.get("fencing_kind")))
    check(report.get("fencing_scope") == expected_fence_scope,
          "HA multi-container fencing_scope must be %r for provider %r, got %r"
          % (expected_fence_scope, fence_provider, report.get("fencing_scope")))
    if "fencing_command_configured" in report:
        cmd_cfg = report.get("fencing_command_configured")
        check(isinstance(cmd_cfg, bool),
              "HA multi-container fencing_command_configured must be bool, got %r"
              % cmd_cfg)
        check(cmd_cfg is (fence_provider == "external_command"),
              "HA multi-container fencing_command_configured=%r inconsistent with provider %r"
              % (cmd_cfg, fence_provider))
    elif fence_provider == "external_command":
        fail("HA multi-container external_command report must record fencing_command_configured")
    topology = str(report.get("topology", "")).lower()
    for needle in ("single-docker-host", "isolated", "bridge", "no published host ports",
                   "not multi-host", "not production", "not stonith", "consensus"):
        check(needle in topology,
              "HA multi-container topology lost scope marker %r: %r"
              % (needle, report.get("topology")))
    gate = report.get("gate", {})
    check(isinstance(gate, dict), "HA multi-container gate block must be an object")
    check(gate.get("flag") == "--experimental-ha-multicontainer",
          "HA multi-container gate flag must be --experimental-ha-multicontainer, got %r"
          % gate.get("flag"))
    check(gate.get("default_exit_code") == 3,
          "HA multi-container gate must record default_exit_code=3, got %r"
          % gate.get("default_exit_code"))
    check(gate.get("live_flag_enabled") is True,
          "HA multi-container gate must report live_flag_enabled=true")
    check(gate.get("bounded_config") is True,
          "HA multi-container gate must report bounded_config=true")
    cfg = report.get("config", {})
    check(isinstance(cfg, dict), "HA multi-container config block must be an object")
    for key, lo, hi in (("timeout_seconds", 1, 600), ("lease_ms", 500, 60000),
                        ("renew_ms", 50, 10000), ("failure_timeout_ms", 100, 30000)):
        val = cfg.get(key)
        check(isinstance(val, int) and not isinstance(val, bool) and lo <= val <= hi,
              "HA multi-container config.%s must be bounded integer %d..%d, got %r"
              % (key, lo, hi, val))
    check(cfg.get("renew_ms") <= cfg.get("lease_ms"),
          "HA multi-container config.renew_ms must be <= lease_ms")
    check(cfg.get("bounded") is True,
          "HA multi-container config must record bounded=true")
    for key, lo, hi in (("probe_interval_ms", 50, 10000),
                        ("failure_threshold", 1, 10),
                        ("promote_timeout_ms", 100, 600000),
                        ("fencing_timeout_seconds", 1, 120)):
        if key in cfg:
            val = cfg.get(key)
            check(isinstance(val, int) and not isinstance(val, bool)
                  and lo <= val <= hi,
                  "HA multi-container config.%s must be bounded integer %d..%d, got %r"
                  % (key, lo, hi, val))
    if fence_provider == "external_command":
        check("fencing_timeout_seconds" in cfg,
              "HA multi-container external_command report must record config.fencing_timeout_seconds")
    rto_scope = str(cfg.get("rto_scope", "")).lower()
    check("single-docker-host" in rto_scope and "not production" in rto_scope,
          "HA multi-container config.rto_scope lost single-docker-host/not-production marker: %r"
          % cfg.get("rto_scope"))
    docker = report.get("docker", {})
    check(isinstance(docker, dict), "HA multi-container docker block must be an object")
    check(isinstance(docker.get("network"), str) and docker.get("network"),
          "HA multi-container docker.network must be non-empty")
    check(docker.get("network_driver") == "bridge",
          "HA multi-container docker.network_driver must be bridge, got %r"
          % docker.get("network_driver"))
    check(isinstance(docker.get("subnet"), str) and docker.get("subnet"),
          "HA multi-container docker.subnet must be non-empty")
    check(docker.get("published_host_ports") == [],
          "HA multi-container must not publish host ports, got %r"
          % docker.get("published_host_ports"))
    check(docker.get("server_user") == "postgres",
          "HA multi-container servers must run as postgres user, got %r"
          % docker.get("server_user"))
    check(docker.get("pgrust_bin_mount") == "read_only",
          "HA multi-container pgrust binary mount must be read_only")
    check(docker.get("single_docker_host") is True and docker.get("multi_host") is False,
          "HA multi-container docker scope must be single_docker_host=true multi_host=false")
    isolation = str(docker.get("container_isolation", "")).lower()
    for needle in ("separate containers", "pid", "network", "bridge"):
        check(needle in isolation,
              "HA multi-container container_isolation lost marker %r: %r"
              % (needle, docker.get("container_isolation")))
    containers = docker.get("containers", {})
    check(isinstance(containers, dict), "HA multi-container docker.containers must be an object")
    names = []
    for key in ("primary", "standby", "coordinator", "witness1", "witness2", "witness3"):
        val = containers.get(key)
        check(isinstance(val, str) and val, "HA multi-container docker.containers.%s invalid: %r" % (key, val))
        names.append(val)
    check(len(set(names)) == 6,
          "HA multi-container containers must have 6 distinct names, got %r" % names)
    ips = docker.get("container_ips", {})
    check(isinstance(ips, dict) and ips.get("primary") and ips.get("standby")
          and ips.get("primary") != ips.get("standby"),
          "HA multi-container primary/standby container IPs must be distinct: %r" % ips)
    volumes = docker.get("volumes")
    check(isinstance(volumes, list) and len(volumes) == 5
          and all(isinstance(v, str) and v for v in volumes)
          and len(set(volumes)) == 5,
          "HA multi-container must record 5 distinct container volumes, got %r" % volumes)
    check("postgresql" in str(report.get("pg_tools_version", "")).lower()
          and "18" in str(report.get("pg_tools_version", "")),
          "HA multi-container must record official PG18 tools version: %r"
          % report.get("pg_tools_version"))
    check("pgrust" in str(report.get("pgrust_version", "")).lower(),
          "HA multi-container must record pgrust version: %r" % report.get("pgrust_version"))
    check("pgrust" in str(report.get("pgrust_initdb_version", "")).lower(),
          "HA multi-container must record pgrust initdb version: %r"
          % report.get("pgrust_initdb_version"))
    witnesses = report.get("witnesses", {})
    check(isinstance(witnesses, dict), "HA multi-container witnesses block must be an object")
    check(witnesses.get("voters") == 3 and witnesses.get("majority") == 2,
          "HA multi-container witnesses voters/majority must be 3/2, got %r/%r"
          % (witnesses.get("voters"), witnesses.get("majority")))
    check(witnesses.get("model") == "3-independent-container-perl-tcp-witnesses",
          "HA multi-container witnesses model changed: %r" % witnesses.get("model"))
    wport = witnesses.get("port")
    check(isinstance(wport, int) and not isinstance(wport, bool)
          and 1024 <= wport <= 65535 and wport != 5432,
          "HA multi-container witnesses.port invalid: %r" % wport)
    check(witnesses.get("persistent_state_volumes") is True,
          "HA multi-container witnesses must use persistent state volumes")
    lease = report.get("lease", {})
    check(isinstance(lease, dict), "HA multi-container lease block must be an object")
    check(lease.get("voters") == 3 and lease.get("majority") == 2,
          "HA multi-container lease voters/majority must be 3/2, got %r/%r"
          % (lease.get("voters"), lease.get("majority")))
    check(lease.get("model") == "container-perl-tcp-witness-simulation",
          "HA multi-container lease model changed: %r" % lease.get("model"))
    for field, expected in (("initial_epoch", 1), ("new_epoch", 2),
                            ("minority_attempt_epoch", 3), ("stale_epoch", 1),
                            ("fence_failure_attempt_epoch", 4)):
        check(lease.get(field) == expected,
              "HA multi-container lease.%s must be %r, got %r"
              % (field, expected, lease.get(field)))
    check(lease.get("epochs_monotonic") is True,
          "HA multi-container lease.epochs_monotonic must be true")
    initial = lease.get("initial", {})
    check(isinstance(initial, dict) and initial.get("epoch") == 1
          and initial.get("candidate") == "primary"
          and initial.get("grants") == 3 and initial.get("available") == 3
          and initial.get("votes_required") == 2
          and initial.get("majority") is True and initial.get("granted") is True,
          "HA multi-container lease.initial invalid: %r" % initial)
    loop = lease.get("renewal_loop", {})
    check(isinstance(loop, dict) and loop.get("enabled") is True
          and loop.get("stopped") is True
          and isinstance(loop.get("healthy_renewals"), int)
          and not isinstance(loop.get("healthy_renewals"), bool)
          and loop.get("healthy_renewals") >= 2
          and loop.get("renew_interval_ms") == cfg.get("renew_ms")
          and isinstance(loop.get("last_good_ms"), int) and loop.get("last_good_ms") > 0,
          "HA multi-container lease.renewal_loop invalid: %r" % loop)
    healthy = lease.get("healthy_renewal", {})
    check(isinstance(healthy, dict) and healthy.get("epoch") == 1
          and healthy.get("candidate") == "primary"
          and (healthy.get("grants") or 0) >= 2
          and healthy.get("votes_required") == 2
          and healthy.get("majority") is True and healthy.get("granted") is True,
          "HA multi-container lease.healthy_renewal invalid: %r" % healthy)
    posq = lease.get("positive_promotion_quorum", {})
    check(isinstance(posq, dict) and posq.get("epoch") == 2
          and posq.get("candidate") == "standby"
          and (posq.get("grants") or 0) >= 2 and (posq.get("grants") or 0) <= 3
          and posq.get("votes_required") == 2
          and posq.get("majority") is True and posq.get("granted") is True,
          "HA multi-container lease.positive_promotion_quorum invalid: %r" % posq)
    mren = lease.get("minority_renewal", {})
    check(isinstance(mren, dict) and mren.get("epoch") == 2
          and mren.get("candidate") == "standby"
          and mren.get("grants") == 1 and mren.get("available") == 1
          and mren.get("votes_required") == 2
          and mren.get("majority") is False and mren.get("granted") is False
          and mren.get("refusal_code") == "NO_MAJORITY"
          and bool(mren.get("refusal_reason")),
          "HA multi-container lease.minority_renewal invalid: %r" % mren)
    mpro = lease.get("minority_promotion_attempt", {})
    check(isinstance(mpro, dict) and mpro.get("epoch") == 3
          and mpro.get("candidate") == "primary"
          and mpro.get("grants") == 1 and mpro.get("votes_required") == 2
          and mpro.get("majority") is False and mpro.get("granted") is False
          and mpro.get("refusal_code") == "NO_MAJORITY"
          and bool(mpro.get("refusal_reason")),
          "HA multi-container lease.minority_promotion_attempt invalid: %r" % mpro)
    stale = lease.get("stale_epoch_promotion_attempt", {})
    check(isinstance(stale, dict) and stale.get("epoch") == 1
          and stale.get("candidate") == "standby"
          and stale.get("grants") == 0 and stale.get("votes_required") == 2
          and stale.get("majority") is False and stale.get("granted") is False
          and stale.get("refusal_code") == "STALE_EPOCH"
          and bool(stale.get("refusal_reason")),
          "HA multi-container lease.stale_epoch_promotion_attempt invalid: %r" % stale)
    ffq = lease.get("fence_failure_quorum", {})
    check(isinstance(ffq, dict) and ffq.get("epoch") == 4
          and ffq.get("candidate") == "primary"
          and ffq.get("grants") == 3 and ffq.get("votes_required") == 2
          and ffq.get("majority") is True and ffq.get("granted") is True,
          "HA multi-container lease.fence_failure_quorum invalid: %r" % ffq)
    votes = report.get("quorum_votes", [])
    check(isinstance(votes, list) and len(votes) >= 21,
          "HA multi-container quorum_votes must record >=21 votes, got %r"
          % (len(votes) if isinstance(votes, list) else type(votes).__name__))
    by_scenario = {}
    for vote in votes:
        check(isinstance(vote, dict), "HA multi-container vote must be an object")
        for field in ("scenario", "epoch", "candidate", "witness", "port",
                      "decision", "code", "response"):
            check(field in vote, "HA multi-container vote missing %s: %r" % (field, vote))
        check(vote.get("decision") in ("GRANTED", "REFUSED", "UNAVAILABLE"),
              "HA multi-container vote decision invalid: %r" % vote.get("decision"))
        check(vote.get("witness") in ("w1", "w2", "w3"),
              "HA multi-container vote witness invalid: %r" % vote.get("witness"))
        check(vote.get("port") == wport,
              "HA multi-container vote port must match witnesses.port, got %r" % vote.get("port"))
        by_scenario.setdefault(vote.get("scenario"), []).append(vote)
    expected_counts = {
        "initial_lease": 3,
        "primary_renewal_healthy": None,
        "positive_promotion_quorum": 3,
        "minority_renewal": 3,
        "minority_promotion": 3,
        "stale_epoch_promotion": 3,
        "fence_failure_quorum": 3,
    }
    for scenario, count in expected_counts.items():
        entries = by_scenario.get(scenario, [])
        if count is None:
            check(len(entries) >= 3 and len(entries) % 3 == 0,
                  "HA multi-container vote scenario %s must record full 3-witness renewals, got %d"
                  % (scenario, len(entries)))
        else:
            check(len(entries) == count,
                  "HA multi-container vote scenario %s must record %d witness votes, got %d"
                  % (scenario, count, len(entries)))
    check(all(v.get("decision") == "GRANTED" and v.get("epoch") == 1
              and v.get("candidate") == "primary" for v in by_scenario["initial_lease"]),
          "HA multi-container initial_lease votes must all be epoch 1 primary GRANTED")
    check(all(v.get("decision") == "GRANTED" and v.get("epoch") == 1
              and v.get("candidate") == "primary"
              for v in by_scenario["primary_renewal_healthy"]),
          "HA multi-container primary_renewal_healthy votes must all be epoch 1 primary GRANTED")
    check(all(v.get("decision") == "GRANTED" and v.get("epoch") == 2
              and v.get("candidate") == "standby"
              for v in by_scenario["positive_promotion_quorum"]),
          "HA multi-container positive_promotion_quorum votes must all be epoch 2 standby GRANTED")
    for scenario, epoch, candidate in (("minority_renewal", 2, "standby"),
                                       ("minority_promotion", 3, "primary")):
        ev = by_scenario[scenario]
        check(all(v.get("epoch") == epoch and v.get("candidate") == candidate for v in ev)
              and sum(1 for v in ev if v.get("decision") == "GRANTED") == 1
              and sum(1 for v in ev if v.get("decision") == "UNAVAILABLE") == 2,
              "HA multi-container %s votes must be 1 GRANTED + 2 UNAVAILABLE" % scenario)
    sv = by_scenario["stale_epoch_promotion"]
    check(all(v.get("epoch") == 1 and v.get("candidate") == "standby"
              and v.get("decision") == "REFUSED" and v.get("code") == "STALE_EPOCH"
              for v in sv),
          "HA multi-container stale_epoch_promotion votes must all be REFUSED STALE_EPOCH")
    check(all(v.get("epoch") == 4 and v.get("candidate") == "primary"
              and v.get("decision") == "GRANTED"
              for v in by_scenario["fence_failure_quorum"]),
          "HA multi-container fence_failure_quorum votes must all be epoch 4 primary GRANTED")
    sm = report.get("state_machine", {})
    check(isinstance(sm, dict), "HA multi-container state_machine block must be an object")
    check(sm.get("name") == "experimental_multicontainer_failover_state_machine",
          "HA multi-container state_machine.name unexpected: %r" % sm.get("name"))
    check(sm.get("states") == ["STABLE", "SUSPECT", "FENCING", "PROMOTING", "REJOIN"],
          "HA multi-container state_machine.states changed: %r" % sm.get("states"))
    check(sm.get("terminal_refusal_state") == "REFUSED",
          "HA multi-container terminal refusal state must be REFUSED")
    check(sm.get("bounded") is True, "HA multi-container state_machine must be bounded")
    transitions = sm.get("transitions", [])
    check(isinstance(transitions, list) and transitions,
          "HA multi-container state_machine.transitions must be non-empty")
    check(sm.get("transition_count") == len(transitions),
          "HA multi-container transition_count must match transitions length")
    for entry in transitions:
        check(isinstance(entry, dict), "HA multi-container transition must be an object")
        for field in ("scenario", "from", "to", "reason", "at_ms", "elapsed_ms"):
            check(field in entry, "HA multi-container transition missing %s: %r" % (field, entry))
        check(entry.get("from") in ("STABLE", "SUSPECT", "FENCING", "PROMOTING", "REJOIN", "REFUSED"),
              "HA multi-container transition.from invalid: %r" % entry.get("from"))
        check(entry.get("to") in ("STABLE", "SUSPECT", "FENCING", "PROMOTING", "REJOIN", "REFUSED"),
              "HA multi-container transition.to invalid: %r" % entry.get("to"))
        for field in ("at_ms", "elapsed_ms"):
            val = entry.get(field)
            check(isinstance(val, int) and not isinstance(val, bool) and val >= 0,
                  "HA multi-container transition.%s invalid: %r" % (field, val))
    pos = _require_transition_sequence(
        transitions, "positive_auto_failover",
        [("STABLE", "SUSPECT"), ("SUSPECT", "FENCING"),
         ("FENCING", "PROMOTING"), ("PROMOTING", "REJOIN"), ("REJOIN", "STABLE")])
    check(all(t.get("to") != "REFUSED" for t in pos),
          "HA multi-container positive scenario must not enter REFUSED")
    pos_suspect = [t for t in pos if t.get("to") == "SUSPECT"][0]
    check("sql_probe" in str(pos_suspect.get("reason", "")).lower()
          and "lease" in str(pos_suspect.get("reason", "")).lower(),
          "HA multi-container positive SUSPECT reason must cite sql probe + lease: %r"
          % pos_suspect.get("reason"))
    pos_fence = [t for t in pos if t.get("from") == "SUSPECT" and t.get("to") == "FENCING"][0]
    pos_fence_reason = str(pos_fence.get("reason", ""))
    check("quorum_majority=true" in pos_fence_reason
          and fence_provider in pos_fence_reason,
          "HA multi-container positive FENCING transition must cite quorum_majority + %s: %r"
          % (fence_provider, pos_fence.get("reason")))
    if fence_provider == "external_command":
        check("command redacted" in pos_fence_reason.lower(),
              "HA multi-container external FENCING transition must note redacted command: %r"
              % pos_fence.get("reason"))
    pos_promote = [t for t in pos if t.get("from") == "FENCING" and t.get("to") == "PROMOTING"][0]
    check("fence_confirmed=true" in str(pos_promote.get("reason", "")),
          "HA multi-container positive promotion transition must require fence_confirmed=true: %r"
          % pos_promote.get("reason"))
    pos_rejoin = [t for t in pos if t.get("from") == "PROMOTING" and t.get("to") == "REJOIN"][0]
    check("promotion_performed=true" in str(pos_rejoin.get("reason", "")),
          "HA multi-container REJOIN transition must follow promotion_performed=true: %r"
          % pos_rejoin.get("reason"))
    pos_stable = [t for t in pos if t.get("to") == "STABLE"][0]
    check("rejoin_complete=true" in str(pos_stable.get("reason", "")),
          "HA multi-container final STABLE transition must cite rejoin_complete=true: %r"
          % pos_stable.get("reason"))
    neg = _require_transition_sequence(
        transitions, "negative_minority",
        [("STABLE", "SUSPECT"), ("SUSPECT", "REFUSED")])
    check(all(t.get("to") not in ("FENCING", "PROMOTING") for t in neg),
          "HA multi-container negative minority must not fence/promote")
    neg_ref = [t for t in neg if t.get("to") == "REFUSED"][0]
    check("NO_MAJORITY" in str(neg_ref.get("reason", "")),
          "HA multi-container negative minority refusal must cite NO_MAJORITY: %r"
          % neg_ref.get("reason"))
    negf = _require_transition_sequence(
        transitions, "negative_fence_failure",
        [("STABLE", "SUSPECT"), ("SUSPECT", "FENCING"), ("FENCING", "REFUSED")])
    check(all(t.get("to") != "PROMOTING" for t in negf),
          "HA multi-container negative fence failure must not enter PROMOTING")
    negf_ref = [t for t in negf if t.get("to") == "REFUSED"][0]
    check("FENCE_UNCONFIRMED" in str(negf_ref.get("reason", "")),
          "HA multi-container negative fence refusal must cite FENCE_UNCONFIRMED: %r"
          % negf_ref.get("reason"))
    fd = report.get("failure_detection", {})
    check(isinstance(fd, dict), "HA multi-container failure_detection must be an object")
    fd_model = str(fd.get("model", "")).lower()
    check("bounded" in fd_model and "disposable" in fd_model,
          "HA multi-container failure_detection.model must be bounded/disposable: %r"
          % fd.get("model"))
    probes = fd.get("probes", [])
    check(isinstance(probes, list), "HA multi-container failure_detection.probes must be a list")
    for probe in ("primary_sql_bounded", "primary_container_network_state",
                  "lease_renewal_majority", "lease_expiry", "sync_standby_state",
                  "container_running_state"):
        check(probe in probes, "HA multi-container failure_detection missing probe %r" % probe)
    fdp = fd.get("positive", {})
    check(isinstance(fdp, dict) and fdp.get("detected") is True,
          "HA multi-container failure_detection.positive must record detected=true")
    probe_str = str(fdp.get("primary_sql_probe", ""))
    check(probe_str == "timeout" or probe_str.startswith("failed_rc=")
          or probe_str.startswith("connection_refused_rc="),
          "HA multi-container positive SQL probe must show bounded failure: %r" % probe_str)
    check(fdp.get("lease_expired") is True and fdp.get("replication_sync") is False,
          "HA multi-container positive detection must record lease_expired=true replication_sync=false")
    check(fdp.get("failure_timeout_ms") == cfg.get("failure_timeout_ms"),
          "HA multi-container failure_detection failure_timeout_ms must match config")
    for key in ("failure_threshold", "probe_interval_ms"):
        if key in fdp:
            check(fdp.get(key) == cfg.get(key),
                  "HA multi-container failure_detection.positive.%s must match config" % key)
    if "consecutive_failed_probes" in fdp:
        val = fdp.get("consecutive_failed_probes")
        check(isinstance(val, int) and not isinstance(val, bool) and val >= 1,
              "HA multi-container consecutive_failed_probes must be >=1 int: %r" % val)
        if "failure_threshold" in cfg:
            check(val >= cfg.get("failure_threshold"),
                  "HA multi-container consecutive_failed_probes must reach failure_threshold")
    check("sql" in str(fdp.get("signal", "")).lower()
          and "lease" in str(fdp.get("signal", "")).lower(),
          "HA multi-container positive failure signal must cite SQL probe + lease: %r"
          % fdp.get("signal"))
    fdm = fd.get("minority", {})
    check(isinstance(fdm, dict) and fdm.get("detected") is True
          and "lease" in str(fdm.get("signal", "")).lower()
          and "NO_MAJORITY" in str(fdm.get("signal", ""))
          and fdm.get("lease_grants") == 1
          and fdm.get("refusal_code") == "NO_MAJORITY",
          "HA multi-container failure_detection.minority invalid: %r" % fdm)
    fdf = fd.get("fence_failure", {})
    check(isinstance(fdf, dict) and fdf.get("detected") is True
          and "fence" in str(fdf.get("signal", "")).lower()
          and "sql" in str(fdf.get("signal", "")).lower()
          and fdf.get("fence_injected_failure") is True,
          "HA multi-container failure_detection.fence_failure invalid: %r" % fdf)
    for field in ("failure_injected_at_ms", "detected_at_ms"):
        val = fdf.get(field)
        check(isinstance(val, int) and not isinstance(val, bool) and val > 0,
              "HA multi-container failure_detection.fence_failure.%s invalid: %r" % (field, val))
    check(fdf.get("detected_at_ms") >= fdf.get("failure_injected_at_ms"),
          "HA multi-container negative fence detection must follow injection")
    fence = report.get("fence", {})
    check(isinstance(fence, dict), "HA multi-container fence block must be an object")
    fence_block_provider = fence.get("provider", "container_stop")
    check(fence_block_provider == fence_provider,
          "HA multi-container fence.provider %r must match report fencing_provider %r"
          % (fence_block_provider, fence_provider))
    check(fence.get("kind") == fence_provider,
          "HA multi-container fence.kind must be %r, got %r"
          % (fence_provider, fence.get("kind")))
    if fence_provider == "container_stop":
        check(fence.get("scope") == "local_docker_daemon",
              "HA multi-container fence.scope must be local_docker_daemon, got %r" % fence.get("scope"))
        check(fence.get("policy") == "automatic-container-stop",
              "HA multi-container fence.policy must be automatic-container-stop")
        action = str(fence.get("action", ""))
        check("docker stop" in action and "container" in action,
              "HA multi-container fence action must be docker stop container: %r" % action)
        cm = str(fence.get("confirmation_method", "")).lower()
        check("docker inspect" in cm and "state.running=false" in cm and "write probe" in cm,
              "HA multi-container fence confirmation_method invalid: %r"
              % fence.get("confirmation_method"))
        check(fence.get("container_running_before") is True
              and fence.get("container_running_after") is False,
              "HA multi-container fence container running state invalid: %r -> %r"
              % (fence.get("container_running_before"), fence.get("container_running_after")))
        check(fence.get("exit_code") == "0",
              "HA multi-container fence exit_code must be 0, got %r" % fence.get("exit_code"))
    else:
        check(fence.get("scope") == "operator_supplied_external_command",
              "HA multi-container external fence.scope must be operator_supplied_external_command, got %r"
              % fence.get("scope"))
        check(fence.get("policy") == "automatic-external-command",
              "HA multi-container external fence.policy must be automatic-external-command")
        action = str(fence.get("action", ""))
        check("external" in action.lower() and "redacted" in action.lower()
              and "PGRUST_FENCE_NODE" in action and "PGRUST_FENCE_TARGET" in action,
              "HA multi-container external fence action must document redacted env contract: %r"
              % action)
        check(fence.get("command_configured") is True,
              "HA multi-container external fence must record command_configured=true")
        check(fence.get("confirmation_method") ==
              "external fencing command exit 0 within timeout + bounded write probe rejected",
              "HA multi-container external fence confirmation_method invalid: %r"
              % fence.get("confirmation_method"))
        check(fence.get("result") == "confirmed" and fence.get("timed_out") is False,
              "HA multi-container external fence must record result=confirmed timed_out=false: %r"
              % fence)
        check(fence.get("exit_code") == "0",
              "HA multi-container external fence exit_code must be 0, got %r"
              % fence.get("exit_code"))
        to_val = fence.get("timeout_seconds")
        check(isinstance(to_val, int) and not isinstance(to_val, bool)
              and 1 <= to_val <= 120 and to_val == cfg.get("fencing_timeout_seconds"),
              "HA multi-container external fence timeout_seconds invalid/mismatch: %r"
              % to_val)
        check(isinstance(fence.get("container_running_before"), bool)
              and isinstance(fence.get("container_running_after"), bool),
              "HA multi-container external fence container running state must be bool: %r -> %r"
              % (fence.get("container_running_before"), fence.get("container_running_after")))
    check(fence.get("attempted") is True and fence.get("performed") is True
          and fence.get("confirmed") is True,
          "HA multi-container fence must record attempted+performed+confirmed")
    if fence_provider == "external_command":
        check(fence.get("evidence_captured") is True,
              "HA multi-container external fence must record evidence_captured=true")
        excerpt = fence.get("output_excerpt")
        check(isinstance(excerpt, str) and len(excerpt.encode("utf-8")) <= 1280,
              "HA multi-container external fence output_excerpt must be bounded string: %r"
              % excerpt)
        durations = fence.get("durations_ms")
        check(isinstance(durations, int) and not isinstance(durations, bool) and durations >= 0,
              "HA multi-container external fence durations_ms invalid: %r" % durations)
        check(fence.get("timed_out") is False,
              "HA multi-container external fence positive result must not time out")
    check(fence.get("before_promotion") is True
          and fence.get("fence_confirmed_before_promotion") is True,
          "HA multi-container fence must be confirmed before promotion")
    check(bool(fence.get("post_fence_write_probe"))
          and fence.get("old_primary_accepted_write_after_fence") is False,
          "HA multi-container fenced old primary must reject post-fence write probe")
    check(bool(fence.get("post_promotion_write_probe"))
          and fence.get("old_primary_accepted_write_after_promotion") is False,
          "HA multi-container fenced old primary must reject post-promotion write probe")
    promo = report.get("promotion", {})
    check(isinstance(promo, dict), "HA multi-container promotion block must be an object")
    check(promo.get("allowed") is True and promo.get("performed") is True,
          "HA multi-container promotion must record allowed+performed")
    allowed_reason = str(promo.get("allowed_reason", "")).lower()
    check("majority" in allowed_reason and fence_provider in allowed_reason
          and "confirmed" in allowed_reason and "before promote" in allowed_reason,
          "HA multi-container promotion.allowed_reason must cite majority+%s fence before promote: %r"
          % (fence_provider, promo.get("allowed_reason")))
    check(promo.get("pg_promote_result") == "t",
          "HA multi-container pg_promote_result must be t, got %r"
          % promo.get("pg_promote_result"))
    check(promo.get("fence_before_promote") is True
          and promo.get("fence_confirmed_before_promote") is True,
          "HA multi-container promotion must require confirmed fence before promote")
    check(promo.get("quorum_majority") is True and promo.get("quorum_epoch") == 2,
          "HA multi-container promotion must record epoch 2 majority")
    check(promo.get("automatic_failover") is True,
          "HA multi-container promotion must record automatic_failover=true")
    check(promo.get("refused_minority") is True
          and promo.get("refused_minority_reason") == "NO_MAJORITY",
          "HA multi-container promotion must record minority NO_MAJORITY refusal")
    check(promo.get("refused_fence_unconfirmed") is True
          and promo.get("refused_fence_unconfirmed_reason") == "FENCE_UNCONFIRMED",
          "HA multi-container promotion must record fence-unconfirmed refusal")
    check(promo.get("refused_stale_epoch") is True
          and promo.get("refused_stale_epoch_reason") == "STALE_EPOCH",
          "HA multi-container promotion must record stale-epoch refusal")
    check(promo.get("refused_attempt_created_timeline") is False,
          "HA multi-container refused attempts must not create a timeline")
    check(promo.get("copied_sync_names") == "s1"
          and promo.get("copied_sync_names_cleared") is True,
          "HA multi-container promoted node must inherit+clear copied sync names")
    check(promo.get("post_promote_rows") == "904",
          "HA multi-container post_promote_rows must be 904")
    check(report.get("old_timeline") == 1 and report.get("new_timeline") == 2
          and report.get("timeline_bumped") is True,
          "HA multi-container timeline must bump 1 -> 2, got %r -> %r"
          % (report.get("old_timeline"), report.get("new_timeline")))
    check(report.get("acked_rows") == "900,901",
          "HA multi-container acked_rows must be 900,901, got %r" % report.get("acked_rows"))
    check(bool(report.get("acked_checksum")),
          "HA multi-container must record acked_checksum")
    check(report.get("local_only_rows") == "902",
          "HA multi-container local_only_rows must be 902, got %r"
          % report.get("local_only_rows"))
    check(report.get("unacked_rows") == "",
          "HA multi-container unacked_rows must be empty (no unacked commit), got %r"
          % report.get("unacked_rows"))
    check(report.get("acked_rows_preserved") is True
          and report.get("local_only_absent_on_promoted") is True
          and report.get("no_dual_writable_rows") is True,
          "HA multi-container must preserve acked rows, exclude local-only row, prove no dual-writable rows")
    unacked = report.get("unacked_sync_attempt", {})
    check(isinstance(unacked, dict), "HA multi-container unacked_sync_attempt must be an object")
    check(unacked.get("row") == 903 and unacked.get("wait_event") == "SyncRep"
          and unacked.get("timed_out") is True and unacked.get("committed") is False
          and unacked.get("no_silent_ack") is True and bool(unacked.get("output")),
          "HA multi-container unacked sync attempt must prove SyncRep wait + no silent ack: %r"
          % unacked)
    blocked = report.get("blocked_sync", {})
    check(isinstance(blocked, dict) and blocked.get("wait_event") == "SyncRep"
          and blocked.get("unacked_row") == 903
          and blocked.get("timeout_without_sync_ack") is True
          and blocked.get("committed_after_timeout") is False
          and blocked.get("local_only_row") == 902
          and blocked.get("local_commit_after_partition") is True,
          "HA multi-container blocked_sync characterization invalid: %r" % blocked)
    st = report.get("syncrep_timeout")
    check(isinstance(st, dict), "HA multi-container syncrep_timeout block must be an object")
    if not isinstance(st, dict):
        st = {}
    check(st.get("status") == "PASS",
          "HA multi-container syncrep_timeout.status must be PASS, got %r" % st.get("status"))
    scenario = str(st.get("scenario", "")).lower()
    check("sync" in scenario and "timeout" in scenario and "cancel" in scenario,
          "HA multi-container syncrep_timeout.scenario must cite sync timeout/cancel: %r"
          % st.get("scenario"))
    check(st.get("standby_partitioned") is True,
          "HA multi-container syncrep_timeout must record standby_partitioned=true")
    check(isinstance(st.get("standby_container"), str) and st.get("standby_container"),
          "HA multi-container syncrep_timeout.standby_container must be non-empty")
    check(st.get("c_contract_verified") is True,
          "HA multi-container syncrep_timeout must record c_contract_verified=true")
    check(st.get("statement_timeout_commit_ignored") is True,
          "HA multi-container syncrep_timeout must record statement_timeout_commit_ignored=true")
    nsc = st.get("normal_sync_commit", {})
    check(isinstance(nsc, dict), "HA multi-container syncrep_timeout.normal_sync_commit must be an object")
    if not isinstance(nsc, dict):
        nsc = {}
    check(nsc.get("row") == 920 and nsc.get("statement_timeout_ms") == 500,
          "HA multi-container syncrep_timeout normal commit row/timeout invalid: %r" % nsc)
    observed = nsc.get("observed_ms")
    check(isinstance(observed, int) and not isinstance(observed, bool)
          and 1000 <= observed <= 10000,
          "HA multi-container syncrep_timeout normal commit observed_ms must show timeout ignored (>1s): %r"
          % observed)
    check(nsc.get("timeout_ignored") is True and nsc.get("alive_after_1200ms") is True,
          "HA multi-container syncrep_timeout normal commit must prove timeout ignored while blocked: %r"
          % nsc)
    check(nsc.get("wait_event") == "SyncRep",
          "HA multi-container syncrep_timeout normal commit must wait on SyncRep: %r"
          % nsc.get("wait_event"))
    check(nsc.get("row_committed_before_release") is False,
          "HA multi-container syncrep_timeout normal commit must not commit before release: %r"
          % nsc.get("row_committed_before_release"))
    check(nsc.get("release") == "pg_cancel_backend" and nsc.get("release_rc") == 0,
          "HA multi-container syncrep_timeout normal commit release must be pg_cancel_backend rc=0: %r"
          % nsc)
    rel_ms = nsc.get("release_elapsed_ms")
    check(isinstance(rel_ms, int) and not isinstance(rel_ms, bool) and 0 <= rel_ms <= 5000,
          "HA multi-container syncrep_timeout normal commit release_elapsed_ms invalid: %r" % rel_ms)
    check(nsc.get("warning") is True and nsc.get("local_commit") is True,
          "HA multi-container syncrep_timeout normal commit cancel must warn + commit locally: %r"
          % nsc)
    cp = st.get("commit_prepared", {})
    check(isinstance(cp, dict), "HA multi-container syncrep_timeout.commit_prepared must be an object")
    if not isinstance(cp, dict):
        cp = {}
    iters = cp.get("iterations")
    check(isinstance(iters, int) and not isinstance(iters, bool) and 5 <= iters <= 8,
          "HA multi-container syncrep_timeout COMMIT PREPARED iterations must be 5..8, got %r"
          % iters)
    sav = cp.get("big_savepoints")
    check(isinstance(sav, int) and not isinstance(sav, bool) and sav >= 4000,
          "HA multi-container syncrep_timeout big_savepoints must be >=4000, got %r" % sav)
    check(cp.get("statement_timeout_ms") == 1,
          "HA multi-container syncrep_timeout COMMIT PREPARED statement_timeout_ms must be 1")
    check(cp.get("all_rc_zero") is True and cp.get("all_warning") is True
          and cp.get("all_local_commit") is True,
          "HA multi-container syncrep_timeout COMMIT PREPARED iterations must all rc=0 warning+local commit: %r"
          % cp)
    check(cp.get("hang_detected") is False,
          "HA multi-container syncrep_timeout must reject detected COMMIT PREPARED hang")
    dmin, dmax = cp.get("duration_min_ms"), cp.get("duration_max_ms")
    check(isinstance(dmin, int) and not isinstance(dmin, bool)
          and isinstance(dmax, int) and not isinstance(dmax, bool)
          and 0 < dmin <= dmax <= 2500,
          "HA multi-container syncrep_timeout COMMIT PREPARED durations must be bounded 0<min<=max<=2500: %r/%r"
          % (dmin, dmax))
    check(cp.get("waiters_final") == 0 and cp.get("prepared_final") == 0,
          "HA multi-container syncrep_timeout COMMIT PREPARED must leave waiters_final=0 prepared_final=0: %r"
          % cp)
    cp500 = cp.get("normal_500ms", {})
    check(isinstance(cp500, dict), "HA multi-container syncrep_timeout commit_prepared.normal_500ms must be an object")
    if not isinstance(cp500, dict):
        cp500 = {}
    e500 = cp500.get("elapsed_ms")
    check(cp500.get("rc") == 0 and isinstance(e500, int) and not isinstance(e500, bool)
          and 400 <= e500 <= 3000,
          "HA multi-container syncrep_timeout COMMIT PREPARED 500ms rc/elapsed invalid: %r" % cp500)
    check(cp500.get("warning") is True and cp500.get("local_commit") is True
          and cp500.get("prepared_left") == 0,
          "HA multi-container syncrep_timeout COMMIT PREPARED 500ms must warn+commit locally+consume prepared: %r"
          % cp500)
    cancel = st.get("cancel", {})
    check(isinstance(cancel, dict), "HA multi-container syncrep_timeout.cancel must be an object")
    if not isinstance(cancel, dict):
        cancel = {}
    ce = cancel.get("elapsed_ms")
    check(cancel.get("row") == 927 and cancel.get("wait_event") == "SyncRep"
          and cancel.get("rc") == 0 and isinstance(ce, int) and not isinstance(ce, bool)
          and 0 <= ce <= 3000,
          "HA multi-container syncrep_timeout.cancel row/wait/rc/elapsed invalid: %r" % cancel)
    check(cancel.get("warning") is True and cancel.get("local_commit") is True,
          "HA multi-container syncrep_timeout.cancel must warn+commit locally: %r" % cancel)
    term = st.get("terminate", {})
    check(isinstance(term, dict), "HA multi-container syncrep_timeout.terminate must be an object")
    if not isinstance(term, dict):
        term = {}
    trc = term.get("rc")
    te = term.get("elapsed_ms")
    check(term.get("row") == 928 and term.get("wait_event") == "SyncRep"
          and isinstance(trc, int) and not isinstance(trc, bool) and trc != 0
          and isinstance(te, int) and not isinstance(te, bool) and 0 <= te <= 3000,
          "HA multi-container syncrep_timeout.terminate row/wait/rc/elapsed invalid: %r" % term)
    check(term.get("warning") is True and term.get("local_commit") is True
          and term.get("backend_gone") is True and term.get("connection_lost") is True,
          "HA multi-container syncrep_timeout.terminate must warn+local commit+backend gone+connection lost: %r"
          % term)
    disc = st.get("client_disconnect", {})
    check(isinstance(disc, dict), "HA multi-container syncrep_timeout.client_disconnect must be an object")
    if not isinstance(disc, dict):
        disc = {}
    check(disc.get("row") == 929 and disc.get("wait_event") == "SyncRep"
          and disc.get("backend_still_waiting") is True
          and disc.get("replicated_after_resume") is True,
          "HA multi-container syncrep_timeout.client_disconnect invalid: %r" % disc)
    check(st.get("primary_rows_before_resume") == 9
          and st.get("standby_rows_before_resume") == 0,
          "HA multi-container syncrep_timeout pre-resume local-only row state invalid: primary=%r standby=%r"
          % (st.get("primary_rows_before_resume"), st.get("standby_rows_before_resume")))
    check(st.get("restored") is True and st.get("replication_resumed") is True,
          "HA multi-container syncrep_timeout must restore network and resume replication")
    check(st.get("post_resume_sync_row") == 930 and st.get("post_resume_sync_ok") is True,
          "HA multi-container syncrep_timeout must prove post-resume healthy sync row 930")
    check(st.get("rows") == "920,921,922,923,924,925,926,927,928,929",
          "HA multi-container syncrep_timeout rows changed: %r" % st.get("rows"))
    rows_ck = str(st.get("rows_checksum", ""))
    check(rows_ck.startswith("10:") and len(rows_ck) == 35
          and all(c in "0123456789abcdef" for c in rows_ck[3:]),
          "HA multi-container syncrep_timeout rows_checksum must be 10:<md5>: %r" % rows_ck)
    pck = st.get("primary_checksum")
    sck = st.get("standby_checksum")
    check(isinstance(pck, str) and pck and pck == sck
          and st.get("checksums_match") is True,
          "HA multi-container syncrep_timeout primary/standby checksums must match: %r/%r"
          % (pck, sck))
    check(st.get("waiters_final") == 0 and st.get("prepared_final") == 0,
          "HA multi-container syncrep_timeout final waiters/prepared must be 0: %r/%r"
          % (st.get("waiters_final"), st.get("prepared_final")))
    check(st.get("no_silent_sync_ack") is True,
          "HA multi-container syncrep_timeout must prove no silent sync ack")
    nm = report.get("negative_minority", {})
    check(isinstance(nm, dict), "HA multi-container negative_minority must be an object")
    check(nm.get("injected") is True and bool(nm.get("scenario")),
          "HA multi-container negative_minority must record injected scenario")
    check("lease" in str(nm.get("failure_signal", "")).lower()
          and "NO_MAJORITY" in str(nm.get("failure_signal", ""))
          and "witness" in str(nm.get("failure_signal", "")).lower(),
          "HA multi-container negative_minority failure_signal invalid: %r"
          % nm.get("failure_signal"))
    check(nm.get("refused") is True and nm.get("refusal_code") == "NO_MAJORITY",
          "HA multi-container negative_minority must refuse NO_MAJORITY")
    check(nm.get("grants") == 1 and nm.get("votes_required") == 2,
          "HA multi-container negative_minority grants/required mismatch: %r" % nm)
    check(nm.get("fence_attempted") is False and nm.get("fence_not_attempted") is True
          and nm.get("promotion_attempted") is False
          and nm.get("promotion_not_attempted") is True,
          "HA multi-container negative_minority must prove no fence/promotion attempt")
    check(nm.get("standby_in_recovery") is True and nm.get("timeline_unchanged") is True,
          "HA multi-container negative_minority must prove standby in recovery + timeline unchanged")
    check(nm.get("stale_epoch_refused") is True
          and nm.get("stale_epoch_code") == "STALE_EPOCH"
          and nm.get("stale_epoch_grants") == 0
          and nm.get("stale_epoch_timeline_unchanged") is True
          and nm.get("stale_epoch_standby_in_recovery") is True,
          "HA multi-container stale epoch refusal invalid: %r" % nm)
    nf = report.get("negative_fence_failure", {})
    check(isinstance(nf, dict), "HA multi-container negative_fence_failure must be an object")
    check(nf.get("injected") is True and bool(nf.get("scenario")),
          "HA multi-container negative_fence_failure must record injected scenario")
    nf_signal = str(nf.get("failure_signal", "")).lower()
    check("sql" in nf_signal and "fence" in nf_signal and fence_provider in nf_signal,
          "HA multi-container negative_fence_failure signal invalid: %r"
          % nf.get("failure_signal"))
    check(nf.get("quorum_granted") is True and nf.get("quorum_epoch") == 4
          and (nf.get("quorum_grants") or 0) >= 2,
          "HA multi-container negative_fence_failure must record majority epoch 4 quorum")
    check(nf.get("fence_attempted") is True and nf.get("fence_confirmed") is False
          and fence_provider in str(nf.get("fence_action", "")).lower()
          and bool(nf.get("fence_error")),
          "HA multi-container negative_fence_failure must record unconfirmed %s attempt"
          % fence_provider)
    if fence_provider == "external_command":
        check(nf.get("fence_provider") == "external_command"
              and nf.get("fence_exit_code") != "0"
              and isinstance(nf.get("fence_timed_out"), bool)
              and nf.get("fence_result") in (
                  "unconfirmed_timeout",
                  "unconfirmed_exit_rc_%s" % nf.get("fence_exit_code"))
              and nf.get("fence_evidence_captured") is True
              and isinstance(nf.get("fence_output_excerpt"), str)
              and len(nf.get("fence_output_excerpt", "").encode("utf-8")) <= 1280,
              "HA multi-container external negative_fence_failure must record unconfirmed exit/timeout evidence: %r"
              % {k: nf.get(k) for k in (
                  "fence_provider", "fence_exit_code", "fence_timed_out",
                  "fence_result", "fence_evidence_captured", "fence_output_excerpt")})
    check(nf.get("old_primary_running_after_fence") is True
          and nf.get("old_primary_alive") is True,
          "HA multi-container negative_fence_failure must record old primary alive/unstopped")
    check(nf.get("refused") is True and nf.get("refusal_code") == "FENCE_UNCONFIRMED"
          and "FENCE_UNCONFIRMED" in str(nf.get("refusal_reason", ""))
          and bool(nf.get("refusal_reason")),
          "HA multi-container negative_fence_failure must refuse FENCE_UNCONFIRMED")
    check(nf.get("promotion_attempted") is False
          and nf.get("promotion_not_attempted") is True
          and nf.get("promotion_performed") is False
          and nf.get("standby_in_recovery") is True
          and nf.get("timeline_unchanged") is True,
          "HA multi-container fence-unconfirmed refusal must not promote and keep standby in recovery")
    check(nf.get("no_dual_writable") is True
          and nf.get("standby_rejected_write_probe") is True,
          "HA multi-container negative_fence_failure must prove no dual-writable accepted rows")
    check(nf.get("restored") is True and nf.get("replication_resumed") is True,
          "HA multi-container negative_fence_failure must restore network and resume replication")
    cr = report.get("client_retry", {})
    check(isinstance(cr, dict), "HA multi-container client_retry block must be an object")
    check(bool(cr.get("from")) and bool(cr.get("target")) and cr.get("bounded") is True,
          "HA multi-container client_retry must be bounded to standby target: %r" % cr)
    attempts = cr.get("attempts")
    failed_attempts = cr.get("failed_attempts")
    check(isinstance(attempts, int) and not isinstance(attempts, bool)
          and isinstance(failed_attempts, int) and not isinstance(failed_attempts, bool)
          and attempts >= 2 and 1 <= failed_attempts < attempts,
          "HA multi-container client_retry must observe failed attempts then success: %r" % cr)
    elapsed = cr.get("elapsed_ms")
    check(isinstance(elapsed, int) and not isinstance(elapsed, bool) and elapsed >= 0,
          "HA multi-container client_retry.elapsed_ms invalid: %r" % elapsed)
    check(cr.get("succeeded") is True and cr.get("row") == 904
          and bool(cr.get("last_error")),
          "HA multi-container client retry must succeed row 904 after transient error")
    rejoin = report.get("rejoin", {})
    check(isinstance(rejoin, dict), "HA multi-container rejoin block must be an object")
    for key in ("rebuilt_via_pg_basebackup", "pg_verifybackup", "timeline_replaced",
                "caught_up", "acked_rows_preserved", "local_only_excluded",
                "new_sync_rows_replicated"):
        check(rejoin.get(key) is True, "HA multi-container rejoin must record %s=true" % key)
    check(rejoin.get("received_tli") == 2,
          "HA multi-container rebuilt old primary must receive timeline 2, got %r"
          % rejoin.get("received_tli"))
    check(rejoin.get("async_state") == "async" and rejoin.get("sync_state") == "sync",
          "HA multi-container rebuilt old primary must rejoin async then sync")
    check(bool(rejoin.get("checksum")), "HA multi-container rejoin must record checksum")
    check(rejoin.get("new_sync_rows") == "910,911,912",
          "HA multi-container rejoin new_sync_rows must be 910,911,912, got %r"
          % rejoin.get("new_sync_rows"))
    check(bool(rejoin.get("new_sync_checksum")) and bool(rejoin.get("final_checksum")),
          "HA multi-container rejoin must record new sync and final checksums")
    check(rejoin.get("final_timeline") == 2,
          "HA multi-container rejoin final_timeline must be 2, got %r"
          % rejoin.get("final_timeline"))
    rto = report.get("rto_rpo", {})
    check(isinstance(rto, dict), "HA multi-container rto_rpo block must be an object")
    rto_scope = str(rto.get("scope", "")).lower()
    check("single-docker-host" in rto_scope and "not production" in rto_scope,
          "HA multi-container rto_rpo.scope must be single-docker-host/not-production: %r"
          % rto.get("scope"))
    for key in ("failure_injected_at_ms", "failure_detected_at_ms",
                "fence_completed_at_ms", "promotion_completed_at_ms", "failover_rto_ms"):
        val = rto.get(key)
        check(isinstance(val, int) and not isinstance(val, bool) and val > 0,
              "HA multi-container rto_rpo.%s must be a positive integer, got %r" % (key, val))
    check(rto.get("failure_detected_at_ms") >= rto.get("failure_injected_at_ms"),
          "HA multi-container detection timestamp must be >= injection timestamp")
    check(rto.get("failure_detected_at_ms") == fdp.get("detected_at_ms")
          and rto.get("failure_injected_at_ms") == fdp.get("failure_injected_at_ms"),
          "HA multi-container rto_rpo and failure_detection positive timestamps must match")
    check(rto.get("fence_completed_at_ms") >= rto.get("failure_detected_at_ms"),
          "HA multi-container fence completion must follow failure detection")
    check(rto.get("promotion_completed_at_ms") >= rto.get("fence_completed_at_ms"),
          "HA multi-container promotion completion must follow fence completion")
    check(rto.get("failover_rto_ms") ==
          rto.get("promotion_completed_at_ms") - rto.get("failure_injected_at_ms"),
          "HA multi-container failover_rto_ms must equal promotion_completed - failure_injected")
    client_reconnect = rto.get("client_reconnect_ms")
    check(isinstance(client_reconnect, int) and not isinstance(client_reconnect, bool)
          and client_reconnect >= 0,
          "HA multi-container rto_rpo.client_reconnect_ms invalid: %r" % client_reconnect)
    check(rto.get("acked_rpo_rows_lost") == 0
          and rto.get("acked_rows_preserved") is True
          and rto.get("local_only_rows_excluded_on_promoted") is True,
          "HA multi-container must record acked RPO=0/lost=0 + local-only excluded: %r" % rto)
    # W206 optional RTO/RPO definitions + SLA block (legacy reports may omit).
    if "rto_ms" in rto:
        for key in ("fence_started_at_ms", "promotion_started_at_ms",
                    "client_success_at_ms", "rto_ms"):
            val = rto.get(key)
            check(isinstance(val, int) and not isinstance(val, bool) and val > 0,
                  "HA multi-container rto_rpo.%s must be a positive integer, got %r"
                  % (key, val))
        check(rto.get("rto_definition") and "failure_detected" in str(rto.get("rto_definition"))
              and "client" in str(rto.get("rto_definition")).lower(),
              "HA multi-container rto_ms must document failure_detected->client definition")
        check(rto.get("failure_injected_at_ms") <= rto.get("failure_detected_at_ms")
              <= rto.get("fence_started_at_ms") <= rto.get("fence_completed_at_ms")
              <= rto.get("promotion_started_at_ms") <= rto.get("promotion_completed_at_ms")
              <= rto.get("client_success_at_ms"),
              "HA multi-container rto_rpo timestamps out of order: %r" % rto)
        check(rto.get("rto_ms") ==
              rto.get("client_success_at_ms") - rto.get("failure_detected_at_ms"),
              "HA multi-container rto_ms must equal client_success_at_ms - failure_detected_at_ms")
        rpo = rto.get("rpo")
        check(isinstance(rpo, dict),
              "HA multi-container rto_rpo.rpo must be an object when rto_ms is present")
        for key in ("acked_rows_committed", "local_only_rows_excluded",
                    "unacked_rows_committed", "rpo_rows_lost"):
            val = rpo.get(key)
            check(isinstance(val, int) and not isinstance(val, bool) and val >= 0,
                  "HA multi-container rto_rpo.rpo.%s must be non-negative int, got %r"
                  % (key, val))
        check(rpo.get("acked_rows_lost") == 0 and rpo.get("rpo_rows_lost") == 0
              and rpo.get("unacked_rows_committed") == 0
              and rpo.get("acked_rows_preserved") is True
              and rpo.get("local_only_rows_excluded_on_promoted") is True
              and rpo.get("acked_rows_committed") == rto.get("acked_rows_committed")
              and rpo.get("local_only_rows_excluded") == rto.get("local_only_rows_committed")
              and rpo.get("rpo_rows_lost") == rto.get("rpo_rows_lost"),
              "HA multi-container rto_rpo.rpo inconsistent: %r vs %r" % (rpo, rto))
        check(rto.get("ack_rpo_rows_lost") is None
              or rto.get("acked_rpo_rows_lost") == 0,
              "HA multi-container RPO lost must remain 0")
    if "sla" in report:
        sla = report.get("sla")
        check(isinstance(sla, dict), "HA multi-container sla block must be an object")
        sla_scope = str(sla.get("scope", "")).lower()
        check("not production" in sla_scope and "report-only" in sla_scope,
              "HA multi-container sla.scope must be lab/report-only/not-production: %r"
              % sla.get("scope"))
        rto_lim = sla.get("rto_ms_limit")
        rpo_lim = sla.get("rpo_rows_limit")
        if rto_lim is not None:
            check(isinstance(rto_lim, int) and not isinstance(rto_lim, bool)
                  and 1 <= rto_lim <= 600000,
                  "HA multi-container sla.rto_ms_limit invalid: %r" % rto_lim)
        if rpo_lim is not None:
            check(isinstance(rpo_lim, int) and not isinstance(rpo_lim, bool)
                  and 0 <= rpo_lim <= 1000000,
                  "HA multi-container sla.rpo_rows_limit invalid: %r" % rpo_lim)
        check(sla.get("rto_ms_limit") is not None or sla.get("rpo_rows_limit") is not None
              or (sla.get("rto_check") == "NOT_CONFIGURED"
                  and sla.get("rpo_check") == "NOT_CONFIGURED"),
              "HA multi-container sla must configure a threshold or record NOT_CONFIGURED checks")
        if "rto_ms" in rto:
            check(sla.get("observed_rto_ms") == rto.get("rto_ms"),
                  "HA multi-container sla.observed_rto_ms must match rto_rpo.rto_ms")
            check(sla.get("observed_rpo_rows") == rto.get("rpo_rows_lost"),
                  "HA multi-container sla.observed_rpo_rows must match rto_rpo.rpo_rows_lost")
        if rto_lim is None:
            check(sla.get("rto_check") == "NOT_CONFIGURED",
                  "HA multi-container sla.rto_check must be NOT_CONFIGURED without limit")
        else:
            expected_rto = ("PASS" if sla.get("observed_rto_ms") <= rto_lim else "FAIL")
            check(sla.get("rto_check") == expected_rto,
                  "HA multi-container sla.rto_check %r != %r"
                  % (sla.get("rto_check"), expected_rto))
        if rpo_lim is None:
            check(sla.get("rpo_check") == "NOT_CONFIGURED",
                  "HA multi-container sla.rpo_check must be NOT_CONFIGURED without limit")
        else:
            expected_rpo = ("PASS" if sla.get("observed_rpo_rows") <= rpo_lim else "FAIL")
            check(sla.get("rpo_check") == expected_rpo,
                  "HA multi-container sla.rpo_check %r != %r"
                  % (sla.get("rpo_check"), expected_rpo))
        configured = rto_lim is not None or rpo_lim is not None
        expected_overall = ("NOT_CONFIGURED" if not configured else
                            ("FAIL" if "FAIL" in (sla.get("rto_check"), sla.get("rpo_check"))
                             else "PASS"))
        check(sla.get("overall") == expected_overall,
              "HA multi-container sla.overall %r != %r"
              % (sla.get("overall"), expected_overall))
        enforce_val = sla.get("enforce")
        report_only_val = sla.get("report_only")
        check(isinstance(enforce_val, bool) and isinstance(report_only_val, bool)
              and report_only_val is (not enforce_val),
              "HA multi-container sla.enforce/report_only invalid: %r/%r"
              % (enforce_val, report_only_val))
        check(not (enforce_val and sla.get("overall") == "FAIL"),
              "HA multi-container enforced failing SLA must not produce PASS report")
    cleanup = report.get("cleanup", {})
    check(isinstance(cleanup, dict), "HA multi-container cleanup block must be an object")
    check(cleanup.get("performed") is True and cleanup.get("kept") is False,
          "HA multi-container evidence report must prove cleanup performed without --keep: %r"
          % cleanup)
    check(cleanup.get("containers_removed") is True
          and cleanup.get("network_removed") is True
          and cleanup.get("volumes_removed") is True,
          "HA multi-container cleanup must remove containers/network/volumes")
    check(cleanup.get("published_host_ports") == []
          and cleanup.get("leftover_containers") == 0
          and cleanup.get("leftover_networks") == 0
          and cleanup.get("leftover_volumes") == 0
          and cleanup.get("error") == "",
          "HA multi-container cleanup left resources/host ports: %r" % cleanup)
    steps = report.get("steps", [])
    check(isinstance(steps, list) and steps, "HA multi-container report must record steps")
    step_status = {}
    for step in steps:
        if isinstance(step, dict) and "name" in step:
            step_status[step.get("name")] = step.get("status")
    for name in ("initial_lease", "cluster_sync_acked", "healthy_lease_renewal",
                 "positive_container_fence_promotion", "client_reconnect_retry",
                 "rebuild_rejoin_sync", "negative_minority_refusal",
                 "negative_fence_unconfirmed_refusal",
                 "syncrep_timeout_semantics",
                 "ha_multicontainer_drill_complete"):
        check(step_status.get(name) == "PASS",
              "HA multi-container step %s must be PASS, got %r"
              % (name, step_status.get(name)))
    summary_header("Experimental single-Docker-host multi-container HA/quorum/fencing drill", path)
    print("- Result: **PASS** (exit_code=0); `experimental_ha_multicontainer=true`, `production_supported=false`, `automatic_failover=true` (positive path exercised), `automatic_fencing=true` **only** for `fencing_kind=%s` (`fencing_provider=%s`, `fencing_command_configured=%s`), `fencing_scope=%s`, `multi_host=false`, `stonith_proof=false`, `production_fencing=false`, `consensus_simulation=true`; separate containers on an isolated bridge of a **single Docker host**, **not** multi-host/physical network separation, production consensus, STONITH/hardware fencing or HA/SLA evidence."
          % (fence_provider, fence_provider, report.get("fencing_command_configured", False), expected_fence_scope))
    print("- Topology: network=%s subnet=%s containers=%s volumes=5 published_host_ports=none; official tools `%s`; pgrust `%s` / `%s`."
          % (docker.get("network"), docker.get("subnet"),
             ", ".join("%s=%s" % (k, containers.get(k)) for k in
                       ("primary", "standby", "coordinator", "witness1", "witness2", "witness3")),
             report.get("pg_tools_version"), report.get("pgrust_version"),
             report.get("pgrust_initdb_version")))
    print("- Lease/quorum: voters=%s majority=%s epochs %s->%s (positive), minority_attempt=%s, stale=%s, fence_failure=%s; healthy_renewals=%s; positive epoch 2 grants=%s/3; minority renewal grants=%s/3 (%s); minority promotion grants=%s/3 (%s); stale epoch grants=%s/3 (%s); fence-failure epoch 4 grants=%s/3."
          % (lease.get("voters"), lease.get("majority"), lease.get("initial_epoch"),
             lease.get("new_epoch"), lease.get("minority_attempt_epoch"),
             lease.get("stale_epoch"), lease.get("fence_failure_attempt_epoch"),
             loop.get("healthy_renewals"), posq.get("grants"),
             mren.get("grants"), mren.get("refusal_code"),
             mpro.get("grants"), mpro.get("refusal_code"),
             stale.get("grants"), stale.get("refusal_code"),
             ffq.get("grants")))
    print("- Positive failover/fence: detected probe=`%s`; provider=%s action=`%s` confirmed=%s (running %s->%s exit=%s, timeout_s=%s, result=%s, evidence_captured=%s, post-fence probe=`%s`, post-promotion probe=`%s`); fence_before_promote=%s; pg_promote=%s timeline %s->%s; acked_rows=%s checksum=`%s` preserved=%s; local_only_rows=%s absent_on_promoted=%s; unacked row 903 SyncRep no_silent_ack=%s committed=%s; copied_sync_names=%s cleared=%s; post_promote_rows=%s; client retry attempts=%s failed=%s elapsed_ms=%s succeeded=%s; failover_rto_ms=%s rto_ms=%s (single-Docker-host lab observation, not SLA)."
          % (fdp.get("primary_sql_probe"), fence_provider, fence.get("action"), fence.get("confirmed"),
             fence.get("container_running_before"), fence.get("container_running_after"),
             fence.get("exit_code"), fence.get("timeout_seconds"),
             fence.get("result"), fence.get("evidence_captured"),
             fence.get("post_fence_write_probe"),
             fence.get("post_promotion_write_probe"), fence.get("before_promotion"),
             promo.get("pg_promote_result"), report.get("old_timeline"),
             report.get("new_timeline"), report.get("acked_rows"),
             report.get("acked_checksum"), report.get("acked_rows_preserved"),
             report.get("local_only_rows"), report.get("local_only_absent_on_promoted"),
             unacked.get("no_silent_ack"), unacked.get("committed"),
             promo.get("copied_sync_names"), promo.get("copied_sync_names_cleared"),
             promo.get("post_promote_rows"), cr.get("attempts"), cr.get("failed_attempts"),
             cr.get("elapsed_ms"), cr.get("succeeded"), rto.get("failover_rto_ms"),
             rto.get("rto_ms", "n/a")))
    print("- Negatives: minority `%s` (fence_attempted=%s promote_attempted=%s timeline_unchanged=%s), stale epoch `%s` (grants=%s), fence failure `%s` (quorum_grants=%s fence_confirmed=%s old_primary_alive=%s no_dual_writable=%s restored=%s replication_resumed=%s)."
          % (nm.get("refusal_code"), nm.get("fence_attempted"),
             nm.get("promotion_attempted"), nm.get("timeline_unchanged"),
             nm.get("stale_epoch_code"), nm.get("stale_epoch_grants"),
             nf.get("refusal_code"), nf.get("quorum_grants"),
             nf.get("fence_confirmed"), nf.get("old_primary_alive"),
             nf.get("no_dual_writable"), nf.get("restored"),
             nf.get("replication_resumed")))
    print("- Rejoin/cleanup: pg_basebackup=%s pg_verifybackup=%s received_tli=%s async=%s sync=%s new_sync_rows=%s final_checksum=`%s`; cleanup performed=%s containers/network/volumes removed, leftovers=0/0/0, no host ports."
          % (rejoin.get("rebuilt_via_pg_basebackup"), rejoin.get("pg_verifybackup"),
             rejoin.get("received_tli"), rejoin.get("async_state"), rejoin.get("sync_state"),
             rejoin.get("new_sync_rows"), rejoin.get("final_checksum"),
             cleanup.get("performed")))
    if "sla" in report:
        sla = report["sla"]
        print("- SLA (optional operator lab thresholds, report-only unless enforced): rto_ms_limit=%s observed_rto_ms=%s (%s); rpo_rows_limit=%s observed_rpo_rows=%s (%s); overall=%s enforce=%s report_only=%s; not production SLA."
              % (sla.get("rto_ms_limit"), sla.get("observed_rto_ms"), sla.get("rto_check"),
                 sla.get("rpo_rows_limit"), sla.get("observed_rpo_rows"), sla.get("rpo_check"),
                 sla.get("overall"), sla.get("enforce"), sla.get("report_only")))
    print("- SyncRep timeout/cancel (W186 C contract, single-host lab): normal commit statement_timeout=500ms ignored/blocked (observed_ms=%s wait_event=%s) then %s rc=%s; COMMIT PREPARED 500ms warning+local commit elapsed_ms=%s; big COMMIT PREPARED %sx%s savepoints statement_timeout=1ms rc_all_zero=%s warning=%s local=%s duration=%s..%s ms; cancel rc=%s warning=%s local=%s; terminate rc=%s warning=%s connection_lost=%s local=%s backend_gone=%s; client_disconnect backend_still_waiting=%s; pre-resume rows primary=%s standby=%s; restored=%s replication_resumed=%s post_resume_sync_ok=%s; rows_checksum=`%s` full checksum=`%s` matched=%s; waiters_final=%s prepared_final=%s; no_silent_sync_ack=%s."
          % (nsc.get("observed_ms"), nsc.get("wait_event"), nsc.get("release"),
             nsc.get("release_rc"), cp500.get("elapsed_ms"), iters, cp.get("big_savepoints"),
             cp.get("all_rc_zero"), cp.get("all_warning"), cp.get("all_local_commit"),
             cp.get("duration_min_ms"), cp.get("duration_max_ms"), cancel.get("rc"),
             cancel.get("warning"), cancel.get("local_commit"), term.get("rc"),
             term.get("warning"), term.get("connection_lost"), term.get("local_commit"),
             term.get("backend_gone"), disc.get("backend_still_waiting"),
             st.get("primary_rows_before_resume"), st.get("standby_rows_before_resume"),
             st.get("restored"), st.get("replication_resumed"),
             st.get("post_resume_sync_ok"), st.get("rows_checksum"), pck,
             st.get("checksums_match"), st.get("waiters_final"), st.get("prepared_final"),
             st.get("no_silent_sync_ack")))

def render_netns_partition(report, path):
    # Fail-closed validation of the W167 experimental real kernel network
    # namespace / tc netem / iptables partition drill. Single-host disposable
    # namespaces inside a privileged container only; not production HA,
    # multi-host network, automatic failover or fencing evidence.
    check(report.get("drill") == "netns_partition",
          "netns partition report has unexpected drill %r" % report.get("drill"))
    check(report.get("status") == "PASS",
          "netns partition status must be PASS, got %r" % report.get("status"))
    check(report.get("exit_code") == 0,
          "netns partition must record exit_code=0, got %r" % report.get("exit_code"))
    check(report.get("experimental_netns_partition") is True,
          "netns partition must report experimental_netns_partition=true")
    check(report.get("production_supported") is False,
          "netns partition must report production_supported=false")
    check(report.get("automatic_failover") is False,
          "netns partition must not claim automatic failover")
    check(report.get("automatic_fencing") is False,
          "netns partition must not claim automatic fencing")
    topology = str(report.get("topology", "")).lower()
    for needle in ("single-host", "network namespace", "not multi-host",
                   "not ha consensus", "no automatic failover", "fencing"):
        check(needle in topology,
              "netns partition topology lost scope marker %r: %r"
              % (needle, report.get("topology")))
    gate = report.get("gate", {})
    check(isinstance(gate, dict), "netns partition gate block must be an object")
    check(gate.get("flag") == "--experimental-netns-partition",
          "netns partition gate flag must be --experimental-netns-partition, got %r"
          % gate.get("flag"))
    check(gate.get("default_exit_code") == 3,
          "netns partition gate must record default_exit_code=3, got %r"
          % gate.get("default_exit_code"))
    check(gate.get("live_flag_enabled") is True,
          "netns partition gate must report live_flag_enabled=true")
    feasibility = report.get("feasibility", {})
    check(isinstance(feasibility, dict), "netns partition feasibility block must be an object")
    check(feasibility.get("root") is True,
          "netns partition feasibility must report root=true for netns setup")
    check(feasibility.get("privilege_drop") is True and bool(feasibility.get("dropped_to_user")),
          "netns partition feasibility must record root->postgres privilege drop")
    for key in ("netns", "veth", "loopback", "netem", "iptables"):
        check(feasibility.get(key) is True,
              "netns partition feasibility must prove real kernel %s=true, got %r"
              % (key, feasibility.get(key)))
    for key in ("kernel", "ip_version", "tc_version", "iptables_version"):
        check(bool(feasibility.get(key)),
              "netns partition feasibility missing %s" % key)
    check("18" in str(report.get("pg_tools_version", "")),
          "netns partition report lost official PG18 tools version")
    check("pgrust" in str(report.get("pgrust_version", "")).lower(),
          "netns partition report lost pgrust version marker")
    network = report.get("network", {})
    check(isinstance(network, dict), "netns partition network block must be an object")
    for key in ("primary_namespace", "standby_namespace", "primary_veth", "standby_veth",
                "primary_ip", "standby_ip"):
        check(bool(network.get(key)), "netns partition network missing %s" % key)
    check(network.get("primary_namespace") != network.get("standby_namespace"),
          "netns partition primary/standby namespaces must differ")
    check(network.get("primary_veth") != network.get("standby_veth"),
          "netns partition primary/standby veth names must differ")
    check(network.get("primary_ip") != network.get("standby_ip"),
          "netns partition primary/standby IPs must differ")
    check(network.get("prefix_len") == 24,
          "netns partition network prefix_len must be 24, got %r" % network.get("prefix_len"))
    check(network.get("veth_pair") is True and network.get("loopback_up") is True,
          "netns partition network must prove veth_pair and loopback_up")
    netem = report.get("netem", {})
    check(isinstance(netem, dict), "netns partition netem block must be an object")
    check(netem.get("applied") is True and netem.get("removed") is True,
          "netns partition netem must be applied and removed")
    check(netem.get("direction") == "bidirectional",
          "netns partition netem direction must be bidirectional, got %r" % netem.get("direction"))
    delay_ms = netem.get("delay_ms")
    check(isinstance(delay_ms, int) and not isinstance(delay_ms, bool) and delay_ms >= 1,
          "netns partition netem delay_ms must be a positive integer, got %r" % delay_ms)
    for key in ("primary_qdisc", "standby_qdisc"):
        check("netem" in str(netem.get(key, "")),
              "netns partition netem %s does not show a real netem qdisc" % key)
    for key in ("primary_packets_sent", "standby_packets_sent"):
        val = netem.get(key)
        check(isinstance(val, int) and not isinstance(val, bool) and val > 0,
              "netns partition netem %s must prove packets traversed the qdisc, got %r"
              % (key, val))
    latency = report.get("latency", {})
    check(isinstance(latency, dict), "netns partition latency block must be an object")
    base_lat = latency.get("baseline", {})
    delayed_lat = latency.get("delayed", {})
    check(isinstance(base_lat, dict) and isinstance(delayed_lat, dict),
          "netns partition baseline/delayed latency must be objects")
    for label, stats in (("baseline", base_lat), ("delayed", delayed_lat)):
        commits = stats.get("commits")
        check(isinstance(commits, int) and not isinstance(commits, bool) and commits >= 1,
              "netns partition %s latency commits must be >=1, got %r" % (label, commits))
        for key in ("min_ms", "avg_ms", "p50_ms", "p95_ms", "p99_ms", "max_ms"):
            val = stats.get(key)
            check(isinstance(val, (int, float)) and not isinstance(val, bool) and val >= 0,
                  "netns partition %s latency %s invalid: %r" % (label, key, val))
        check(stats["min_ms"] <= stats["avg_ms"] <= stats["max_ms"],
              "netns partition %s latency min/avg/max ordering invalid: %r" % (label, stats))
        check(stats["p50_ms"] <= stats["p95_ms"] <= stats["p99_ms"] <= stats["max_ms"],
              "netns partition %s latency percentiles invalid: %r" % (label, stats))
    check(base_lat.get("commits") == delayed_lat.get("commits"),
          "netns partition baseline/delayed commit counts must match")
    check(latency.get("delay_observed") is True,
          "netns partition must observe netem delay in sync commit latency")
    delta = latency.get("delta_avg_ms")
    check(isinstance(delta, (int, float)) and not isinstance(delta, bool),
          "netns partition delta_avg_ms must be numeric")
    actual_delta = float(delayed_lat.get("avg_ms", 0)) - float(base_lat.get("avg_ms", 0))
    check(delta > 0 and abs(float(delta) - actual_delta) <= 0.05,
          "netns partition delta_avg_ms %r does not match delayed-baseline avg %.3f"
          % (delta, actual_delta))
    check(float(delta) >= float(delay_ms) * 0.8,
          "netns partition observed delay %.3fms is too small for netem %sms"
          % (float(delta), delay_ms))
    baseline = report.get("baseline", {})
    delayed = report.get("delayed", {})
    check(isinstance(baseline, dict) and isinstance(delayed, dict),
          "netns partition baseline/delayed blocks must be objects")
    for label, block in (("baseline", baseline), ("delayed", delayed)):
        check(bool(block.get("rows")), "netns partition %s rows missing" % label)
        check(bool(block.get("checksum")), "netns partition %s checksum missing" % label)
        check(block.get("sync_state") == "sync" and block.get("sync_priority") == 1,
              "netns partition %s must record sync_state=sync sync_priority=1" % label)
        check(block.get("checksum_match") is True,
              "netns partition %s checksum_match must be true" % label)
        check(block.get("commits") == base_lat.get("commits"),
              "netns partition %s commits mismatch with latency" % label)
    check(baseline.get("standby_in_recovery") is True,
          "netns partition baseline must record standby_in_recovery=true")
    base_rows = [r for r in str(baseline.get("rows", "")).split(",") if r]
    delayed_rows = [r for r in str(delayed.get("rows", "")).split(",") if r]
    check(len(base_rows) == base_lat.get("commits") and len(delayed_rows) == base_lat.get("commits"),
          "netns partition acked row lists do not match commit counts")
    partition = report.get("partition", {})
    check(isinstance(partition, dict), "netns partition partition block must be an object")
    rules = partition.get("rules")
    check(isinstance(rules, list) and len(rules) >= 2 and all(isinstance(r, str) for r in rules),
          "netns partition partition.rules must record iptables rules")
    standby_ip = str(network.get("standby_ip"))
    check(any("-A INPUT" in r and standby_ip in r and "DROP" in r for r in rules)
          and any("-A OUTPUT" in r and standby_ip in r and "DROP" in r for r in rules),
          "netns partition partition.rules must prove INPUT/OUTPUT DROP rules against standby IP")
    for key in ("applied", "restored", "probe_blocked", "blocked_canceled",
                "c_cancel_warning", "local_commit_after_cancel",
                "local_only_commit_while_partitioned", "standby_in_recovery",
                "no_silent_ack", "old_primary_writable", "walsender_disconnected"):
        check(partition.get(key) is True,
              "netns partition partition.%s must be true, got %r" % (key, partition.get(key)))
    check(partition.get("blocked_wait_event") == "SyncRep",
          "netns partition blocked wait event must be SyncRep, got %r"
          % partition.get("blocked_wait_event"))
    check(partition.get("blocked_row") == 300,
          "netns partition blocked row must be 300, got %r" % partition.get("blocked_row"))
    wait_ms = partition.get("blocked_wait_ms")
    check(isinstance(wait_ms, int) and not isinstance(wait_ms, bool) and wait_ms >= 200,
          "netns partition blocked_wait_ms must prove a bounded SyncRep wait, got %r" % wait_ms)
    check(partition.get("local_only_rows") == "300,301",
          "netns partition local_only_rows must be 300,301, got %r"
          % partition.get("local_only_rows"))
    old_pid = str(partition.get("old_walsender_pid", ""))
    new_pid = str(partition.get("new_walsender_pid", ""))
    check(old_pid.isdigit() and new_pid.isdigit() and old_pid != new_pid,
          "netns partition must prove walsender reconnect with different pids: old=%r new=%r"
          % (old_pid, new_pid))
    recovery = report.get("recovery", {})
    check(isinstance(recovery, dict), "netns partition recovery block must be an object")
    for key in ("network_restored", "iptables_rules_removed", "walsender_reconnected",
                "acked_rows_preserved", "acked_checksum_match",
                "local_only_rows_replicated", "local_only_checksum_match",
                "resumed_sync_ack", "resumed_sync_checksum_match",
                "standby_in_recovery", "final_checksum_match"):
        check(recovery.get(key) is True,
              "netns partition recovery.%s must be true, got %r" % (key, recovery.get(key)))
    check(recovery.get("sync_state") == "sync",
          "netns partition recovery sync_state must be sync, got %r"
          % recovery.get("sync_state"))
    for key in ("reconnect_ms", "catch_up_ms"):
        val = recovery.get(key)
        check(isinstance(val, int) and not isinstance(val, bool) and val >= 0,
              "netns partition recovery.%s invalid: %r" % (key, val))
    acked_rows = [r for r in str(recovery.get("acked_rows", "")).split(",") if r]
    check(acked_rows == base_rows + delayed_rows,
          "netns partition recovery acked_rows must contain baseline+delayed rows")
    check(bool(recovery.get("acked_checksum")),
          "netns partition recovery acked_checksum missing")
    check(bool(recovery.get("local_only_checksum")),
          "netns partition recovery local_only_checksum missing")
    check(recovery.get("resumed_sync_rows") == "400,401",
          "netns partition resumed_sync_rows must be 400,401, got %r"
          % recovery.get("resumed_sync_rows"))
    check(bool(recovery.get("resumed_sync_checksum")),
          "netns partition resumed_sync_checksum missing")
    check(bool(recovery.get("final_checksum")),
          "netns partition final_checksum missing")
    expected_rows = 2 * base_lat.get("commits") + 5
    check(recovery.get("final_rows_count") == expected_rows,
          "netns partition final_rows_count must be %d (seed+acked+local-only+resumed), got %r"
          % (expected_rows, recovery.get("final_rows_count")))
    steps = report.get("steps", [])
    check(isinstance(steps, list) and steps, "netns partition report must record steps")
    step_status = {}
    for step in steps:
        if isinstance(step, dict) and "name" in step:
            step_status[step.get("name")] = step.get("status")
    for name in ("feasibility_probe", "baseline_veth_sync", "netem_delay_sync",
                 "iptables_partition_sync_block", "restore_reconnect_catchup",
                 "netns_partition_drill_complete"):
        check(step_status.get(name) == "PASS",
              "netns partition step %s must be PASS, got %r" % (name, step_status.get(name)))
    cleanup = report.get("cleanup", {})
    check(isinstance(cleanup, dict), "netns partition cleanup block must be an object")
    for key in ("performed", "processes_stopped", "netns_removed", "veth_removed",
                "qdisc_removed", "iptables_removed"):
        check(cleanup.get(key) is True,
              "netns partition cleanup.%s must be true, got %r" % (key, cleanup.get(key)))
    summary_header("Experimental real kernel netns/netem/iptables network-partition drill (single-host namespaces)", path)
    print("- Result: **PASS** (exit_code=0); `experimental_netns_partition=true`, `production_supported=false`, `automatic_failover=false`, `automatic_fencing=false`; single-host Linux network namespaces in a disposable privileged container, **not** multi-host physical network/HA consensus/fencing evidence.")
    print("- Feasibility: kernel=%s; netns=%s veth=%s loopback=%s netem=%s iptables=%s; root dropped to `%s`; ip=`%s` tc=`%s` iptables=`%s`."
          % (feasibility.get("kernel"), feasibility.get("netns"), feasibility.get("veth"),
             feasibility.get("loopback"), feasibility.get("netem"), feasibility.get("iptables"),
             feasibility.get("dropped_to_user"), feasibility.get("ip_version"),
             feasibility.get("tc_version"), feasibility.get("iptables_version")))
    print("- Netem delay: %sms per direction (qdisc packets sent primary=%s standby=%s); latency baseline avg=%.3fms/%s commits, delayed avg=%.3fms/%s commits, p95 %.3f->%.3fms, delta avg=%.3fms."
          % (delay_ms, netem.get("primary_packets_sent"), netem.get("standby_packets_sent"),
             base_lat.get("avg_ms"), base_lat.get("commits"),
             delayed_lat.get("avg_ms"), delayed_lat.get("commits"),
             base_lat.get("p95_ms"), delayed_lat.get("p95_ms"), delta))
    print("- Partition: iptables DROP blocks standby TCP; sync commit row %s waited %sms on `%s`, canceled with C warning, local-only rows `%s` committed while standby in recovery, no silent ack; walsender pid %s -> %s after restore."
          % (partition.get("blocked_row"), wait_ms, partition.get("blocked_wait_event"),
             partition.get("local_only_rows"), old_pid, new_pid))
    print("- Recovery: reconnect %sms, catch-up %sms; acked rows `%s` checksum `%s` preserved; local-only checksum `%s` replicated; resumed sync rows `%s` checksum `%s`; final checksum `%s` rows=%s; cleanup complete."
          % (recovery.get("reconnect_ms"), recovery.get("catch_up_ms"),
             recovery.get("acked_rows"), recovery.get("acked_checksum"),
             recovery.get("local_only_checksum"), recovery.get("resumed_sync_rows"),
             recovery.get("resumed_sync_checksum"), recovery.get("final_checksum"),
             recovery.get("final_rows_count")))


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
    "ha-quorum": render_ha_quorum,
    "ha-auto-failover": render_ha_auto_failover,
    "walgen-fault-repair": render_walgen_fault_repair,
    "netns-partition": render_netns_partition,
    "ha-multicontainer": render_ha_multicontainer,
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
